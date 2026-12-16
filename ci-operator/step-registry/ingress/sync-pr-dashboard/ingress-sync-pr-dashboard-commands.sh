#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail
set +x

echo "=== NI&D PR Dashboard Headless Sync ==="
echo "Started at $(date -u '+%Y-%m-%d %H:%M:%S UTC')"

CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
export CLAUDE_CONFIG_DIR

# --- Gangway parameter overrides ---
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_CLAUDE_MODEL:-}" ]]; then
    echo "Applying Gangway override: CLAUDE_MODEL=${MULTISTAGE_PARAM_OVERRIDE_CLAUDE_MODEL}"
    CLAUDE_MODEL="${MULTISTAGE_PARAM_OVERRIDE_CLAUDE_MODEL}"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REPO:-}" ]]; then
    echo "Applying Gangway override: AI_HELPERS_REPO=${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REPO}"
    AI_HELPERS_REPO="${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REPO}"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REF:-}" ]]; then
    echo "Applying Gangway override: AI_HELPERS_REF=${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REF}"
    AI_HELPERS_REF="${MULTISTAGE_PARAM_OVERRIDE_AI_HELPERS_REF}"
fi

# --- Verify Vertex AI credentials ---
if [[ -z "${GOOGLE_APPLICATION_CREDENTIALS:-}" || ! -r "${GOOGLE_APPLICATION_CREDENTIALS}" ]]; then
    echo "ERROR: GOOGLE_APPLICATION_CREDENTIALS is not set or not readable."
    exit 1
fi

# --- Mint short-lived GitHub App installation token (xtrace stays off) ---
if [[ ! -r "${GITHUB_APP_ID_PATH:-}" || ! -r "${GITHUB_APP_PRIVATE_KEY_PATH:-}" ]]; then
    echo "ERROR: GitHub App credentials missing at GITHUB_APP_ID_PATH / GITHUB_APP_PRIVATE_KEY_PATH."
    exit 1
fi

mint_github_app_token() {
    local app_id now header payload signature jwt install_resp install_id token_resp token
    app_id="$(tr -d '[:space:]' < "${GITHUB_APP_ID_PATH}")"
    if [[ -z "${app_id}" ]]; then
        echo "ERROR: GitHub App ID file is empty." >&2
        return 1
    fi
    now="$(date +%s)"
    header="$(printf '{"alg":"RS256","typ":"JWT"}' | base64 | tr -d '=\n' | tr '/+' '_-')"
    payload="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "${app_id}" | base64 | tr -d '=\n' | tr '/+' '_-')"
    signature="$(printf '%s.%s' "${header}" "${payload}" | openssl dgst -sha256 -sign "${GITHUB_APP_PRIVATE_KEY_PATH}" | base64 | tr -d '=\n' | tr '/+' '_-')" || {
        echo "ERROR: Failed to sign GitHub App JWT." >&2
        return 1
    }
    jwt="${header}.${payload}.${signature}"

    install_resp="$(curl -fsS --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 5 \
        -H "Authorization: Bearer ${jwt}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/orgs/${GITHUB_APP_ORG}/installation")" || {
        echo "ERROR: Failed to resolve GitHub App installation for org '${GITHUB_APP_ORG}'." >&2
        return 1
    }
    install_id="$(jq -re '.id // empty' <<< "${install_resp}")" || {
        echo "ERROR: GitHub App installation response contained no installation ID." >&2
        return 1
    }

    # Project updates use organization permissions. Reviewer sync comments on PRs in the NI&D repositories.
    token_resp="$(curl -fsS --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 5 \
        -X POST \
        -H "Authorization: Bearer ${jwt}" \
        -H "Accept: application/vnd.github+json" \
        -H "Content-Type: application/json" \
        --data-binary '{
            "permissions": {
                "metadata": "read",
                "organization_projects": "write",
                "pull_requests": "write"
            },
            "repositories": [
                "aws-load-balancer-controller",
                "aws-load-balancer-operator",
                "bgp-cloud-connector",
                "cluster-dns-operator",
                "cluster-ingress-operator",
                "coredns",
                "coredns-ocp-dnsnameresolver",
                "external-dns",
                "external-dns-operator",
                "network-edge-tools",
                "route-controller-manager",
                "router"
            ]
        }' \
        "https://api.github.com/app/installations/${install_id}/access_tokens")" || {
        echo "ERROR: Failed to mint GitHub App installation access token." >&2
        return 1
    }
    token="$(jq -re '.token // empty' <<< "${token_resp}")" || {
        echo "ERROR: GitHub App access_tokens response contained no token." >&2
        return 1
    }
    printf '%s' "${token}"
}

GH_TOKEN="$(mint_github_app_token)"
GITHUB_TOKEN="${GH_TOKEN}"
export GH_TOKEN GITHUB_TOKEN
echo "GitHub App installation token generated for org '${GITHUB_APP_ORG}'."

# --- Load Jira OAuth 2.0 service-account credentials ---
if [[ ! -r "${JIRA_CLIENT_ID_PATH:-}" || ! -r "${JIRA_CLIENT_SECRET_PATH:-}" ]]; then
    echo "ERROR: Jira service-account credentials missing at JIRA_CLIENT_ID_PATH / JIRA_CLIENT_SECRET_PATH."
    exit 1
fi
JIRA_CLIENT_ID="$(tr -d '\r\n' < "${JIRA_CLIENT_ID_PATH}")"
JIRA_CLIENT_SECRET="$(tr -d '\r\n' < "${JIRA_CLIENT_SECRET_PATH}")"
if [[ -z "${JIRA_CLIENT_ID}" || -z "${JIRA_CLIENT_SECRET}" ]]; then
    echo "ERROR: Jira service-account credentials are empty."
    exit 1
fi
export JIRA_CLIENT_ID JIRA_CLIENT_SECRET JIRA_CLOUD_ID
echo "Jira service-account credentials loaded."

# Unset credential file-path variables before invoking the agent
unset GITHUB_APP_ID_PATH GITHUB_APP_PRIVATE_KEY_PATH JIRA_CLIENT_ID_PATH JIRA_CLIENT_SECRET_PATH

# --- Optional: override /opt/ai-helpers for rehearsals ---
if [[ -n "${AI_HELPERS_REPO:-}" ]]; then
    echo "Using custom ai-helpers: ${AI_HELPERS_REPO}@${AI_HELPERS_REF}"
    CUSTOM_DIR="$(mktemp -d /tmp/ai-helpers-custom-XXXXXX)"
    git clone --depth 1 --branch "${AI_HELPERS_REF}" \
        "https://github.com/${AI_HELPERS_REPO}.git" "${CUSTOM_DIR}" \
        || { echo "ERROR: Failed to clone ${AI_HELPERS_REPO}@${AI_HELPERS_REF}"; exit 1; }
    if [[ ! -f "${CUSTOM_DIR}/.claude-plugin/marketplace.json" ]]; then
        echo "ERROR: ${AI_HELPERS_REPO}@${AI_HELPERS_REF} is missing .claude-plugin/marketplace.json."
        exit 1
    fi
    find /opt/ai-helpers -mindepth 1 -delete
    cp -r --no-preserve=mode,ownership,timestamps "${CUSTOM_DIR}/." /opt/ai-helpers/
    rm -rf "${CUSTOM_DIR}"
    echo "Replaced /opt/ai-helpers with ${AI_HELPERS_REPO}@${AI_HELPERS_REF}."
fi

# Prefer claude-latest binary when available in claude-ai-helpers
if command -v claude-latest >/dev/null 2>&1; then
    CLAUDE_LATEST_BIN_DIR="${TMPDIR:-/tmp}/claude-latest-bin"
    mkdir -p "${CLAUDE_LATEST_BIN_DIR}"
    ln -sf "$(command -v claude-latest)" "${CLAUDE_LATEST_BIN_DIR}/claude"
    export PATH="${CLAUDE_LATEST_BIN_DIR}:${PATH}"
fi

echo "Installing nid-team plugin from local ai-helpers marketplace..."
claude plugin install nid-team@ai-helpers

WORKDIR="$(mktemp -d /tmp/nid-pr-dashboard-XXXXXX)"
cd "${WORKDIR}"

REPORT_MD="pr-dashboard-summary.md"
SUMMARY_HTML="pr-dashboard-summary.html"
MARKDOWN_TO_HTML="/opt/ai-helpers/plugins/prow-agent/scripts/markdown_to_html.py"
EXTRACT_METRICS="/opt/ai-helpers/plugins/prow-agent/scripts/extract_metrics.py"
OTEL_LOG="${ARTIFACT_DIR}/claude-otel.jsonl"

copy_reports() {
    if [[ -d "${WORKDIR:-}" && -s "${WORKDIR}/${REPORT_MD}" ]]; then
        cp "${WORKDIR}/${REPORT_MD}" "${ARTIFACT_DIR}/${REPORT_MD}" || true
        if [[ -f "${MARKDOWN_TO_HTML}" ]]; then
            timeout 60 python3 "${MARKDOWN_TO_HTML}" \
                --title "NI&D PR Dashboard Sync Summary" \
                "${WORKDIR}/${REPORT_MD}" \
                "${ARTIFACT_DIR}/${SUMMARY_HTML}" \
                || echo "Warning: could not render ${SUMMARY_HTML}."
        fi
    fi

    if [[ -d "${CLAUDE_CONFIG_DIR}/projects" ]]; then
        tar -czf "${ARTIFACT_DIR}/claude-sessions-$(date +%Y%m%d-%H%M%S).tar.gz" \
            -C "${CLAUDE_CONFIG_DIR}" projects/ 2>/dev/null || true
    fi
}
trap copy_reports EXIT TERM INT

ALLOWED_TOOLS="Bash Read Write Grep Glob Skill"

SYSTEM_PROMPT="You are running an unattended scheduled OpenShift CI job that maintains the Network Ingress & DNS PR Review GitHub Project board (Project #28).
Load and follow the nid-team:sync-pr-dashboard skill without asking interactive questions.
GitHub authentication (GH_TOKEN) and Jira service-account OAuth credentials (JIRA_CLIENT_ID, JIRA_CLIENT_SECRET, JIRA_CLOUD_ID) are already exported in the environment.
Never print, echo, or inspect credential values or environment variables containing tokens or secrets.
After completing Step 1 (sync-dashboard.sh), Step 2 (AI classification of unclassified PR areas), and Step 3 (summary + PR Scrub Assignments + unassigned merges query), write the complete Step 3 markdown report to ${WORKDIR}/${REPORT_MD} using the Write tool in addition to printing it."

PHASE_START="$(date +%s)"
CLAUDE_EXIT=0
timeout 2100 agentic-ci run \
    --backend local \
    --harness claude-code \
    --model "${CLAUDE_MODEL}" \
    --workdir "${WORKDIR}" \
    "/nid-team:sync-pr-dashboard" \
    -- \
    --permission-mode default \
    --allowedTools "${ALLOWED_TOOLS}" \
    --max-turns 80 \
    --append-system-prompt "${SYSTEM_PROMPT}" \
    --verbose \
    || CLAUDE_EXIT=$?

for f in /tmp/agentic-ci-run.*/claude-otel.jsonl; do
    [[ -f "$f" ]] && cat "$f" >> "${OTEL_LOG}"
done
rm -rf /tmp/agentic-ci-run.*

PHASE_DURATION="$(( $(date +%s) - PHASE_START ))"

if [[ -f "${EXTRACT_METRICS}" && -s "${OTEL_LOG}" ]]; then
    python3 "${EXTRACT_METRICS}" "${OTEL_LOG}" "${ARTIFACT_DIR}/claude-session-metrics-autodl.json" \
        || echo "Warning: session metrics extraction failed."
fi

JUNIT_FILE="${ARTIFACT_DIR}/junit_sync-pr-dashboard.xml"
if [[ "${CLAUDE_EXIT}" -eq 0 ]]; then
    cat > "${JUNIT_FILE}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="ingress-sync-pr-dashboard" tests="1" failures="0" time="${PHASE_DURATION}">
  <testcase name="[sig-network-edge] NI&amp;D PR dashboard sync should complete successfully" time="${PHASE_DURATION}"/>
</testsuite>
EOF
else
    cat > "${JUNIT_FILE}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="ingress-sync-pr-dashboard" tests="1" failures="1" time="${PHASE_DURATION}">
  <testcase name="[sig-network-edge] NI&amp;D PR dashboard sync should complete successfully" time="${PHASE_DURATION}">
    <failure message="Claude exited with code ${CLAUDE_EXIT}">ingress-sync-pr-dashboard exited with code ${CLAUDE_EXIT} after ${PHASE_DURATION}s.</failure>
  </testcase>
</testsuite>
EOF
    exit "${CLAUDE_EXIT}"
fi

echo "=== NI&D PR Dashboard Sync complete (${PHASE_DURATION}s) ==="
