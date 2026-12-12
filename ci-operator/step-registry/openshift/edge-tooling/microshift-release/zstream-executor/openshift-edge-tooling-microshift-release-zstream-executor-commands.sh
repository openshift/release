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

# GitHub App token for gh operations on openshift/microshift.
# Every step reports failure explicitly: under 'set -euo pipefail' an
# unguarded gh-token, curl or JSON-parse failure would kill the script
# before reaching the warning below — and with xtrace off in this
# section, the job would die with no explanation at all. Requests are
# bounded so a hung connection cannot stall the job either.
generate_gh_app_token() {
    local app_id jwt install_id token
    local -a gh_curl=(curl -sS --fail --connect-timeout 10 --max-time 30)
    app_id="$(<"${GITHUB_APP_ID_PATH}")" || return 1
    [[ -n "${app_id}" ]] || return 1
    jwt="$(gh-token generate --app-id "${app_id}" \
        --key "${GITHUB_KEY_PATH}" --jwt --token-only)" || return 1
    [[ -n "${jwt}" ]] || return 1
    install_id="$("${gh_curl[@]}" \
        -H "Authorization: Bearer ${jwt}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/openshift/microshift/installation" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')" \
        || return 1
    [[ -n "${install_id}" ]] || return 1
    token="$("${gh_curl[@]}" -X POST \
        -H "Authorization: Bearer ${jwt}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/app/installations/${install_id}/access_tokens" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')" \
        || return 1
    [[ -n "${token}" && "${token}" != "None" ]] || return 1
    export GH_TOKEN="${token}"
}

if [[ -f "${GITHUB_APP_ID_PATH}" ]] && [[ -f "${GITHUB_KEY_PATH}" ]]; then
    if generate_gh_app_token; then
        echo "GitHub token generated."
    else
        echo "WARNING: failed to generate GitHub token - gh operations will be unavailable."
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
