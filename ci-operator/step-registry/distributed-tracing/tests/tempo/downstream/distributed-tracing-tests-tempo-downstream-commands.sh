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
  "step_script_ref": "distributed-tracing/tests/tempo/downstream/distributed-tracing-tests-tempo-downstream-commands.sh",
  "has_test_failures": ${has_failures},
  "junit_truncated": ${junit_truncated},
  "junit_full_report": "${ARTIFACT_DIR}",
  "env": {
    "MULTISTAGE_PARAM_OVERRIDE_TEMPO_TESTS_BRANCH": "${MULTISTAGE_PARAM_OVERRIDE_TEMPO_TESTS_BRANCH:-}"
  }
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

# Used for downstream testing.
# Set the Go path and Go cache environment variables
export GOPATH=/tmp/go
export GOBIN=/tmp/go/bin
export GOCACHE=/tmp/.cache/go-build

# Create the /tmp/go/bin and build cache directories, and grant read and write permissions to all users
mkdir -p /tmp/go/bin $GOCACHE \
  && chmod -R 777 /tmp/go/bin $GOPATH $GOCACHE

if [[ -z "${MULTISTAGE_PARAM_OVERRIDE_TEMPO_TESTS_BRANCH:-}" ]]; then
  echo "ERROR: MULTISTAGE_PARAM_OVERRIDE_TEMPO_TESTS_BRANCH is not set. Provide it via steps.env in the job config or via Gangway API pod_spec_options."
  exit 1
fi

git clone https://github.com/os-observability/tempo-operator.git /tmp/tempo-tests
cd /tmp/tempo-tests
git checkout "${MULTISTAGE_PARAM_OVERRIDE_TEMPO_TESTS_BRANCH}"
make build

# Enable user workload monitoring.
oc apply -f tests/e2e-openshift/_common/user-workload-monitoring.yaml

# Remove test cases to be skipped from the test run
IFS=' ' read -ra SKIP_TEST_ARRAY <<< "$SKIP_TESTS"
SKIP_TESTS_TO_REMOVE=""
INVALID_TESTS=""
for test in "${SKIP_TEST_ARRAY[@]}"; do
  if [[ "$test" == tests/* ]]; then
    SKIP_TESTS_TO_REMOVE+=" $test"
  else
    INVALID_TESTS+=" $test"
  fi
done

if [[ -n "$INVALID_TESTS" ]]; then
  echo "These test cases are not valid to be skipped: $INVALID_TESTS"
fi

if [[ -n "$SKIP_TESTS_TO_REMOVE" ]]; then
  rm -rf $SKIP_TESTS_TO_REMOVE
fi

# Unset environment variable which conflicts with Chainsaw
unset NAMESPACE

# Initialize a variable to keep track of errors
any_errors=false

# Execute Tempo e2e tests
chainsaw test \
--quiet \
--config .chainsaw-openshift.yaml \
--report-name "junit_tempo_e2e" \
--report-path "$ARTIFACT_DIR" \
--report-format "XML" \
--test-dir \
tests/e2e \
tests/e2e-openshift \
tests/e2e-openshift-serverless \
tests/e2e-openshift-ossm \
tests/e2e-openshift-object-stores \
tests/e2e-long-running \
tests/e2e-openshift-tshirt-sizes \
tests/operator-metrics 2>&1 | keep_output || any_errors=true

# Execute TLS profile tests last: they patch the cluster-wide APIServer resource,
# triggering node-level TLS reconciliation that would disrupt concurrently running tests.
chainsaw test \
--quiet \
--config .chainsaw-openshift.yaml \
--report-name "junit_tempo_e2e_tls_profile" \
--report-path "$ARTIFACT_DIR" \
--report-format "XML" \
--test-dir \
tests/e2e-openshift-tls-profile 2>&1 | keep_output || any_errors=true

# Check if any errors occurred
if $any_errors; then
  echo "Tests failed, check the logs for more details."
  exit 1
else
  echo "All the tests passed."
fi
