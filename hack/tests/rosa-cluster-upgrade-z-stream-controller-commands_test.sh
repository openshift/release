#!/bin/bash
# Offline tests for the rosa-cluster-upgrade-z-stream-controller step:
#   bash hack/tests/rosa-cluster-upgrade-z-stream-controller-commands_test.sh
# Needs bash and jq (the rosa-aws-cli step image has both). Nothing touches the network or a cluster: the
# commands script runs with oc, rosa, curl and mktemp replaced by mocks, so the controller ProwJob lookup can
# be failed deliberately to check the startup-failure artifact, and the success flow can be checked unchanged.
#
# Prow publishes both the build log and the artifacts, so every case asserts that the synthetic credentials
# and the raw server text stay out of both.
#
# These tests live outside the step registry because registry validation only accepts registered step files.
# hack/validate-registry-commands.sh runs only the one test it names, so this file is run on its own; keep the
# command above working for anyone editing the step.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
COMMANDS="${REPO_ROOT}/ci-operator/step-registry/rosa/cluster/upgrade/z-stream/controller/rosa-cluster-upgrade-z-stream-controller-commands.sh"
REAL_MKTEMP="$(command -v mktemp)"
REAL_JQ="$(command -v jq)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "${TEST_ROOT}"' EXIT

# Synthetic values only. They stand in for what a real server message and a real kubeconfig carry, and none of
# them may reach the build log or an artifact.
FAKE_SA_TOKEN='sha256~FAKE-TEST-TOKEN-DO-NOT-USE'
FAKE_OCM_TOKEN='FAKE-OCM-TOKEN-DO-NOT-USE'
FAKE_API_SERVER='https://api.fake-test-cluster.example.com:6443'
RAW_SERVER_MARKER='RAW-SERVER-DETAIL-DO-NOT-PUBLISH'

PASSES=0
FAILURES=0
pass() { PASSES=$(( PASSES + 1 )); echo "PASS: $*"; }
fail() { FAILURES=$(( FAILURES + 1 )); echo "FAIL: $*" >&2; }
expect_eq() {
    # expect_eq <description> <expected> <actual>
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi
}
expect_contains() {
    # expect_contains <description> <needle> <haystack>
    if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail "$1: '$2' not found"; fi
}

# --- Mock command line -------------------------------------------------------------------------------
# Each mock is driven by files in ${MOCK_STATE}, which every case rewrites before running the script.
MOCK_BIN="${TEST_ROOT}/bin"
mkdir -p "${MOCK_BIN}"

cat > "${MOCK_BIN}/oc" <<'EOF'
#!/bin/bash
set -o nounset
args="$*"
if [[ "${args}" == *"config current-context"* ]]; then
    if [[ -f "${MOCK_STATE}/context" ]]; then cat "${MOCK_STATE}/context"; exit 0; fi
    echo "error: current-context is not set" >&2
    exit 1
fi
# The controller looks itself up with -o json; the worker probes never ask for json.
if [[ "${args}" == *"-o json"* ]]; then
    if [[ -f "${MOCK_STATE}/lookup_stderr" ]]; then cat "${MOCK_STATE}/lookup_stderr" >&2; fi
    if [[ -f "${MOCK_STATE}/lookup_rc" ]]; then exit "$(cat "${MOCK_STATE}/lookup_rc")"; fi
    cat "${MOCK_STATE}/controller-prowjob.json"
    exit 0
fi
if [[ "${args}" == *"create -f -"* ]]; then
    cat > "${MOCK_STATE}/created-prowjob.json"
    echo "prowjob.prow.k8s.io/mock-worker created"
    exit 0
fi
if [[ "${args}" == *"get prowjob"* ]]; then
    # No worker job exists in any of these scenarios.
    echo 'Error from server (NotFound): prowjobs.prow.k8s.io "mock-worker" not found' >&2
    exit 1
fi
echo "unexpected oc invocation: ${args}" >&2
exit 64
EOF

cat > "${MOCK_BIN}/rosa" <<'EOF'
#!/bin/bash
set -o nounset
case "${1:-}" in
    login) exit 0 ;;
    list) cat "${MOCK_STATE}/versions.json"; exit 0 ;;
esac
echo "unexpected rosa invocation: $*" >&2
exit 64
EOF

cat > "${MOCK_BIN}/curl" <<'EOF'
#!/bin/bash
set -o nounset
url="${*: -1}"
case "${url}" in
    *"/latest?"*) cat "${MOCK_STATE}/latest.json"; exit 0 ;;
    *"/release/"*) cat "${MOCK_STATE}/release-detail.json"; exit 0 ;;
esac
echo "unexpected curl invocation: $*" >&2
exit 22
EOF

# A pass-through that records every temporary path the step asks for, so the tests can assert where the
# captured server message lands and that it is cleaned up.
cat > "${MOCK_BIN}/mktemp" <<EOF
#!/bin/bash
set -o nounset
path="\$("${REAL_MKTEMP}" "\$@")"
printf '%s\n' "\${path}" >> "\${MOCK_STATE}/mktemp-paths"
printf '%s\n' "\${path}"
EOF

# A pass-through that can be told to fail, so the startup record can be made unbuildable.
cat > "${MOCK_BIN}/jq" <<EOF
#!/bin/bash
set -o nounset
if [[ -f "\${MOCK_STATE}/jq_fail" ]]; then
    echo "jq: error: synthetic failure" >&2
    exit 5
fi
exec "${REAL_JQ}" "\$@"
EOF

chmod 0755 "${MOCK_BIN}/oc" "${MOCK_BIN}/rosa" "${MOCK_BIN}/curl" "${MOCK_BIN}/mktemp" "${MOCK_BIN}/jq"

# --- Fixtures ----------------------------------------------------------------------------------------
FIXTURES="${TEST_ROOT}/fixtures"
mkdir -p "${FIXTURES}"

# A ProwJob template shaped like the generated controller job: exactly one ci-operator --target argument.
cat > "${FIXTURES}/controller-prowjob.json" <<EOF
{
  "apiVersion": "prow.k8s.io/v1",
  "kind": "ProwJob",
  "metadata": {
    "name": "11111111-2222-3333-4444-555555555555",
    "namespace": "ci",
    "creationTimestamp": "2026-12-17T00:00:00Z",
    "generation": 1,
    "resourceVersion": "12345",
    "uid": "11111111-2222-3333-4444-555555555555",
    "labels": {"prow.k8s.io/job": "periodic-ci-rosa-hcp-z-stream-upgrade-controller"}
  },
  "spec": {
    "job": "periodic-ci-rosa-hcp-z-stream-upgrade-controller",
    "type": "periodic",
    "decoration_config": {"timeout": "4h0m0s"},
    "pod_spec": {
      "containers": [
        {
          "name": "test",
          "args": [
            "--target=rosa-hcp-z-stream-upgrade-controller",
            "--multi-stage-param=OPENSHIFT_VERSION=4.20",
            "--gcs-upload-secret=/secrets/gcs/service-account.json"
          ]
        }
      ]
    }
  },
  "status": {"state": "pending", "startTime": "2026-12-17T00:00:00Z"}
}
EOF

# 4.20.4 -> 4.20.5 is the only advertised upgrade; 4.20.5 is the newest patch in the catalog.
cat > "${FIXTURES}/versions.json" <<'EOF'
[
  {"raw_id": "4.20.3", "enabled": true, "available_upgrades": ["4.20.4"]},
  {"raw_id": "4.20.4", "enabled": true, "available_upgrades": ["4.20.5"]},
  {"raw_id": "4.20.5", "enabled": true, "available_upgrades": []}
]
EOF

cat > "${FIXTURES}/latest.json" <<'EOF'
{"name": "4.20.5", "phase": "Accepted"}
EOF

# The release has to be inside the 24h window, so its creation time is relative to the test clock.
jq -n --arg created "$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)" \
    '{changeLogJson: {to: {created: $created}}}' > "${FIXTURES}/release-detail.json"

# Server messages the mocked lookup can fail with. They deliberately embed the identity and address detail a
# real message carries, plus a marker standing for the rest of the raw text; none of it may be published.
cat > "${FIXTURES}/stderr-unauthorized" <<EOF
error: You must be logged in to the server (Unauthorized)
${RAW_SERVER_MARKER}: token ${FAKE_SA_TOKEN} rejected by ${FAKE_API_SERVER}
EOF
cat > "${FIXTURES}/stderr-forbidden" <<EOF
Error from server (Forbidden): prowjobs.prow.k8s.io "11111111-2222-3333-4444-555555555555" is forbidden: User "system:serviceaccount:ci:rosa-z-stream-upgrade-controller" cannot get resource "prowjobs" in API group "prow.k8s.io" in the namespace "ci"
${RAW_SERVER_MARKER}: token ${FAKE_SA_TOKEN} presented to ${FAKE_API_SERVER}
EOF
# An absent or expired token is rejected as a Forbidden for system:anonymous: a credential problem, not RBAC.
cat > "${FIXTURES}/stderr-anonymous" <<EOF
Error from server (Forbidden): prowjobs.prow.k8s.io "11111111-2222-3333-4444-555555555555" is forbidden: User "system:anonymous" cannot get resource "prowjobs" in API group "prow.k8s.io" in the namespace "ci"
${RAW_SERVER_MARKER}: no credentials presented to ${FAKE_API_SERVER}
EOF
cat > "${FIXTURES}/stderr-notfound" <<EOF
Error from server (NotFound): prowjobs.prow.k8s.io "11111111-2222-3333-4444-555555555555" not found
${RAW_SERVER_MARKER}: queried ${FAKE_API_SERVER}
EOF
cat > "${FIXTURES}/stderr-other" <<EOF
Unable to connect to the server: dial tcp: lookup api.fake-test-cluster.example.com: no such host
${RAW_SERVER_MARKER}: while using ${FAKE_API_SERVER}
EOF
# A NotFound for something other than a ProwJob says nothing about the controller job.
cat > "${FIXTURES}/stderr-other-notfound" <<EOF
Error from server (NotFound): namespaces "ci" not found
${RAW_SERVER_MARKER}: queried ${FAKE_API_SERVER}
EOF
# A broken step image makes the shell, not the apiserver, write "not found".
cat > "${FIXTURES}/stderr-exec-failure" <<'EOF'
rosa-cluster-upgrade-z-stream-controller-commands.sh: oc: command not found
EOF
: > "${FIXTURES}/stderr-empty"

# --- Harness -----------------------------------------------------------------------------------------
ARTIFACT_DIR=""
CASE_DIR=""
MOCK_STATE=""
RUN_RC=0
RUN_LOG=""
CASE_NAMESPACE="ci"
CASE_TMPDIR=""

setup_case() {
    # setup_case <case name> [<context>]
    local name="$1" context="${2:-core-ci}"
    local case_dir="${TEST_ROOT}/cases/${name}"
    rm -rf "${case_dir}"
    mkdir -p "${case_dir}/artifacts" "${case_dir}/state" "${case_dir}/profile" "${case_dir}/tmp"
    ARTIFACT_DIR="${case_dir}/artifacts"
    MOCK_STATE="${case_dir}/state"
    RUN_LOG="${case_dir}/run.log"
    CASE_DIR="${case_dir}"
    CASE_NAMESPACE="ci"
    CASE_TMPDIR="${case_dir}/tmp"
    cp "${FIXTURES}/controller-prowjob.json" "${FIXTURES}/versions.json" \
        "${FIXTURES}/latest.json" "${FIXTURES}/release-detail.json" "${MOCK_STATE}/"
    printf '%s\n' "${context}" > "${MOCK_STATE}/context"
    printf '%s\n' "${FAKE_OCM_TOKEN}" > "${case_dir}/profile/ocm-token"
    # A kubeconfig the script only has to find on disk; its token must never be echoed either.
    cat > "${case_dir}/kubeconfig" <<EOF
apiVersion: v1
kind: Config
current-context: ${context}
clusters:
- name: ${context}
  cluster: {server: ${FAKE_API_SERVER}}
users:
- name: rosa-z-stream-upgrade-controller
  user: {token: ${FAKE_SA_TOKEN}}
contexts:
- name: ${context}
  context: {cluster: ${context}, user: rosa-z-stream-upgrade-controller, namespace: ci}
EOF
}

run_controller() {
    set +e
    env -i \
        PATH="${MOCK_BIN}:${PATH}" \
        HOME="${CASE_DIR}" \
        TMPDIR="${CASE_TMPDIR}" \
        MOCK_STATE="${MOCK_STATE}" \
        ARTIFACT_DIR="${ARTIFACT_DIR}" \
        CLUSTER_PROFILE_DIR="${CASE_DIR}/profile" \
        PROW_KUBECONFIG="${CASE_DIR}/kubeconfig" \
        PROW_JOB_ID="11111111-2222-3333-4444-555555555555" \
        PROW_NAMESPACE="${CASE_NAMESPACE}" \
        SUPPORTED_STREAMS="4.20" \
        OCM_LOGIN_ENV="staging" \
        CHANNEL_GROUP="stable" \
        Z_STREAM_RELEASE_MAX_AGE_SECONDS="86400" \
        RELEASE_CONTROLLER_BASE_URL="https://releases.invalid" \
        WORKER_TARGET="rosa-hcp-z-stream-upgrade-worker" \
        MAX_TRIGGERS_PER_RUN="5" \
        bash "${COMMANDS}" > "${RUN_LOG}" 2>&1
    RUN_RC=$?
    set -e
}

sensitive_scan() {
    # Prow publishes both, so both are scanned: the credentials the step handles, the API server address, and
    # the marker standing for the rest of the raw server message.
    grep -rlF -e "${FAKE_SA_TOKEN}" -e "${FAKE_OCM_TOKEN}" -e "${FAKE_API_SERVER}" -e "${RAW_SERVER_MARKER}" \
        "${ARTIFACT_DIR}" "${RUN_LOG}" 2>/dev/null || true
}

artifact_names() {
    find "${ARTIFACT_DIR}" -mindepth 1 -printf '%P\n' | sort | tr '\n' ' ' | sed 's/ $//'
}

startup_field() {
    jq -r "$1" "${ARTIFACT_DIR}/z-stream-upgrade-controller-startup-failure.json"
}

expect_capture_is_safe() {
    # The captured server message must never be created inside ARTIFACT_DIR, and must not survive the run.
    local name="$1" paths leaked=() surviving=() path
    mapfile -t paths < <(cat "${MOCK_STATE}/mktemp-paths" 2>/dev/null || true)
    expect_eq "${name}: exactly one captured message file" "1" "${#paths[@]}"
    for path in "${paths[@]}"; do
        [[ "${path}" == "${ARTIFACT_DIR}/"* ]] && leaked+=("${path}")
        [[ -e "${path}" ]] && surviving+=("${path}")
    done
    expect_eq "${name}: captured message created outside the artifact directory" "" "${leaked[*]:-}"
    expect_eq "${name}: captured message removed on exit" "" "${surviving[*]:-}"
}

# --- Failed lookups ----------------------------------------------------------------------------------
check_failed_lookup() {
    # check_failed_lookup <name> <stderr fixture> <expected outcome> <context> <expected context label>
    #                     [<oc exit code>] [<namespace>] [<expected namespace label>]
    local name="$1" stderr_fixture="$2" expected_outcome="$3" context="$4" expected_label="$5"
    local oc_rc="${6:-1}" namespace="${7:-ci}" expected_namespace="${8:-ci}"
    setup_case "${name}" "${context}"
    CASE_NAMESPACE="${namespace}"
    cp "${FIXTURES}/${stderr_fixture}" "${MOCK_STATE}/lookup_stderr"
    printf '%s\n' "${oc_rc}" > "${MOCK_STATE}/lookup_rc"
    run_controller

    # The lookup stays fatal and keeps oc's own exit status.
    expect_eq "${name}: step exits with oc's status" "${oc_rc}" "${RUN_RC}"
    # Nothing from the server message, the kubeconfig or the profile reaches the log or the artifacts.
    expect_eq "${name}: nothing sensitive in the build log or artifacts" "" "$(sensitive_scan)"
    # The log is a published surface too, so it carries the same reduced names as the artifact.
    expect_contains "${name}: log reports only the reduced context and namespace" \
        "in namespace ${expected_namespace} using Prow context ${expected_label}" "$(cat "${RUN_LOG}")"
    if [[ ! -f "${ARTIFACT_DIR}/z-stream-upgrade-controller-startup-failure.json" ]]; then
        fail "${name}: no startup-failure artifact was written"
        return
    fi
    expect_eq "${name}: outcome" "${expected_outcome}" "$(startup_field '.outcome')"
    expect_eq "${name}: stage" "controller-prowjob-lookup" "$(startup_field '.stage')"
    expect_eq "${name}: context label" "${expected_label}" "$(startup_field '.prow_context')"
    expect_eq "${name}: namespace label" "${expected_namespace}" "$(startup_field '.prow_namespace')"
    expect_eq "${name}: oc exit code" "${oc_rc}" "$(startup_field '.oc_exit_code')"
    # Bounded record: a fixed set of keys, nothing copied in from the server.
    expect_eq "${name}: record keys" \
        "oc_exit_code outcome prow_context prow_namespace recorded stage" \
        "$(jq -r 'keys_unsorted | sort | join(" ")' "${ARTIFACT_DIR}/z-stream-upgrade-controller-startup-failure.json")"
    # Only the two expected artifacts: the aggregated results array is still not written on this path.
    expect_eq "${name}: artifact directory contents" \
        "z-stream-upgrade-controller-results.jsonl z-stream-upgrade-controller-startup-failure.json" \
        "$(artifact_names)"
    # The per-stream results file keeps its own schema: a startup failure adds no row to it.
    expect_eq "${name}: per-stream results stay empty" "0" \
        "$(wc -l < "${ARTIFACT_DIR}/z-stream-upgrade-controller-results.jsonl" | tr -d ' ')"
    expect_capture_is_safe "${name}"
}

check_failed_lookup unauthorized stderr-unauthorized authentication-failed core-ci core-ci
check_failed_lookup forbidden stderr-forbidden authorization-denied app.ci app.ci
check_failed_lookup notfound stderr-notfound prowjob-not-found core-ci core-ci
check_failed_lookup unreachable stderr-other other core-ci core-ci
# An absent or expired token reads as a Forbidden for system:anonymous: a credential problem, not an RBAC one.
check_failed_lookup anonymous stderr-anonymous authentication-failed core-ci core-ci
# Only a ProwJob NotFound is a missing ProwJob; another resource, a broken step image exiting 127, or silence
# are all left as "other".
check_failed_lookup other-resource-notfound stderr-other-notfound other core-ci core-ci
check_failed_lookup exec-failure stderr-exec-failure other core-ci core-ci 127
check_failed_lookup silent-failure stderr-empty other core-ci core-ci
# Only the contexts and namespace this step is configured with are published; a build farm cluster name, or a
# kubeconfig context carrying something secret-looking, is reported as "unknown".
check_failed_lookup other-cluster-context stderr-notfound prowjob-not-found build01 unknown
check_failed_lookup unexpected-context stderr-forbidden authorization-denied \
    "ctx-${FAKE_SA_TOKEN}" unknown
check_failed_lookup unexpected-namespace stderr-notfound prowjob-not-found core-ci core-ci \
    1 "not-the-ci-namespace" unknown

# The build log names the static outcome and never the server's own words.
setup_case build-log-is-sanitized core-ci
cp "${FIXTURES}/stderr-forbidden" "${MOCK_STATE}/lookup_stderr"
printf '1\n' > "${MOCK_STATE}/lookup_rc"
run_controller
expect_contains "build log names the classified outcome" \
    "outcome authorization-denied" "$(cat "${RUN_LOG}")"
expect_eq "build log does not replay the server message" "0" \
    "$(grep -cF 'cannot get resource' "${RUN_LOG}")"

# TMPDIR must not be able to steer the captured server message into the published artifacts.
setup_case tmpdir-cannot-reach-artifacts core-ci
CASE_TMPDIR="${ARTIFACT_DIR}"
cp "${FIXTURES}/stderr-forbidden" "${MOCK_STATE}/lookup_stderr"
printf '1\n' > "${MOCK_STATE}/lookup_rc"
run_controller
expect_eq "hostile TMPDIR: step exits with oc's status" 1 "${RUN_RC}"
expect_eq "hostile TMPDIR: artifact directory contents" \
    "z-stream-upgrade-controller-results.jsonl z-stream-upgrade-controller-startup-failure.json" \
    "$(artifact_names)"
expect_eq "hostile TMPDIR: nothing sensitive in the build log or artifacts" "" "$(sensitive_scan)"
expect_capture_is_safe "hostile TMPDIR"

# A diagnostic that cannot be written must not change the step's exit status. Both halves are covered: the
# artifact file being unwritable, and the record itself failing to build.
setup_case unwritable-artifact core-ci
mkdir -p "${ARTIFACT_DIR}/z-stream-upgrade-controller-startup-failure.json"
cp "${FIXTURES}/stderr-notfound" "${MOCK_STATE}/lookup_stderr"
printf '127\n' > "${MOCK_STATE}/lookup_rc"
run_controller
expect_eq "unwritable artifact: step still exits with oc's status" 127 "${RUN_RC}"
expect_contains "unwritable artifact: the write failure is reported" \
    "failed to write the startup-failure artifact" "$(cat "${RUN_LOG}")"
expect_eq "unwritable artifact: nothing sensitive in the build log or artifacts" "" "$(sensitive_scan)"

setup_case unbuildable-record core-ci
touch "${MOCK_STATE}/jq_fail"
cp "${FIXTURES}/stderr-notfound" "${MOCK_STATE}/lookup_stderr"
printf '3\n' > "${MOCK_STATE}/lookup_rc"
run_controller
expect_eq "unbuildable record: step still exits with oc's status" 3 "${RUN_RC}"
expect_contains "unbuildable record: the write failure is reported" \
    "failed to write the startup-failure artifact" "$(cat "${RUN_LOG}")"
expect_eq "unbuildable record: no half-written artifact is left behind" \
    "z-stream-upgrade-controller-results.jsonl" "$(artifact_names)"
expect_eq "unbuildable record: nothing sensitive in the build log or artifacts" "" "$(sensitive_scan)"

# An unreadable current-context leaves the label at "unknown" without breaking the record.
setup_case missing-context core-ci
rm -f "${MOCK_STATE}/context"
cp "${FIXTURES}/stderr-notfound" "${MOCK_STATE}/lookup_stderr"
printf '1\n' > "${MOCK_STATE}/lookup_rc"
run_controller
expect_eq "missing context: step exits with oc's status" 1 "${RUN_RC}"
expect_eq "missing context: context label" "unknown" "$(startup_field '.prow_context')"
expect_eq "missing context: outcome" "prowjob-not-found" "$(startup_field '.outcome')"

# --- Unchanged success flow --------------------------------------------------------------------------
setup_case success core-ci
run_controller
expect_eq "success: the step passes" 0 "${RUN_RC}"
expect_eq "success: artifact directory contents" \
    "z-stream-upgrade-controller-results.json z-stream-upgrade-controller-results.jsonl" \
    "$(artifact_names)"
expect_eq "success: one per-stream result" "1" \
    "$(wc -l < "${ARTIFACT_DIR}/z-stream-upgrade-controller-results.jsonl" | tr -d ' ')"
expect_eq "success: per-stream result schema" \
    "age_seconds created decision prowjob reason source stream target" \
    "$(jq -r 'keys_unsorted | sort | join(" ")' "${ARTIFACT_DIR}/z-stream-upgrade-controller-results.jsonl")"
expect_eq "success: decision" "triggered" \
    "$(jq -r '.decision' "${ARTIFACT_DIR}/z-stream-upgrade-controller-results.jsonl")"
expect_eq "success: upgrade edge" "4.20.4 -> 4.20.5" \
    "$(jq -r '"\(.source) -> \(.target)"' "${ARTIFACT_DIR}/z-stream-upgrade-controller-results.jsonl")"
expect_eq "success: aggregated results array" "1" \
    "$(jq -r 'length' "${ARTIFACT_DIR}/z-stream-upgrade-controller-results.json")"
expect_eq "success: worker ProwJob name" "rosa-hcp-z-stream-upgrade-4-20-5" \
    "$(jq -r '.metadata.name' "${MOCK_STATE}/created-prowjob.json")"
expect_eq "success: worker target" "rosa-hcp-z-stream-upgrade-worker" \
    "$(jq -r '[.spec.pod_spec.containers[0].args[] | select(startswith("--target="))] | .[0] | ltrimstr("--target=")' \
        "${MOCK_STATE}/created-prowjob.json")"
expect_eq "success: nothing sensitive in the build log or artifacts" "" "$(sensitive_scan)"
expect_capture_is_safe "success"

# --- Summary -----------------------------------------------------------------------------------------
echo
echo "${PASSES} passed, ${FAILURES} failed"
if (( FAILURES > 0 )); then
    exit 1
fi
