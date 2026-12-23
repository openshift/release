#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Copies a file to SHARED_DIR. SHARED_DIR is limited to 1 MiB in total, for all steps of the job, and going over it
# loses everything this step shares: a file is copied only if the total stays below 700 KiB.
function share_file() {
    local size shared_size
    size=$(wc -c < "$1") || return 1
    shared_size=$(find -L "${SHARED_DIR}" -type f -exec cat {} + 2>/dev/null | wc -c) || true
    # 700 KiB, less 16 KiB for qe-agent-context.json, which is written last.
    if (( size + shared_size >= 700416 )); then
        echo "Not shared with the qe-agent: $1 (${size} bytes, SHARED_DIR already holds ${shared_size} bytes)."
        return 1
    fi
    cp "$1" "${SHARED_DIR}/$2" 2>/dev/null
}

# Write a flat context file to SHARED_DIR so the qe-agent post-step can detect failures.
# SHARED_DIR only supports flat files (no subdirectories); subdirs are not propagated between steps.
function notify_qe_agent() {
    local rc=$? has_failures=false
    grep -rqE '<(failure|error)[ >]' "${ARTIFACT_DIR}" 2>/dev/null && has_failures=true
    # Chainsaw can end before it writes a report.
    [[ "${rc}" -ne 0 && -s "${TEST_OUTPUT}" ]] && has_failures=true

    local i=0 junit_truncated=false xml
    if [[ "${has_failures}" == "true" ]]; then
        while IFS= read -r xml; do
            if share_file "${xml}" "qe-agent-junit-${i}.xml"; then i=$((i + 1)); else junit_truncated=true; fi
        done < <(grep -rlE --include='*.xml' '<(failure|error)[ >]' "${ARTIFACT_DIR}" 2>/dev/null)

        # The JUnit reports hold only the assertion error. The test output has the times, events and pod logs too.
        # Only the end of a long log is kept, and less of it when SHARED_DIR has no room.
        local test_output="/tmp/qe-agent-test-output.log.gz" bytes
        for bytes in 2097152 262144; do
            [[ -s "${TEST_OUTPUT}" ]] && tail -c "${bytes}" "${TEST_OUTPUT}" | gzip > "${test_output}" &&
                share_file "${test_output}" "qe-agent-test-output.log.gz" &&
                echo "Shared up to the last ${bytes} bytes of the test output with the qe-agent." && break
        done
    fi

    cat > "${SHARED_DIR}/qe-agent-context.json" <<EOF
{
  "step_script_ref": "distributed-tracing/tests/disconnected/distributed-tracing-tests-disconnected-commands.sh",
  "has_test_failures": ${has_failures},
  "junit_truncated": ${junit_truncated},
  "junit_full_report": "${ARTIFACT_DIR}",
  "env": {}
}
EOF
    echo "QE agent context and ${i} JUnit XML(s) written to SHARED_DIR (has_test_failures=${has_failures})"
}
TEST_OUTPUT="/tmp/qe-agent-test-output.log"
# Copies the output to TEST_OUTPUT too. A failed write must not fail the tests.
function keep_output() {
    tee -a "${TEST_OUTPUT}" || true
}
trap notify_qe_agent EXIT

# Unset environment variables which conflict with Chainsaw
unset NAMESPACE

# setup proxy
if test -f "${SHARED_DIR}/proxy-conf.sh"
then
    source "${SHARED_DIR}/proxy-conf.sh"
fi

#Copy the distributed-tracing-qe repo files to a writable directory.
cp -R /tmp/distributed-tracing-qe /tmp/distributed-tracing-tests && cd /tmp/distributed-tracing-tests

# Execute Distributed Tracing tests
chainsaw test \
--quiet \
--report-name "junit_distributed_tracing_disconnected" \
--report-path "$ARTIFACT_DIR" \
--report-format "XML" \
--test-dir \
tests/e2e-disconnected 2>&1 | keep_output
