#!/bin/bash
set -euo pipefail
set -x

echo "Starting MicroShift z-stream release executor"

# This job should only run from the main branch
if [[ "${JOB_NAME}" != *-main-zstream-executor ]]; then
    echo "ERROR: This job should only run from the main branch (JOB_NAME=${JOB_NAME})"
    exit 1
fi

WORKDIR="/tmp/zstream-executor"
mkdir -p "${WORKDIR}"
STATE_FILE="${WORKDIR}/state.json"

# Preserve the run's state and summary as job artifacts for audit
atexit_handler() {
    if [ -f "${STATE_FILE}" ]; then
        cp -f "${STATE_FILE}" "${ARTIFACT_DIR}/state.json" || true
    fi
}
trap atexit_handler EXIT TERM INT

# Rehearsals (pj-rehearse) set PULL_NUMBER: run without --execute and
# without webhooks so a rehearsal cannot mutate anything external or
# notify the channel.
EXECUTE_FLAG="--execute"
if [[ -n "${PULL_NUMBER:-}" ]]; then
    echo "Rehearsal detected (PULL_NUMBER set) - dry-run mode, no notifications"
    EXECUTE_FLAG=""
fi

# --- Load secrets (xtrace off so credentials are not logged) ---
set +x

# Jira credentials for tracking-ticket discovery (same secret group as
# the microshift-ci-doctor job)
if [[ -f "${JIRA_USERNAME_PATH}" ]] && [[ -f "${JIRA_API_TOKEN_PATH}" ]]; then
    export JIRA_USERNAME="$(<"${JIRA_USERNAME_PATH}")"
    export JIRA_API_TOKEN="$(<"${JIRA_API_TOKEN_PATH}")"
    echo "Jira credentials loaded."
else
    echo "ERROR: Jira credentials not found at ${JIRA_USERNAME_PATH} / ${JIRA_API_TOKEN_PATH}."
    exit 1
fi

# AWS credentials for the S3 build cache and results buckets (the same
# keys the MicroShift e2e bare-metal jobs use for the build cache)
if [[ -f "${AWS_ACCESS_KEY_ID_PATH}" ]] && [[ -f "${AWS_SECRET_ACCESS_KEY_PATH}" ]]; then
    export AWS_ACCESS_KEY_ID="$(<"${AWS_ACCESS_KEY_ID_PATH}")"
    export AWS_SECRET_ACCESS_KEY="$(<"${AWS_SECRET_ACCESS_KEY_PATH}")"
    export AWS_REGION="${AWS_REGION:-us-west-2}"
    echo "AWS credentials loaded."
else
    echo "WARNING: AWS credentials not found - release-testing preflight will fail."
fi

# GitHub App token for gh operations on openshift/microshift
# (same flow as openshift-edge-tooling-microshift-ci-doctor-commands.sh)
if [[ -f "${GITHUB_APP_ID_PATH}" ]] && [[ -f "${GITHUB_KEY_PATH}" ]]; then
    GITHUB_APP_JWT="$(gh-token generate \
        --app-id "$(<"${GITHUB_APP_ID_PATH}")" \
        --key "${GITHUB_KEY_PATH}" \
        --jwt \
        --token-only)"
    INSTALL_ID="$(curl -s \
        -H "Authorization: Bearer ${GITHUB_APP_JWT}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/openshift/microshift/installation" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
    GITHUB_TOKEN="$(curl -s -X POST \
        -H "Authorization: Bearer ${GITHUB_APP_JWT}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/app/installations/${INSTALL_ID}/access_tokens" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')"
    if [ -z "${GITHUB_TOKEN}" ] || [ "${GITHUB_TOKEN}" = "None" ]; then
        echo "WARNING: failed to generate GitHub token - gh operations will be unavailable."
    else
        export GH_TOKEN="${GITHUB_TOKEN}"
        echo "GitHub token generated."
    fi
else
    echo "WARNING: GitHub App credentials not found - gh operations will be unavailable."
fi

# Slack webhooks (periodics only; rehearsals stay silent)
if [[ -z "${PULL_NUMBER:-}" ]] && [[ -f "${SLACK_WEBHOOK_FILE}" ]]; then
    export SLACK_WEBHOOK_URL="$(<"${SLACK_WEBHOOK_FILE}")"
    export SLACK_WEBHOOK_URL_NOTIFICATIONS="${SLACK_WEBHOOK_URL}"
    echo "Slack webhooks loaded."
else
    echo "Slack webhooks not configured - notifications will be log-only."
fi

set -x

# Use the edge-tooling source pre-installed in the image. The image
# strips .git; re-init so the wrappers' "git rev-parse --show-toplevel"
# REPOROOT discovery (check_artifacts.sh, run_ci-testing.sh, git_ops)
# works.
SRC_DIR="${EDGE_TOOLING_DIR}"
if [[ ! -d "${SRC_DIR}/.git" ]]; then
    git init -q "${SRC_DIR}"
fi
cd "${SRC_DIR}/plugins/microshift-release/scripts"

# Run the executor. Non-zero exit (e.g. Jira discovery failure) fails
# the job, which the Prow Slack reporter surfaces to the channel. The
# per-run state file is ephemeral (fresh pod per run): PR creation is
# idempotent and notification dedup is bounded per cycle by the
# Saturday-to-Monday discovery window.
python3 zstream_executor.py run \
    ${EXECUTE_FLAG} \
    --state-file "${STATE_FILE}" \
    --ci-poll-interval 300 \
    --ci-timeout 7200 \
    --json | tee "${ARTIFACT_DIR}/executor-summary.json"
