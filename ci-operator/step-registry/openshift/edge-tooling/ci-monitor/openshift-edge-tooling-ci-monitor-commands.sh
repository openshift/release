#!/bin/bash
set -euo pipefail
set +x

echo "=== Edge OCP CI Monitor ==="

WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "${WORK_DIR}"' EXIT
MONITOR_DIR="${EDGE_TOOLING_DIR}/edge-ocp-ci-monitor"
REPORT_STEM="${ARTIFACT_DIR}/edge-ci-monitor-summary"

# Use the SDK in the image for public Prow artifacts and keep its config writable.
export CLOUDSDK_CONFIG="${WORK_DIR}/gcloud"
export CLOUDSDK_AUTH_DISABLE_CREDENTIALS=true

# The monitor writes the base dashboard before it starts Chai and updates it as analyses finish.
# Write directly to the artifact directory so the base report survives termination during Chai.
args=(--output "${REPORT_STEM}.html" --json)
if [[ -n "${MONITOR_VERSIONS}" ]]; then
    args+=(--versions "${MONITOR_VERSIONS}")
fi
if [[ "${SKIP_PROW}" == "true" ]]; then
    args+=(--skip-prow)
fi
if [[ "${WITH_TIMING}" == "true" ]]; then
    args+=(--with-timing)
fi
if [[ -n "${PAYLOAD_COUNT}" ]]; then
    args+=(--payloads "${PAYLOAD_COUNT}")
fi

# The monitor can still generate a dashboard if Chai credentials are unavailable.
CHAI_MCP_TOKEN=$(cat /var/run/chai-bot/mcp-token 2>/dev/null || true)
CHAI_MCP_URL=$(cat /var/run/chai-bot/mcp-url 2>/dev/null || true)

cd "${WORK_DIR}"
START_SECONDS=${SECONDS}
MONITOR_LOG="${ARTIFACT_DIR}/edge-ci-monitor.log"
pipeline_status=(0 0)
# Send stderr to tee for live diagnostics and keep the machine-readable stdout separate.
CHAI_MCP_TOKEN="${CHAI_MCP_TOKEN}" CHAI_MCP_URL="${CHAI_MCP_URL}" PYTHONPATH="${MONITOR_DIR}" \
    python -u -m edge_ocp_ci_monitor "${args[@]}" \
    2>&1 > "${WORK_DIR}/monitor.stdout" | tee "${MONITOR_LOG}" || pipeline_status=("${PIPESTATUS[@]}")
unset CHAI_MCP_TOKEN CHAI_MCP_URL
MONITOR_EXIT=${pipeline_status[0]}
if [[ "${MONITOR_EXIT}" -eq 0 ]]; then
    MONITOR_EXIT=${pipeline_status[1]}
fi

if [[ "${MONITOR_EXIT}" -eq 0 && ! -s "${REPORT_STEM}.html" ]]; then
    echo "Edge OCP CI Monitor finished without a dashboard." >&2
    MONITOR_EXIT=1
fi

share_monitor_results() {
    local jobs_file="${SHARED_DIR}/failing-jobs.txt"
    local status_file="${SHARED_DIR}/chai-analysis-status.txt"
    local report_file="${SHARED_DIR}/monitor-report.json"

    if [[ "${MONITOR_EXIT}" -eq 0 ]]; then
        sed -nE '/^(BLOCKING|INFORMING)\|/p' "${WORK_DIR}/monitor.stdout" \
            | cut -d '|' -f 1-6 | sort -u > "${jobs_file}" || return
        sed -nE 's/^[0-9:]+ INFO +edge_ocp_ci_monitor — Chai analysis: (complete|partial|unavailable|not_needed) \(([0-9]+\/[0-9]+) targets\).*/\1 \2/p' \
            "${MONITOR_LOG}" | tail -n 1 > "${status_file}" || return
        if [[ ! -s "${REPORT_STEM}.json" ]] || ! cp "${REPORT_STEM}.json" "${report_file}"; then
            rm -f -- "${report_file}" || true
            echo "Could not share the monitor report for Slack triage." >&2
        fi
    else
        # A readable JSON report supplies the collected counts even when stdout is incomplete.
        jq -ej '
            .streams | arrays
            | [ .[] | .version as $version | .payloads[] | .tag as $payload
                | .edge_jobs[]
                | select(.result == "F" and (.job_type == "blocking" or .job_type == "informing"))
                | [(.job_type | ascii_upcase), .name, .prow_url, (.topology // ""), $version, $payload]
                | join("|") + "\n" ]
            | unique | join("")
        ' "${REPORT_STEM}.json" > "${jobs_file}" || return
        printf '%s\n' failed > "${status_file}" || return
    fi

    if [[ -s "${REPORT_STEM}.sippy-summary.json" ]]; then
        cp "${REPORT_STEM}.sippy-summary.json" "${SHARED_DIR}/sippy-summary.json" || return
    fi
    touch "${SHARED_DIR}/monitor-completed"
}

# The collector writes the dashboard, Sippy summary, and JSON before invoking Chai.
# Publish the handoff only after the required collection outputs are available.
if [[ -s "${REPORT_STEM}.html" ]] &&
    { [[ "${MONITOR_EXIT}" -eq 0 ]] || [[ -s "${REPORT_STEM}.sippy-summary.json" && -s "${REPORT_STEM}.json" ]]; }; then
    share_monitor_results || {
        SHARE_EXIT=$?
        echo "Could not prepare Edge OCP CI Monitor results for Slack." >&2
        if [[ "${MONITOR_EXIT}" -eq 0 ]]; then
            MONITOR_EXIT=${SHARE_EXIT}
        fi
    }
fi

FAILURES=0
FAILURE=""
if [[ "${MONITOR_EXIT}" -ne 0 ]]; then
    FAILURES=1
    FAILURE="<failure message=\"Edge OCP CI Monitor failed (exit ${MONITOR_EXIT}). See edge-ci-monitor.log.\"/>"
fi
DURATION=$(( SECONDS - START_SECONDS ))
JUNIT_EXIT=0
cat > "${ARTIFACT_DIR}/junit_ci-monitor.xml" <<EOF || JUNIT_EXIT=$?
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="edge-ci-monitor" tests="1" failures="${FAILURES}" time="${DURATION}">
  <testcase name="[sig-edge-enablement] CI monitor" time="${DURATION}">${FAILURE}</testcase>
</testsuite>
EOF
if [[ "${MONITOR_EXIT}" -eq 0 ]]; then
    exit "${JUNIT_EXIT}"
fi
exit "${MONITOR_EXIT}"
