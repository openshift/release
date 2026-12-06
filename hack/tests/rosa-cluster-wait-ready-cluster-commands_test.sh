#!/bin/bash

# Offline regression tests for the Classic bootstrap EC2 evidence recorded by
# ci-operator/step-registry/rosa/cluster/wait-ready/cluster/rosa-cluster-wait-ready-cluster-commands.sh.
#
# The real command script is executed, with rosa, ocm, timeout and sleep replaced by
# local mocks, so the assertions cover the path the step actually takes. Nothing here
# contacts AWS, OCM, a management cluster or a guest cluster, and every install log used
# is synthetic.
#
# Run: hack/tests/rosa-cluster-wait-ready-cluster-commands_test.sh
#
# Requires bash, jq, shellcheck-clean coreutils and nothing else; it takes about ten
# seconds. It is not invoked by hack/validate-registry-commands.sh, because the image
# behind the ci/prow/step-registry-shellcheck job has no jq, and the step under test
# needs a real one. Run it by hand when changing the step.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/cluster/wait-ready/cluster/rosa-cluster-wait-ready-cluster-commands.sh"
EVIDENCE_FILE="classic-bootstrap-ec2-evidence.json"
TEST_ROOT=$(mktemp -d)

cleanup() {
  chmod -R u+w "${TEST_ROOT}" 2>/dev/null || true
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_status() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected status ${expected}, got ${actual}"
}

assert_contains() {
  local file="$1" expected="$2"
  [[ -f "${file}" ]] || fail "expected file ${file} to exist"
  if ! grep -Fq -- "${expected}" "${file}"; then
    sed -n '1,120p' "${file}" >&2
    fail "expected '${expected}' in ${file}"
  fi
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  [[ -f "${file}" ]] || return 0
  if grep -Fq -- "${unexpected}" "${file}"; then
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_file_exists() {
  local file="$1" description="$2"
  [[ -f "${file}" ]] || fail "${description}: expected ${file} to exist"
}

assert_json_equals() {
  local file="$1" filter="$2" expected="$3"
  local actual
  actual=$(jq -r "${filter}" "${file}") || fail "could not evaluate ${filter} on ${file}"
  [[ "${actual}" == "${expected}" ]] || fail "${filter}: expected '${expected}', got '${actual}'"
}

assert_no_evidence() {
  local artifact_dir="$1" description="$2"
  [[ ! -e "${artifact_dir}/${EVIDENCE_FILE}" ]] \
    || fail "${description}: did not expect ${EVIDENCE_FILE}"
}

assert_no_leftovers() {
  local artifact_dir="$1"
  local leftovers
  leftovers=$(find "${artifact_dir}" -name "${EVIDENCE_FILE}.*" 2>/dev/null || true)
  [[ -z "${leftovers}" ]] || fail "temporary evidence files were left behind: ${leftovers}"
}

# The failure handling the evidence must not disturb: the step reports the fatal error it
# already detected, keeps its own diagnostics and exits non-zero.
assert_unchanged_failure() {
  local case_dir="$1" status="$2" description="$3"
  assert_status "${status}" 1 "${description}"
  assert_contains "${case_dir}/output.log" "ERROR: Fatal error detected in install logs:"
  assert_contains "${case_dir}/output.log" "Failing early due to unrecoverable error."
  [[ -f "${case_dir}/artifacts/cluster-description.json" ]] \
    || fail "${description}: the existing cluster description artifact is missing"
}

make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  cat > "${mock_dir}/rosa" <<'EOF'
#!/bin/bash
case "${1:-}" in
  login)
    exit 0
    ;;
  whoami)
    printf '%s\n' '{"AWS Account ID":"123456789012"}'
    exit 0
    ;;
  describe)
    if [[ "${2:-}" == "cluster" ]]; then
      count=0
      [[ ! -f "${MOCK_STATE_DIR}/describe-count" ]] || count=$(cat "${MOCK_STATE_DIR}/describe-count")
      count=$(( count + 1 ))
      printf '%s' "${count}" > "${MOCK_STATE_DIR}/describe-count"
      if [[ -f "${MOCK_STATE_DIR}/switch-after" ]] \
        && (( count >= $(cat "${MOCK_STATE_DIR}/switch-after") )); then
        sed "s/\"state\": \"installing\"/\"state\": \"$(cat "${MOCK_STATE_DIR}/switch-state")\"/" \
          "${MOCK_STATE_DIR}/cluster.json"
      else
        cat "${MOCK_STATE_DIR}/cluster.json"
      fi
    else
      printf '%s\n' '{}'
    fi
    exit 0
    ;;
  list)
    printf '%s\n' '[]'
    exit 0
    ;;
  logs)
    count=0
    [[ ! -f "${MOCK_STATE_DIR}/logs-count" ]] || count=$(cat "${MOCK_STATE_DIR}/logs-count")
    count=$(( count + 1 ))
    printf '%s' "${count}" > "${MOCK_STATE_DIR}/logs-count"
    log_file="${MOCK_STATE_DIR}/install-log-${count}"
    if [[ ! -f "${log_file}" ]]; then
      log_file="${MOCK_STATE_DIR}/install-log-last"
    fi
    [[ ! -f "${log_file}" ]] || cat "${log_file}"
    exit 0
    ;;
esac
exit 0
EOF

  # The live-resource API is not reachable offline; the step already handles that.
  cat > "${mock_dir}/ocm" <<'EOF'
#!/bin/bash
exit 1
EOF

  cat > "${mock_dir}/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF

  cat > "${mock_dir}/timeout" <<'EOF'
#!/bin/bash
while [[ "${1:-}" == -* || "${1:-}" =~ ^[0-9]+([.][0-9]+)?[smhd]?$ ]]; do
  shift
done
exec "$@"
EOF

  chmod +x "${mock_dir}"/*
}

# Build a case directory and seed the inputs the step reads. Install log fixtures are
# passed as file paths and are served to successive "rosa logs install" calls in order;
# the last one is reused afterwards.
prepare_case() {
  local case_dir="$1"
  shift
  local mock_dir="${case_dir}/bin"
  local index=0 fixture

  mkdir -p "${case_dir}/state" "${case_dir}/tmp" "${case_dir}/shared" \
    "${case_dir}/artifacts" "${case_dir}/profile"
  make_mocks "${mock_dir}"

  printf '%s\n' 'test-cluster-id' > "${case_dir}/shared/cluster-id"
  printf '%s\n' '{}' > "${case_dir}/shared/cluster-config"
  printf '%s\n' '[default]' > "${case_dir}/profile/.awscred"
  # Placeholder value for the mocked rosa login; not a credential.
  printf '%s\n' 'placeholder-not-a-token' > "${case_dir}/profile/ocm-token"
  cat > "${case_dir}/state/cluster.json" <<'EOF'
{
  "state": "installing",
  "infra_id": "mycluster-h7x2k",
  "name": "mycluster",
  "dns": {"base_domain": "example.openshiftapps.com"},
  "api": {"url": "https://api.mycluster.example.openshiftapps.com:6443"},
  "console": {"url": "https://console.example.openshiftapps.com"},
  "product": {"id": "rosa"},
  "status": {"description": "installing"}
}
EOF

  for fixture in "$@"; do
    index=$(( index + 1 ))
    cp "${fixture}" "${case_dir}/state/install-log-${index}"
    cp "${fixture}" "${case_dir}/state/install-log-last"
  done
  rm -f "${case_dir}/state/logs-count" "${case_dir}/state/describe-count" \
    "${case_dir}/state/switch-after" "${case_dir}/state/switch-state"
}

# Run the real command script against a prepared case directory.
invoke_script() {
  local case_dir="$1" hosted_cp="$2" status=0

  env \
    PATH="${case_dir}/bin:${PATH}" \
    TMPDIR="${case_dir}/tmp" \
    MOCK_STATE_DIR="${case_dir}/state" \
    SHARED_DIR="${case_dir}/shared" \
    ARTIFACT_DIR="${CASE_ARTIFACT_DIR:-${case_dir}/artifacts}" \
    CLUSTER_PROFILE_DIR="${case_dir}/profile" \
    LEASED_RESOURCE="us-east-1" \
    REGION="us-east-1" \
    OCM_LOGIN_ENV="staging" \
    HOSTED_CP="${hosted_cp}" \
    CLUSTER_TIMEOUT=9000 \
    STALL_TIMEOUT=3600 \
    PROVISIONER_LAUNCH_TIMEOUT=900 \
    OCM_RECONCILIATION_TIMEOUT=600 \
    bash "${COMMAND_SCRIPT}" < /dev/null > "${case_dir}/output.log" 2>&1 || status=$?
  printf '%s' "${status}" > "${case_dir}/status"
}

# Prepare a case and run it in one step, the common path for these tests.
run_script() {
  local case_dir="$1" hosted_cp="$2"
  shift 2
  prepare_case "${case_dir}" "$@"
  invoke_script "${case_dir}" "${hosted_cp}"
}

# Make the mocked "rosa describe cluster" report ${3} from its ${2}-th call onward.
switch_state_after() {
  local case_dir="$1" after="$2" state="$3"
  printf '%s' "${after}" > "${case_dir}/state/switch-after"
  printf '%s' "${state}" > "${case_dir}/state/switch-state"
}

# Replace the state the mocked cluster reports from the first call onward.
set_cluster_state() {
  local case_dir="$1" state="$2" tmp
  tmp=$(mktemp)
  jq --arg s "${state}" '.state = $s' "${case_dir}/state/cluster.json" > "${tmp}"
  mv "${tmp}" "${case_dir}/state/cluster.json"
}

status_of() {
  cat "${1}/status"
}

# --- Install log fixtures ------------------------------------------------------------
# Synthetic text only. The identifiers below are invented for these tests and exist so
# the redaction assertions have something to look for.

fixture_dir="${TEST_ROOT}/fixtures"
mkdir -p "${fixture_dir}"

cat > "${fixture_dir}/bootstrap-tagging" <<'EOF'
time="2026-01-01T00:00:00Z" level=info msg="Creating infrastructure resources..."
time="2026-01-01T00:01:00Z" level=error msg="Error: error adding tags after creating EC2 Instance: InvalidInstanceID.NotFound: The instance ID 'i-0abcdef1234567890' does not exist"
time="2026-01-01T00:01:00Z" level=error msg="  with module.bootstrap.aws_instance.bootstrap,"
time="2026-01-01T00:01:00Z" level=error msg="  on main.tf line 1, in resource \"aws_instance\" \"bootstrap\":"
time="2026-01-01T00:01:05Z" level=info msg="instance mycluster-h7x2k-bootstrap in arn:aws:iam::123456789012:role/ManagedOpenShift-Installer-Role"
time="2026-01-01T00:01:06Z" level=info msg="api.mycluster.example.openshiftapps.com SECRET_TOKEN_SENTINEL"
EOF

cat > "${fixture_dir}/bootstrap-tagging-fatal" <<'EOF'
time="2026-01-01T00:00:00Z" level=info msg="Creating infrastructure resources..."
time="2026-01-01T00:01:00Z" level=error msg="Error: error adding tags after creating EC2 Instance: InvalidInstanceID.NotFound: The instance ID 'i-0abcdef1234567890' does not exist"
time="2026-01-01T00:01:00Z" level=error msg="  with module.bootstrap.aws_instance.bootstrap,"
time="2026-01-01T00:01:00Z" level=error msg="  on main.tf line 1, in resource \"aws_instance\" \"bootstrap\":"
time="2026-01-01T00:01:05Z" level=info msg="instance mycluster-h7x2k-bootstrap in arn:aws:iam::123456789012:role/ManagedOpenShift-Installer-Role"
time="2026-01-01T00:01:06Z" level=info msg="api.mycluster.example.openshiftapps.com SECRET_TOKEN_SENTINEL"
time="2026-01-01T00:02:00Z" level=error msg="CreateTags failed for module.bootstrap.aws_instance.bootstrap: InvalidInstanceID.NotFound"
time="2026-01-01T00:02:30Z" level=fatal msg="failed to create cluster: error applying Terraform"
EOF

# The copy the failure path fetches afterwards no longer shows the bootstrap errors. This
# is the loss the in-loop record exists to prevent.
cat > "${fixture_dir}/fatal-only" <<'EOF'
time="2026-01-01T00:02:30Z" level=fatal msg="failed to create cluster: error applying Terraform"
EOF

# A fatal install failure with no EC2 tagging signature at all.
cat > "${fixture_dir}/fatal-unrelated" <<'EOF'
time="2026-01-01T00:00:00Z" level=info msg="Creating infrastructure resources..."
time="2026-01-01T00:02:30Z" level=fatal msg="failed to create cluster: QuotaExceeded for resource type"
EOF

# An EC2 tagging signature with no bootstrap context: must not be claimed as a bootstrap
# observation.
cat > "${fixture_dir}/tagging-no-bootstrap" <<'EOF'
time="2026-01-01T00:01:00Z" level=error msg="Error: error adding tags after creating EC2 Instance: InvalidInstanceID.NotFound: The instance ID 'i-0abcdef1234567890' does not exist"
time="2026-01-01T00:01:00Z" level=error msg="  with module.masters.aws_instance.master[0],"
time="2026-01-01T00:02:30Z" level=fatal msg="failed to create cluster: error applying Terraform"
EOF

# Emit ${1} uninteresting install-log lines, enough of them to push earlier content out
# of the scanned tail.
filler_lines() {
  awk -v count="${1}" 'BEGIN {
    for (i = 0; i < count; i++) {
      print "time=\"2026-01-01T00:03:00Z\" level=info msg=\"waiting for the cluster to initialize\""
    }
  }'
}

# Large input whose only bootstrap signature is at the very beginning, beyond the scanned
# tail.
{
  cat "${fixture_dir}/bootstrap-tagging"
  filler_lines 60000
  cat "${fixture_dir}/fatal-only"
} > "${fixture_dir}/large-head-signature"

# Large input whose bootstrap signature is inside the scanned tail.
{
  filler_lines 60000
  cat "${fixture_dir}/bootstrap-tagging-fatal"
} > "${fixture_dir}/large-tail-signature"

# Malformed input: NUL bytes, control characters and one very long line.
{
  printf 'time="2026-01-01T00:00:00Z" level=info msg="start"\n'
  printf 'binary\000\001\002 noise CreateTags module.bootstrap.aws_instance.bootstrap InvalidInstanceID.NotFound\n'
  head -c 200000 /dev/zero | tr '\0' 'x'
  printf '\n'
  cat "${fixture_dir}/bootstrap-tagging-fatal"
} > "${fixture_dir}/malformed"

# An EC2 tagging signature whose own lines never name the bootstrap resource, while the
# surrounding output does: the weaker "log-context" match.
cat > "${fixture_dir}/bootstrap-log-context" <<'EOF'
time="2026-01-01T00:00:30Z" level=info msg="module.bootstrap.aws_instance.bootstrap: Creating..."
time="2026-01-01T00:01:00Z" level=error msg="Error: error adding tags after creating EC2 Instance: InvalidInstanceID.NotFound"
time="2026-01-01T00:02:30Z" level=fatal msg="failed to create cluster: error applying Terraform"
EOF

# The same matching line twice, verbatim, so the repeat is visible in the text.
cat > "${fixture_dir}/bootstrap-duplicate-line" <<'EOF'
time="2026-01-01T00:01:00Z" level=error msg="CreateTags failed for module.bootstrap.aws_instance.bootstrap: InvalidInstanceID.NotFound"
time="2026-01-01T00:01:00Z" level=error msg="CreateTags failed for module.bootstrap.aws_instance.bootstrap: InvalidInstanceID.NotFound"
time="2026-01-01T00:02:30Z" level=fatal msg="failed to create cluster: error applying Terraform"
EOF

# More matching lines than the cap allows, all inside the scanned tail.
{
  awk 'BEGIN {
    for (i = 0; i < 10050; i++) {
      printf "time=\"2026-01-01T00:01:00Z\" level=error msg=\"CreateTags attempt %d failed for module.bootstrap.aws_instance.bootstrap: InvalidInstanceID.NotFound\"\n", i
    }
  }'
  cat "${fixture_dir}/fatal-only"
} > "${fixture_dir}/many-matching-lines"

# --- Tests ---------------------------------------------------------------------------

test_records_matching_bootstrap_failure() {
  local case_dir="${TEST_ROOT}/match"
  run_script "${case_dir}" false \
    "${fixture_dir}/bootstrap-tagging-fatal" "${fixture_dir}/fatal-only"
  local evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"

  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "matching bootstrap failure"
  [[ -f "${evidence}" ]] || fail "expected ${EVIDENCE_FILE} to be written"
  jq -e . "${evidence}" > /dev/null || fail "${EVIDENCE_FILE} is not valid JSON"
  assert_no_leftovers "${case_dir}/artifacts"

  assert_json_equals "${evidence}" '.schema' 'rosa-classic-bootstrap-ec2-evidence/v1'
  assert_json_equals "${evidence}" '.cluster_topology' 'classic'
  assert_json_equals "${evidence}" '.cluster_state' 'installing'
  assert_json_equals "${evidence}" '.record_reason' 'install-log-health-check-fatal'
  assert_json_equals "${evidence}" '.match.scope' 'signature-line'
  assert_json_equals "${evidence}" '.match.poll' '5'
  assert_json_equals "${evidence}" '.match.first_seen_poll' '5'
  assert_json_equals "${evidence}" '.match.polls_with_matches' '1'
  assert_json_equals "${evidence}" '.signatures.ec2_create_tags.lines' '2'
  assert_json_equals "${evidence}" '.signatures.ec2_instance_id_not_found.lines' '2'
  assert_json_equals "${evidence}" '.signatures.both_on_one_line.lines' '2'
  assert_json_equals "${evidence}" '.repetition.identical_matching_lines' '0'
  assert_json_equals "${evidence}" '.scan.truncated_to_tail' 'false'
  assert_json_equals "${evidence}" '.scan.matching_lines_capped' 'false'
  assert_json_equals "${evidence}" '.timing.seconds_since_step_start | type' 'number'
  assert_json_equals "${evidence}" '.timing.seconds_in_current_cluster_state | type' 'number'
  assert_json_equals "${evidence}" '.observed_at | test("^[0-9]{4}-")' 'true'

  # The record survives the loss of the error from the install log published afterwards.
  assert_file_exists "${case_dir}/artifacts/.install.log" "the published install log"
  assert_not_contains "${case_dir}/artifacts/.install.log" 'InvalidInstanceID.NotFound'

  echo "ok: matching bootstrap failure is recorded"
}

test_evidence_omits_identifiers_and_log_text() {
  local case_dir="${TEST_ROOT}/redaction"
  run_script "${case_dir}" false \
    "${fixture_dir}/bootstrap-tagging-fatal" "${fixture_dir}/fatal-only"
  local evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"
  [[ -f "${evidence}" ]] || fail "expected ${EVIDENCE_FILE} to be written"

  local forbidden
  for forbidden in \
    'i-0abcdef1234567890' \
    'mycluster' \
    'h7x2k' \
    '123456789012' \
    'arn:aws' \
    'example.openshiftapps.com' \
    'SECRET_TOKEN_SENTINEL' \
    'test-cluster-id' \
    'level=error' \
    'msg=' \
    'main.tf'; do
    assert_not_contains "${evidence}" "${forbidden}"
  done

  # Only the allowlisted top-level keys are published.
  local keys
  keys=$(jq -r 'keys_unsorted | join(",")' "${evidence}")
  [[ "${keys}" == "schema,cluster_topology,observed_at,observed_by,record_reason,record_reason_meaning,cluster_state,match,signatures,repetition,timing,scan,instance_lifecycle,redaction,unchanged_behaviour" ]] \
    || fail "unexpected evidence keys: ${keys}"

  # Every leaf is a number, a boolean, null, or text this script controls.
  local leaked
  leaked=$(jq -r '[paths(scalars) as $p | {p: ($p | join(".")), v: getpath($p)}
                   | select(.v | type == "string")
                   | select(.v | test("i-0|arn:|openshiftapps|[0-9]{12}"))
                   | .p] | join(",")' "${evidence}")
  [[ -z "${leaked}" ]] || fail "identifier-shaped text reached the evidence at: ${leaked}"

  echo "ok: evidence omits identifiers, raw messages and secrets"
}

test_lifecycle_data_reported_as_unavailable() {
  local case_dir="${TEST_ROOT}/lifecycle"
  run_script "${case_dir}" false \
    "${fixture_dir}/bootstrap-tagging-fatal" "${fixture_dir}/fatal-only"
  local evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"
  [[ -f "${evidence}" ]] || fail "expected ${EVIDENCE_FILE} to be written"

  assert_json_equals "${evidence}" '.instance_lifecycle.availability' 'not-collected'
  assert_contains "${evidence}" 'not evidence that the bootstrap instance was terminated'
  assert_contains "${evidence}" 'not evidence that zero lifecycle events occurred'
  # Nothing may claim a terminated instance or an event count. $p below is a jq variable.
  # shellcheck disable=SC2016
  assert_json_equals "${evidence}" \
    '[paths(scalars) as $p | ($p | join("."))] | map(select(test("terminat|event_count|events$"))) | length' '0'

  echo "ok: unavailable lifecycle data is distinguished from termination and zero events"
}

test_repeated_reads_are_distinguished_from_new_errors() {
  local case_dir="${TEST_ROOT}/repeated"
  # Poll 5 reads the tagging error on its own; poll 10 reads it again together with a new
  # one and the fatal line that ends the wait.
  run_script "${case_dir}" false \
    "${fixture_dir}/bootstrap-tagging" \
    "${fixture_dir}/bootstrap-tagging-fatal" \
    "${fixture_dir}/fatal-only"
  local evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"

  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "repeated reads"
  [[ -f "${evidence}" ]] || fail "expected ${EVIDENCE_FILE} to be written"

  assert_json_equals "${evidence}" '.match.first_seen_poll' '5'
  assert_json_equals "${evidence}" '.match.last_seen_poll' '10'
  assert_json_equals "${evidence}" '.match.poll' '10'
  assert_json_equals "${evidence}" '.match.polls_with_matches' '2'
  assert_json_equals "${evidence}" '.signatures.ec2_create_tags.lines_when_first_seen' '1'
  assert_json_equals "${evidence}" '.signatures.ec2_create_tags.lines' '2'
  assert_json_equals "${evidence}" '.timing.seconds_since_step_start_when_first_seen | type' 'number'

  echo "ok: repeated reads are distinguished from newly seen errors"
}

test_non_matching_failures_record_nothing() {
  local case_dir

  case_dir="${TEST_ROOT}/unrelated"
  run_script "${case_dir}" false "${fixture_dir}/fatal-unrelated"
  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "unrelated fatal error"
  assert_no_evidence "${case_dir}/artifacts" "unrelated fatal error"
  assert_no_leftovers "${case_dir}/artifacts"

  case_dir="${TEST_ROOT}/no-bootstrap"
  run_script "${case_dir}" false "${fixture_dir}/tagging-no-bootstrap"
  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "tagging without bootstrap context"
  assert_no_evidence "${case_dir}/artifacts" "tagging without bootstrap context"

  echo "ok: non-matching failures record no bootstrap evidence"
}

test_hcp_records_nothing() {
  local case_dir="${TEST_ROOT}/hcp"
  run_script "${case_dir}" true \
    "${fixture_dir}/bootstrap-tagging-fatal" "${fixture_dir}/fatal-only"

  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "hosted control plane"
  assert_no_evidence "${case_dir}/artifacts" "hosted control plane"
  assert_no_leftovers "${case_dir}/artifacts"
  # The existing HCP diagnostics still run.
  [[ -f "${case_dir}/artifacts/machinepools.json" ]] \
    || fail "the existing HCP machinepool artifact is missing"

  echo "ok: hosted control plane clusters record no Classic bootstrap evidence"
}

test_large_and_malformed_inputs() {
  local case_dir evidence

  case_dir="${TEST_ROOT}/large-head"
  run_script "${case_dir}" false "${fixture_dir}/large-head-signature"
  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "large log, signature before the tail"
  assert_no_evidence "${case_dir}/artifacts" "large log, signature before the tail"

  case_dir="${TEST_ROOT}/large-tail"
  run_script "${case_dir}" false "${fixture_dir}/large-tail-signature"
  evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "large log, signature in the tail"
  [[ -f "${evidence}" ]] || fail "expected ${EVIDENCE_FILE} for the large tail case"
  jq -e . "${evidence}" > /dev/null || fail "${EVIDENCE_FILE} is not valid JSON for the large tail case"
  assert_json_equals "${evidence}" '.scan.truncated_to_tail' 'true'
  assert_json_equals "${evidence}" '.signatures.ec2_create_tags.lines' '2'

  case_dir="${TEST_ROOT}/malformed"
  run_script "${case_dir}" false "${fixture_dir}/malformed"
  evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"
  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "malformed log"
  assert_no_leftovers "${case_dir}/artifacts"
  if [[ -f "${evidence}" ]]; then
    jq -e . "${evidence}" > /dev/null || fail "${EVIDENCE_FILE} is not valid JSON for the malformed case"
    assert_not_contains "${evidence}" 'SECRET_TOKEN_SENTINEL'
    assert_not_contains "${evidence}" 'i-0abcdef1234567890'
  fi

  echo "ok: large and malformed install logs are bounded and never break the step"
}

test_successful_wait_is_unaffected() {
  local case_dir="${TEST_ROOT}/ready"
  # A tagging error is read by the health check, but no fatal pattern ever matches, so
  # the step must keep waiting, reach the ready state, record nothing and succeed.
  prepare_case "${case_dir}" "${fixture_dir}/bootstrap-tagging"
  switch_state_after "${case_dir}" 7 ready
  invoke_script "${case_dir}" false

  assert_status "$(status_of "${case_dir}")" 0 "successful wait"
  assert_no_evidence "${case_dir}/artifacts" "successful wait"
  assert_no_leftovers "${case_dir}/artifacts"
  [[ -f "${case_dir}/shared/api.url" ]] || fail "the step did not publish the API URL"
  [[ -f "${case_dir}/shared/infra_id" ]] || fail "the step did not publish the infra ID"

  echo "ok: a successful wait is unaffected and records nothing"
}

test_scope_reports_a_weaker_log_context_match() {
  local case_dir="${TEST_ROOT}/log-context"
  run_script "${case_dir}" false "${fixture_dir}/bootstrap-log-context"
  local evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"

  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "log-context match"
  assert_file_exists "${evidence}" "log-context match"
  assert_json_equals "${evidence}" '.match.scope' 'log-context'

  echo "ok: a weaker log-context match is reported as such"
}

test_identical_matching_lines_are_counted() {
  local case_dir="${TEST_ROOT}/duplicate-line"
  run_script "${case_dir}" false "${fixture_dir}/bootstrap-duplicate-line"
  local evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"

  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "duplicate matching line"
  assert_file_exists "${evidence}" "duplicate matching line"
  assert_json_equals "${evidence}" '.signatures.ec2_create_tags.lines' '2'
  assert_json_equals "${evidence}" '.repetition.identical_matching_lines' '1'

  echo "ok: identical matching lines are counted as repeats"
}

test_matching_lines_are_capped() {
  local case_dir="${TEST_ROOT}/capped"
  run_script "${case_dir}" false "${fixture_dir}/many-matching-lines"
  local evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"

  assert_unchanged_failure "${case_dir}" "$(status_of "${case_dir}")" "more matches than the cap"
  assert_file_exists "${evidence}" "more matches than the cap"
  assert_json_equals "${evidence}" '.scan.matching_lines_capped' 'true'
  assert_json_equals "${evidence}" '.signatures.ec2_create_tags.lines' '10000'
  assert_json_equals "${evidence}" '.scan.matching_line_cap' '10000'

  echo "ok: the number of matching lines examined is capped"
}

test_unknown_cluster_state_is_not_published() {
  local case_dir="${TEST_ROOT}/unknown-state"
  prepare_case "${case_dir}" "${fixture_dir}/bootstrap-tagging-fatal" "${fixture_dir}/fatal-only"
  set_cluster_state "${case_dir}" \
    'installing: waiting on api.mycluster.example.openshiftapps.com'
  invoke_script "${case_dir}" false
  local evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"

  assert_status "$(status_of "${case_dir}")" 1 "unknown cluster state"
  assert_file_exists "${evidence}" "unknown cluster state"
  assert_json_equals "${evidence}" '.cluster_state' 'other'
  assert_not_contains "${evidence}" 'example.openshiftapps.com'

  echo "ok: a cluster state outside the allowlist is reduced to a fixed label"
}

test_failure_by_another_path_still_records() {
  local case_dir="${TEST_ROOT}/error-state"
  # The tagging error is read by the health check at poll 5, then OCM reports the error
  # state before any fatal pattern appears in the log.
  prepare_case "${case_dir}" "${fixture_dir}/bootstrap-tagging"
  switch_state_after "${case_dir}" 7 error
  invoke_script "${case_dir}" false
  local evidence="${case_dir}/artifacts/${EVIDENCE_FILE}"

  assert_status "$(status_of "${case_dir}")" 1 "failure by another path"
  assert_not_contains "${case_dir}/output.log" "ERROR: Fatal error detected in install logs:"
  assert_file_exists "${evidence}" "failure by another path"
  assert_json_equals "${evidence}" '.record_reason' 'wait-ended-in-failure'
  assert_json_equals "${evidence}" '.cluster_state' 'error'
  assert_json_equals "${evidence}" '.match.first_seen_poll' '5'
  assert_json_equals "${evidence}" '.signatures.ec2_instance_id_not_found.lines' '1'

  echo "ok: observations survive a failure that bypasses the fatal branch"
}

# Load a single helper definition out of the command script and exercise it directly.
# Only the named function is evaluated, so the step's own preamble does not run.
with_helper() {
  local name="$1" snippet="$2"
  bash -c '
    set -o nounset
    definition=$(sed -n "/^$2() {/,/^}/p" "$1")
    [[ -n "${definition}" ]] || { echo "could not extract $2" >&2; exit 1; }
    eval "${definition}"
    eval "$3"
  ' _ "${COMMAND_SCRIPT}" "${name}" "${snippet}"
}

test_unavailable_values_are_reported_as_null() {
  local actual

  actual=$(with_helper bootstrap_ec2_number 'bootstrap_ec2_number ""')
  [[ "${actual}" == "null" ]] || fail "empty value: expected null, got '${actual}'"
  actual=$(with_helper bootstrap_ec2_number 'bootstrap_ec2_number "not a number"')
  [[ "${actual}" == "null" ]] || fail "non-numeric value: expected null, got '${actual}'"
  actual=$(with_helper bootstrap_ec2_number 'bootstrap_ec2_number "-1"')
  [[ "${actual}" == "null" ]] || fail "negative value: expected null, got '${actual}'"
  actual=$(with_helper bootstrap_ec2_number 'bootstrap_ec2_number "12"')
  [[ "${actual}" == "12" ]] || fail "numeric value: expected 12, got '${actual}'"

  actual=$(with_helper bootstrap_ec2_elapsed 'bootstrap_ec2_elapsed ""')
  [[ -z "${actual}" ]] || fail "unknown start: expected no elapsed value, got '${actual}'"
  actual=$(with_helper bootstrap_ec2_elapsed 'bootstrap_ec2_elapsed "$(( $(date +%s) + 600 ))"')
  [[ -z "${actual}" ]] || fail "start in the future: expected no elapsed value, got '${actual}'"
  actual=$(with_helper bootstrap_ec2_elapsed 'bootstrap_ec2_elapsed "$(( $(date +%s) - 7 ))"')
  [[ "${actual}" =~ ^[0-9]+$ ]] && (( actual >= 7 && actual < 60 )) \
    || fail "known start: expected about 7 seconds, got '${actual}'"

  echo "ok: values the step cannot establish are reported as null, not guessed"
}

test_missing_artifact_directory_keeps_the_same_result() {
  local case_dir="${TEST_ROOT}/missing-artifact-dir"
  local status

  # ARTIFACT_DIR names a directory that does not exist, so nothing can be collected.
  prepare_case "${case_dir}" \
    "${fixture_dir}/bootstrap-tagging-fatal" "${fixture_dir}/fatal-only"
  CASE_ARTIFACT_DIR="${case_dir}/artifacts/absent" invoke_script "${case_dir}" false
  status=$(status_of "${case_dir}")

  assert_status "${status}" 1 "missing artifact directory"
  assert_contains "${case_dir}/output.log" "ERROR: Fatal error detected in install logs:"
  assert_contains "${case_dir}/output.log" "Failing early due to unrecoverable error."
  assert_not_contains "${case_dir}/output.log" "summary saved to"
  [[ ! -e "${case_dir}/artifacts/absent" ]] \
    || fail "missing artifact directory: the step created the directory"
  assert_no_evidence "${case_dir}/artifacts" "missing artifact directory"
  assert_no_leftovers "${case_dir}/artifacts"
  assert_status "${status}" "$(status_of "${TEST_ROOT}/match")" \
    "the missing and writable runs must fail the same way"

  echo "ok: a missing artifact directory leaves the failure result unchanged"
}

test_write_failure_keeps_the_same_result() {
  local reference_dir="${TEST_ROOT}/match"
  local case_dir="${TEST_ROOT}/write-failure"
  local status

  # Identical inputs to the matching case, but the collection cannot store anything.
  prepare_case "${case_dir}" \
    "${fixture_dir}/bootstrap-tagging-fatal" "${fixture_dir}/fatal-only"
  chmod a-w "${case_dir}/artifacts"
  invoke_script "${case_dir}" false
  status=$(status_of "${case_dir}")
  chmod u+w "${case_dir}/artifacts"

  assert_status "${status}" 1 "unwritable artifact directory"
  assert_contains "${case_dir}/output.log" "ERROR: Fatal error detected in install logs:"
  assert_contains "${case_dir}/output.log" "Failing early due to unrecoverable error."
  assert_not_contains "${case_dir}/output.log" "summary saved to"
  assert_no_evidence "${case_dir}/artifacts" "unwritable artifact directory"
  assert_no_leftovers "${case_dir}/artifacts"

  # The writable run reached the same classification and the same exit status.
  assert_contains "${reference_dir}/output.log" "ERROR: Fatal error detected in install logs:"
  assert_status "$(status_of "${reference_dir}")" "${status}" \
    "the writable and unwritable runs must fail the same way"

  echo "ok: a failed collection leaves the failure result unchanged"
}

bash -n "${COMMAND_SCRIPT}" || fail "the command script does not parse"

test_records_matching_bootstrap_failure
test_evidence_omits_identifiers_and_log_text
test_lifecycle_data_reported_as_unavailable
test_repeated_reads_are_distinguished_from_new_errors
test_non_matching_failures_record_nothing
test_hcp_records_nothing
test_scope_reports_a_weaker_log_context_match
test_identical_matching_lines_are_counted
test_matching_lines_are_capped
test_unknown_cluster_state_is_not_published
test_failure_by_another_path_still_records
test_unavailable_values_are_reported_as_null
test_large_and_malformed_inputs
test_successful_wait_is_unaffected
test_missing_artifact_directory_keeps_the_same_result
test_write_failure_keeps_the_same_result

echo "PASS: rosa cluster wait-ready Classic bootstrap EC2 evidence tests"
