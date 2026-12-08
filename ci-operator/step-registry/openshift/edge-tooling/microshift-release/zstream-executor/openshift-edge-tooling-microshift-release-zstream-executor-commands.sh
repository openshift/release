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
trap atexit_handler EXIT
# Stop the shell on termination signals with their conventional exit
# statuses (130 = 128+SIGINT, 143 = 128+SIGTERM); the EXIT trap still
# runs, so artifacts are copied.
trap 'exit 130' INT
trap 'exit 143' TERM

# Rehearsals (pj-rehearse) set PULL_NUMBER: run without webhooks so a
# rehearsal cannot notify the channel.
EXECUTE_FLAG="--execute"
if [[ -n "${PULL_NUMBER:-}" ]]; then
    # REHEARSAL ONLY - revert before merge: restore
    #   EXECUTE_FLAG=""
    # so merged rehearsals stay dry-run and cannot mutate anything
    # external. For now, force the full --execute path from the
    # rehearsal to exercise the mutating stages (branch push,
    # release-testing PR creation, /test trigger, CI wait, upload) in
    # the pod environment before merge. PR creation is idempotent and
    # the post-merge periodic adopts existing PRs and running jobs
    # rather than duplicating them, so this is the first real run
    # happening early. Slack stays silent regardless (the webhook gate
    # below is independent of this flag).
    echo "Rehearsal detected (PULL_NUMBER set) - execute mode forced (REHEARSAL ONLY)"
fi

# --- Load secrets (xtrace off so credentials are not logged) ---
set +x

# Jira credentials for tracking-ticket discovery
if [[ -f "${JIRA_USERNAME_PATH}" ]] && [[ -f "${JIRA_API_TOKEN_PATH}" ]]; then
    JIRA_USERNAME="$(<"${JIRA_USERNAME_PATH}")"
    export JIRA_USERNAME
    JIRA_API_TOKEN="$(<"${JIRA_API_TOKEN_PATH}")"
    export JIRA_API_TOKEN
    echo "Jira credentials loaded."
else
    echo "ERROR: Jira credentials not found at ${JIRA_USERNAME_PATH} / ${JIRA_API_TOKEN_PATH}."
    exit 1
fi

# AWS credentials for the S3 build cache and results buckets (the same
# keys the MicroShift e2e bare-metal jobs use for the build cache)
if [[ -f "${AWS_ACCESS_KEY_ID_PATH}" ]] && [[ -f "${AWS_SECRET_ACCESS_KEY_PATH}" ]]; then
    AWS_ACCESS_KEY_ID="$(<"${AWS_ACCESS_KEY_ID_PATH}")"
    export AWS_ACCESS_KEY_ID
    AWS_SECRET_ACCESS_KEY="$(<"${AWS_SECRET_ACCESS_KEY_PATH}")"
    export AWS_SECRET_ACCESS_KEY
    export AWS_REGION="${AWS_REGION:-us-west-2}"
    echo "AWS credentials loaded."
else
    echo "WARNING: AWS credentials not found - release-testing preflight will fail."
fi

# Route internal Red Hat services (Brew, GitLab, Errata) through the CI
# squid proxy: the build farm has no VPN, and brewweb/errata are not in
# the cluster DNS forward zones. The proxy resolves and reaches them
# from the corp network (the same pattern the ROSA backplane jobs use).
export INTERNAL_HTTP_PROXY="${INTERNAL_HTTP_PROXY:-http://squid.corp.redhat.com:3128}"

# GitHub App token for gh operations on openshift/microshift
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
    SLACK_WEBHOOK_URL="$(<"${SLACK_WEBHOOK_FILE}")"
    export SLACK_WEBHOOK_URL
    export SLACK_WEBHOOK_URL_NOTIFICATIONS="${SLACK_WEBHOOK_URL}"
    echo "Slack webhooks loaded."
else
    echo "Slack webhooks not configured - notifications will be log-only."
fi

set -x

# REHEARSAL ONLY: install the aws CLI at runtime. The edge-tooling PR
# adds it to the CI image, but the image is built from main and does
# not yet contain it. Remove this block after the PR merges and the
# image rebuilds.
python3 -m pip install --quiet awscli

# REHEARSAL ONLY - revert before merge. The edge-tooling-ai-helpers
# image is built from main and does not yet contain the executor PR's
# code; clone the PR branch and run from it instead so the rehearsal
# exercises the new code.
git clone --depth 1 \
    https://github.com/kasturinarra/edge-tooling.git \
    --branch microshift-zstream-executor /tmp/edge-tooling-pr
cd /tmp/edge-tooling-pr/plugins/microshift-release/scripts

# Run the executor. Non-zero exit (e.g. Jira discovery failure) fails
# the job, which the Prow Slack reporter surfaces to the channel. The
# per-run state file is ephemeral (fresh pod per run): PR creation is
# idempotent and notification dedup is bounded per cycle by the
# Saturday-to-Monday discovery window.
python3 zstream_executor.py run \
    ${EXECUTE_FLAG} \
    --since 2026-11-27 \
    --state-file "${STATE_FILE}" \
    --ci-poll-interval 1200 \
    --ci-timeout 14400 \
    --json | tee "${ARTIFACT_DIR}/executor-summary.json"
