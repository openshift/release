#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Set the cluster proxy configuration, if present.
if test -s "${SHARED_DIR}/proxy-conf.sh"; then
    echo "setting the proxy"
    # shellcheck disable=SC1091
    source "${SHARED_DIR}/proxy-conf.sh"
fi

# Export cloud credentials so test code can reach cloud APIs directly.
# GCP tests (prepareResourcesForLokiStack, createSecretForGCSBucket, GCL) read
# GOOGLE_APPLICATION_CREDENTIALS; without it the step falls back to the GCE
# metadata server on build04, causing every test to hang until the 90-min
# per-test timeout is reached.
#
# CLUSTER_PROFILE_DIR is only set for jobs that use a cluster profile. Jobs that
# claim a cluster from a pool have none, so skip the exports for them.
if [[ -n "${CLUSTER_PROFILE_DIR:-}" ]]; then
    if [[ -f "${CLUSTER_PROFILE_DIR}/gce.json" ]]; then
        export GOOGLE_APPLICATION_CREDENTIALS="${CLUSTER_PROFILE_DIR}/gce.json"
    fi
    if [[ -f "${CLUSTER_PROFILE_DIR}/.awscred" ]]; then
        export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
    fi
    if [[ -f "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json" ]]; then
        export AZURE_AUTH_LOCATION="${CLUSTER_PROFILE_DIR}/osServicePrincipal.json"
    fi
fi

# The test framework writes kubeconfig copies and temporary files under HOME, which
# is not writable for the random UID the step runs as.
export HOME=/tmp/home
mkdir -p "${HOME}"

# ci-operator sets NAMESPACE to the build farm namespace for this job, not the
# claimed test cluster. Unset it so nothing in the test binary's process tree
# can pick it up as a default namespace for the target cluster.
unset NAMESPACE

TESTS_EXT=openshift-logging-e2e-tests-tests-ext

# SHARED_DIR is a Kubernetes Secret (1 MiB total): stay well below that.
readonly QE_AGENT_SHARED_DIR_BUDGET=$((900 * 1024))

# The output of run-suite, kept for the qe-agent.
readonly TEST_OUTPUT="/tmp/qe-agent-test-output.log"

# Dump the operator state next to the test results to ease debugging of failures.
function collect_operator_state() {
    echo "Collecting operator state into ${ARTIFACT_DIR}"
    oc get csv -A -o wide > "${ARTIFACT_DIR}/csv.txt" 2>&1 || true
    for ns in openshift-logging openshift-operators-redhat; do
        oc get sub,og,installplan,deploy,ds,pod -n "${ns}" -o wide > "${ARTIFACT_DIR}/${ns}-resources.txt" 2>&1 || true
    done
}

# Copy reduced JUnit XMLs (see the XSL below) into SHARED_DIR for the qe-agent.
# Sets junit_copied, junit_truncated and junit_skipped in the caller.
# Must never fail the step.
function copy_junit_xmls_for_qe_agent() {
    junit_copied=0
    junit_truncated=false
    junit_skipped=""
    rm -f "${SHARED_DIR}"/qe-agent-junit-*.xml 2>/dev/null || true

    if ! command -v xsltproc >/dev/null 2>&1; then
        echo "WARNING: xsltproc not found, skipping the JUnit copy for the qe-agent." >&2
        junit_skipped="no-xsltproc"
        return 0
    fi

    local reduce_xsl="${TMPDIR:-/tmp}/qe-agent-reduce-junit.xsl"
    if ! cat > "${reduce_xsl}" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!-- Drop the test output of passing testcases; copy everything else. -->
<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
  <xsl:output method="xml" encoding="UTF-8"
              cdata-section-elements="system-out system-err failure error"/>
  <xsl:template match="@*|node()">
    <xsl:copy>
      <xsl:apply-templates select="@*|node()"/>
    </xsl:copy>
  </xsl:template>
  <xsl:template match="testcase[not(failure) and not(error)]/system-out"/>
  <xsl:template match="testcase[not(failure) and not(error)]/system-err"/>
</xsl:stylesheet>
EOF
    then
        echo "WARNING: could not write ${reduce_xsl}, skipping the JUnit copy for the qe-agent." >&2
        junit_skipped="xsl-unwritable"
        return 0
    fi

    local i=0
    local junit_seen=0
    local xml
    while IFS= read -r xml; do
        junit_seen=$((junit_seen + 1))
        if xsltproc --nonet "${reduce_xsl}" "${xml}" > "${SHARED_DIR}/qe-agent-junit-${i}.xml" 2>/dev/null; then
            junit_copied=$((junit_copied + 1))
            i=$((i + 1))
        else
            rm -f "${SHARED_DIR}/qe-agent-junit-${i}.xml" 2>/dev/null || true
            echo "WARNING: could not copy ${xml} into SHARED_DIR for the qe-agent." >&2
        fi
    done < <(find "${ARTIFACT_DIR}" -name "*.xml" 2>/dev/null | sort)

    if [[ "${junit_copied}" -eq 0 ]]; then
        # No reports at all stays unexplained on purpose (junit-triage.md).
        if [[ "${junit_seen}" -gt 0 ]]; then
            junit_skipped="reduce-failed"
        fi
        return 0
    fi

    local total_bytes
    total_bytes="$(du -sb "${SHARED_DIR}" 2>/dev/null | cut -f1)" || true
    # Fail closed: an unreadable size counts as over budget.
    total_bytes="${total_bytes:-$((QE_AGENT_SHARED_DIR_BUDGET + 1))}"
    if ((total_bytes > QE_AGENT_SHARED_DIR_BUDGET)); then
        echo "WARNING: SHARED_DIR is ${total_bytes} bytes with the JUnit copies (budget ${QE_AGENT_SHARED_DIR_BUDGET}), removing the copies." >&2
        rm -f "${SHARED_DIR}"/qe-agent-junit-*.xml 2>/dev/null || true
        junit_copied=0
        junit_truncated=true
    fi
}

# Share the output of the failed tests with the qe-agent. For a failed test, the JUnit report has only the final error.
# SHARED_DIR has to stay below 700 KiB with it, 16 KiB of which are left for qe-agent-context.json.
# Must never fail the step.
function copy_test_output_for_qe_agent() {
    rm -f "${SHARED_DIR}/qe-agent-test-output.log.gz" 2>/dev/null || true
    [[ -s "${TEST_OUTPUT}" ]] || return 0

    # run-suite prints one JSON object per test. Only the end of a long output is kept.
    local failed_output="${TEST_OUTPUT}.failed" output_gz="${TEST_OUTPUT}.gz"
    if ! jq -Rr 'fromjson? | objects | select(.result != "passed" and .result != "skipped")
        | "=== \(.name): \(.result), \(.startTime) to \(.endTime)\n\(.output // "")\n\(.error // "")\n"' "${TEST_OUTPUT}" \
        | tail -c 2097152 > "${failed_output}"; then
        echo "WARNING: could not extract the output of the failed tests for the qe-agent." >&2
        return 0
    fi
    [[ -s "${failed_output}" ]] || return 0
    gzip -c "${failed_output}" > "${output_gz}" || return 0

    local size shared_bytes
    size="$(wc -c < "${output_gz}")" || return 0
    shared_bytes="$(du -sb "${SHARED_DIR}" 2>/dev/null | cut -f1)" || return 0
    if ((size + shared_bytes >= 700416)); then
        echo "WARNING: the test output (${size} bytes) does not fit SHARED_DIR (${shared_bytes} bytes used), not sharing it with the qe-agent." >&2
        return 0
    fi
    cp "${output_gz}" "${SHARED_DIR}/qe-agent-test-output.log.gz" || true
}

# Write a flat context file and JUnit XMLs to SHARED_DIR for the qe-agent post-step.
# SHARED_DIR only supports flat files (no subdirectories); subdirs are not propagated between steps.
function notify_qe_agent() {
    local has_failures=false
    grep -rqE '<(failure|error)[ >]' "${ARTIFACT_DIR}" 2>/dev/null && has_failures=true

    # The qe-agent exits early when there are no failures: skip the copy then.
    local junit_copied=0
    local junit_truncated=false
    local junit_skipped=""
    if [[ "${has_failures}" == "true" ]]; then
        copy_junit_xmls_for_qe_agent
        copy_test_output_for_qe_agent
    fi

    # Where humans find the unreduced report: the artifacts of this step's pod.
    local junit_full_report=""
    if [[ -n "${report_name:-}" && -s "${ARTIFACT_DIR}/${report_name}" ]]; then
        junit_full_report="${ARTIFACT_DIR}/${report_name}"
    fi

    cat > "${SHARED_DIR}/qe-agent-context.json" <<EOF
{
  "step_script_ref": "openshift-observability/logging-e2e-tests/openshift-observability-logging-e2e-tests-commands.sh",
  "has_test_failures": ${has_failures},
  "junit_truncated": ${junit_truncated},
  "junit_skipped": "${junit_skipped}",
  "junit_full_report": "${junit_full_report}",
  "env": {
    "TEST_SUITE": "${TEST_SUITE:-}"
  }
}
EOF
    echo "QE agent context and ${junit_copied} reduced JUnit XML(s) written to SHARED_DIR (has_test_failures=${has_failures}, junit_truncated=${junit_truncated})"
}

# Best effort: under errexit a failing helper would override the test exit code.
trap 'collect_operator_state || true; notify_qe_agent || true' EXIT

# Prow picks up JUnit reports named junit*.xml from ARTIFACT_DIR.
report_name="junit_$(echo "${TEST_SUITE}" | tr '/-' '__').xml"

echo "Tests selected by suite ${TEST_SUITE}:"
"${TESTS_EXT}" list tests --suite "${TEST_SUITE}" -o names

echo "Running suite ${TEST_SUITE}"
# --output jsonl streams results as they complete rather than batching to the end.
# timeout -s INT at 5h45m (20700s) gives run-suite time to flush junit and trigger
# the EXIT trap before Prow's 6h pod timeout fires a SIGKILL.
timeout -s INT 20700 "${TESTS_EXT}" run-suite "${TEST_SUITE}" --max-concurrency "${TEST_MAX_CONCURRENCY:-1}" --output jsonl --junit-path "${ARTIFACT_DIR}/${report_name}" | tee "${TEST_OUTPUT}" || true

# run-suite exits 0 even when individual tests fail, because every spec in this
# extension is tagged with an "informing" lifecycle (see the openshift-logging-e2e-tests
# cmd/main.go registration), so its own exit code can't be trusted to reflect test
# results. Check the JUnit report directly instead, so this step - and the PRGate
# check - actually fails when a test fails.
if [[ ! -s "${ARTIFACT_DIR}/${report_name}" ]]; then
    echo "No JUnit report was produced for suite ${TEST_SUITE}, treating as a failure."
    exit 1
elif grep -qE '<(failure|error)[ >]' "${ARTIFACT_DIR}/${report_name}"; then
    echo "Tests in suite ${TEST_SUITE} failed, check the logs and ${report_name} for more details."
    exit 1
else
    echo "All tests in suite ${TEST_SUITE} passed."
fi
