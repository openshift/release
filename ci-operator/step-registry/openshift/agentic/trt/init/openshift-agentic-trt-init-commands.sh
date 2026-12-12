#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "=== TRT Init ==="

# Planning follow-up has a public-only intake. Its issue text stays out of logs.
planning_followup=false
if [[ "${TRT_STANDALONE_PR_FOLLOWUP:-}" == true &&
      -n "${MULTISTAGE_PARAM_OVERRIDE_PLANNING_ISSUE_KEY:-${PLANNING_ISSUE_KEY:-}}" ]]; then
    planning_followup=true
    umask 077
fi

# --- Gangway overrides ---
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_JIRA_ISSUE_KEY:-}" ]]; then
    "${planning_followup}" || echo "Applying Gangway override: JIRA_ISSUE_KEY=${MULTISTAGE_PARAM_OVERRIDE_JIRA_ISSUE_KEY}"
    JIRA_ISSUE_KEY="${MULTISTAGE_PARAM_OVERRIDE_JIRA_ISSUE_KEY}"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_PLANNING_ISSUE_KEY:-}" ]]; then
    "${planning_followup}" || echo "Applying Gangway override: PLANNING_ISSUE_KEY=${MULTISTAGE_PARAM_OVERRIDE_PLANNING_ISSUE_KEY}"
    PLANNING_ISSUE_KEY="${MULTISTAGE_PARAM_OVERRIDE_PLANNING_ISSUE_KEY}"
fi

[[ -n "${JIRA_ISSUE_KEY:-}" ]] || { echo "ERROR: JIRA_ISSUE_KEY is required."; exit 1; }
[[ -n "${UPSTREAM_REPO:-}" ]] || { echo "ERROR: UPSTREAM_REPO is required."; exit 1; }
[[ -n "${FORK_REPO:-}" ]] || { echo "ERROR: FORK_REPO is required."; exit 1; }

"${planning_followup}" || echo "Issue: ${JIRA_ISSUE_KEY} | Upstream: ${UPSTREAM_REPO} | Fork: ${FORK_REPO}"

# --- Validate GitHub tokens from github-app-auth step ---
for f in gh-fork-token gh-upstream-token github-app-auth.sh github-app-token-outputs; do
    [[ -f "${SHARED_DIR}/${f}" ]] || { echo "ERROR: ${f} not found in SHARED_DIR. Run trt-github-app-auth step first."; exit 1; }
done
echo "GitHub tokens validated."

fetch_issue() {
    local key=$1 fields=$2 destination=$3
    local curl_options=()
    # Planning follow-up must not inherit credentials or redirects from curlrc.
    if "${planning_followup}"; then
        curl_options+=(--disable)
    fi
    curl "${curl_options[@]}" -sf --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 5 \
        "https://redhat.atlassian.net/rest/api/2/issue/${key}?fields=${fields}" > "${destination}"
}

jira_fields=summary,description,status,labels,comment,attachment,issuetype,priority

if "${planning_followup}"; then
    jira_key_pattern='^[A-Z][A-Z0-9]*-[1-9][0-9]*$'
    if [[ ! "${JIRA_ISSUE_KEY}" =~ ${jira_key_pattern} ||
          ! "${PLANNING_ISSUE_KEY}" =~ ${jira_key_pattern} ||
          "${JIRA_ISSUE_KEY}" == "${PLANNING_ISSUE_KEY}" ]]; then
        echo "ERROR: Provide distinct valid Jira parent and planning subtask keys."
        exit 1
    fi

    public_fields=summary,description,issuetype,parent,security
    if ! fetch_issue "${JIRA_ISSUE_KEY}" "${public_fields}" "${SHARED_DIR}/jira-issue.json" ||
       ! fetch_issue "${PLANNING_ISSUE_KEY}" "${public_fields}" "${SHARED_DIR}/planning-issue.json"; then
        echo "ERROR: Could not read both Jira issues anonymously."
        exit 1
    fi
    printf '%s\n' "${JIRA_ISSUE_KEY}" > "${SHARED_DIR}/jira-issue-key"
    printf '%s\n' "${PLANNING_ISSUE_KEY}" > "${SHARED_DIR}/planning-issue-key"
    echo "Fetched public Jira context for planning follow-up."
    exit 0
fi

# --- Persist issue key ---
echo "${JIRA_ISSUE_KEY}" > "${SHARED_DIR}/jira-issue-key"

# --- Fetch Jira issue ---
echo "Fetching issue details from Jira..."
fetch_issue "${JIRA_ISSUE_KEY}" "${jira_fields}" "${SHARED_DIR}/jira-issue.json" || {
    echo "ERROR: Failed to fetch issue ${JIRA_ISSUE_KEY} from Jira."; exit 1;
}

echo "Summary: $(jq -r '.fields.summary // "No summary"' "${SHARED_DIR}/jira-issue.json")"

# --- Optionally fetch planning subtask ---
if [[ -n "${PLANNING_ISSUE_KEY:-}" ]]; then
    echo "Planning subtask: ${PLANNING_ISSUE_KEY}"
    echo "${PLANNING_ISSUE_KEY}" > "${SHARED_DIR}/planning-issue-key"

    echo "Fetching planning subtask details from Jira..."
    fetch_issue "${PLANNING_ISSUE_KEY}" "${jira_fields}" "${SHARED_DIR}/planning-issue.json" || {
        echo "ERROR: Failed to fetch planning subtask ${PLANNING_ISSUE_KEY} from Jira."; exit 1;
    }

    echo "Planning summary: $(jq -r '.fields.summary // "No summary"' "${SHARED_DIR}/planning-issue.json")"
fi

echo "=== TRT Init Complete ==="
