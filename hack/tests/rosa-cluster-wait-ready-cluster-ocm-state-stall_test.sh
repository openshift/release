#!/bin/bash

# Tests for the OCM state reconciliation stall evidence written by
# ci-operator/step-registry/rosa/cluster/wait-ready/cluster/rosa-cluster-wait-ready-cluster-commands.sh
#
# Every case below executes the real step script against mock `rosa`, `ocm` and `sleep`
# binaries on PATH and synthetic JSON fixtures. Nothing here contacts OCM, AWS, Hive or
# any cluster, and no fixture is taken from a real run: the identifiers, host names,
# reasons and messages in them are invented sentinels, which also lets the redaction
# cases assert that none of them reaches the artifact.
#
# Run: hack/tests/rosa-cluster-wait-ready-cluster-ocm-state-stall_test.sh
#
# This harness is not run by hack/validate-registry-commands.sh. That script's presubmit
# runs in the step-registry shellcheck image, which carries only ShellCheck, make, git
# and findutils, while these cases run the step script itself and therefore need jq and
# GNU date. Wiring it in would make the presubmit fail for a missing interpreter rather
# than for a defect, so it is run locally instead; see the completion report for the
# change that first added it.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/cluster/wait-ready/cluster/rosa-cluster-wait-ready-cluster-commands.sh"
TEST_ROOT=$(mktemp -d)
EVIDENCE_FILE="ocm-state-stall-evidence.txt"
# A single evidence artifact must stay small: it is a fixed header plus at most one
# block per allowlisted condition type.
EVIDENCE_MAX_BYTES=16384
FAILURES=0
CASES=0
CURRENT_CASE="startup"
DUMPED_CASE=""

cleanup() {
  chmod -R u+w "${TEST_ROOT}" 2>/dev/null || true
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

# Print the artifact under test the first time a case fails, because TEST_ROOT is
# removed on exit and the assertion message alone is not diagnosable afterwards.
dump_evidence_once() {
  local file="${EVIDENCE:-}"
  [[ "${DUMPED_CASE}" != "${CURRENT_CASE}" ]] || return 0
  DUMPED_CASE="${CURRENT_CASE}"
  [[ -n "${file}" && -f "${file}" ]] || return 0
  echo "----- ${file} -----" >&2
  sed -n '1,120p' "${file}" >&2
  echo "----- end -----" >&2
}

fail() {
  echo "FAIL: ${CURRENT_CASE}: $*" >&2
  dump_evidence_once
  FAILURES=$(( FAILURES + 1 ))
}

start_case() {
  CURRENT_CASE="$1"
  CASES=$(( CASES + 1 ))
  echo "--- ${CURRENT_CASE}"
}

# Collapse runs of whitespace so assertions pin the field and its value, not the column
# padding the artifact happens to use.
normalized() {
  sed -E -e 's/[[:space:]]+/ /g' -e 's/^ //' -e 's/ $//' "$1"
}

assert_field() {
  local file="$1" key="$2" value="$3"
  if [[ ! -f "${file}" ]]; then
    fail "expected field '${key}: ${value}' in ${file}, but the file does not exist"
    return 0
  fi
  normalized "${file}" | grep -Fxq -- "${key}: ${value}" \
    || fail "expected field '${key}: ${value}' in ${file}"
}

assert_field_absent() {
  local file="$1" key="$2"
  [[ -f "${file}" ]] || return 0
  if normalized "${file}" | grep -q -- "^${key}: "; then
    fail "expected no '${key}' field in ${file}"
  fi
}

assert_field_count() {
  local file="$1" key="$2" expected="$3" actual
  if [[ ! -f "${file}" ]]; then
    fail "expected ${expected} '${key}' fields in ${file}, but the file does not exist"
    return 0
  fi
  actual=$(normalized "${file}" | grep -c -- "^${key}: " || true)
  [[ "${actual}" == "${expected}" ]] \
    || fail "expected ${expected} '${key}' fields in ${file}, got ${actual}"
}

assert_contains() {
  local file="$1" expected="$2"
  if [[ ! -f "${file}" ]]; then
    fail "expected '${expected}' in ${file}, but the file does not exist"
    return 0
  fi
  grep -Fq -- "${expected}" "${file}" || fail "expected '${expected}' in ${file}"
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  if [[ ! -f "${file}" ]]; then
    fail "cannot check for '${unexpected}': ${file} does not exist"
    return 0
  fi
  ! grep -Fq -- "${unexpected}" "${file}" || fail "did not expect '${unexpected}' in ${file}"
}

assert_file_exists() {
  [[ -f "$1" ]] || fail "expected file $1 to exist"
}

assert_file_absent() {
  [[ ! -e "$1" ]] || fail "expected no file at $1"
}

assert_equals() {
  local actual="$1" expected="$2" what="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${what}: expected '${expected}', got '${actual}'"
}

# Sentinels planted in the fixtures. They stand for the cluster identifiers, host names,
# controller reasons and controller messages the artifact must never repeat. None of
# them is a substring of any value the artifact is allowed to publish.
SENTINEL_CLUSTER_ID="synthetic-cluster-id-SENTINELCLUSTER"
SENTINEL_INFRA_ID="synthetic-infra-SENTINELINFRA"
SENTINEL_HOST="api.synthetic-cluster.example.invalid"
SENTINEL_REASON="SENTINELREASON"
SENTINEL_MESSAGE="SENTINELMESSAGE"
SENTINEL_CONDITION="SyntheticUnlistedConditionSENTINELTYPE"
SENTINEL_NAME="synthetic-cluster-name-SENTINELNAME"

# The artifact must carry no sentinel, no fixture host name, no control character and no
# unbounded value. Called from every case that produces an artifact.
assert_no_sentinels() {
  local file="$1" size
  if [[ ! -f "${file}" ]]; then
    fail "cannot check redaction: ${file} does not exist"
    return 0
  fi
  if grep -qi -- "sentinel" "${file}"; then
    fail "a fixture sentinel reached ${file}"
  fi
  assert_not_contains "${file}" "example.invalid"
  assert_not_contains "${file}" "synthetic"
  if LC_ALL=C grep -q '[^[:print:][:space:]]' "${file}"; then
    fail "${file} contains a non-printable character"
  fi
  size=$(wc -c < "${file}")
  if (( size > EVIDENCE_MAX_BYTES )); then
    fail "${file} grew to ${size} bytes; the published values must stay bounded"
  fi
}

make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  # `rosa describe cluster` counts its calls so a case can make the readiness snapshot
  # taken after the wait loop differ from what the loop itself saw, or fail outright.
  cat > "${mock_dir}/rosa" <<'EOF'
#!/bin/bash
printf 'rosa %s\n' "${1:-}${2:+ $2}" >> "${MOCK_STATE_DIR}/calls"
case "${1:-}" in
  login)
    exit 0
    ;;
  whoami)
    printf '{"AWS Account ID":"000000000000"}\n'
    ;;
  describe)
    if [[ "${2:-}" != "cluster" ]]; then
      printf '{}\n'
      exit 0
    fi
    count=0
    [[ ! -f "${MOCK_STATE_DIR}/describe-count" ]] || count=$(cat "${MOCK_STATE_DIR}/describe-count")
    count=$(( count + 1 ))
    printf '%s' "${count}" > "${MOCK_STATE_DIR}/describe-count"
    if [[ -n "${MOCK_DESCRIBE_FAIL_AFTER:-}" ]] && (( count > MOCK_DESCRIBE_FAIL_AFTER )); then
      echo "mock rosa describe failure" >&2
      exit 1
    fi
    if [[ -n "${MOCK_DESCRIBE_FINAL_FILE:-}" ]] \
      && [[ -n "${MOCK_DESCRIBE_SWITCH_AFTER:-}" ]] \
      && (( count > MOCK_DESCRIBE_SWITCH_AFTER )); then
      cat "${MOCK_DESCRIBE_FINAL_FILE}"
    else
      cat "${MOCK_DESCRIBE_FILE}"
    fi
    ;;
  logs)
    cat "${MOCK_INSTALL_LOG_FILE}"
    ;;
  list)
    printf '[]\n'
    ;;
  *)
    exit 0
    ;;
esac
exit 0
EOF

  cat > "${mock_dir}/ocm" <<'EOF'
#!/bin/bash
printf 'ocm %s\n' "${1:-}" >> "${MOCK_STATE_DIR}/calls"
if [[ "${MOCK_OCM_FAIL:-0}" == "1" ]]; then
  echo "mock ocm failure" >&2
  exit 1
fi
cat "${MOCK_LIVE_RESOURCES_FILE}"
exit 0
EOF

  # The wait loop sleeps 60s between polls; the tests do not.
  cat > "${mock_dir}/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF

  chmod +x "${mock_dir}/rosa" "${mock_dir}/ocm" "${mock_dir}/sleep"
}

# describe_fixture <state> <infra_id json literal> [dns_ready json] [oidc_ready json]
describe_fixture() {
  local state="$1" infra_id="$2" dns_ready="${3:-true}" oidc_ready="${4:-false}"
  cat <<EOF
{
  "id": "${SENTINEL_CLUSTER_ID}",
  "name": "${SENTINEL_NAME}",
  "state": "${state}",
  "infra_id": ${infra_id},
  "product": {"id": "rosa"},
  "api": {"url": "https://${SENTINEL_HOST}:6443"},
  "console": {"url": "https://console.${SENTINEL_HOST}"},
  "dns": {"base_domain": "synthetic.example.invalid"},
  "status": {
    "state": "${state}",
    "description": "${SENTINEL_MESSAGE} synthetic status description",
    "dns_ready": ${dns_ready},
    "oidc_ready": ${oidc_ready}
  }
}
EOF
}

# cluster_deployment_fixture <lastTransitionTime for the dated conditions>
#
# Covers, in one fixture: allowlisted types with well-formed fields, a condition with no
# reason and no transition time, a condition whose fields have the wrong JSON type, a
# type outside the allowlist, and an array entry that is not an object.
cluster_deployment_fixture() {
  local stamp="$1"
  cat <<EOF
{
  "apiVersion": "hive.openshift.io/v1",
  "kind": "ClusterDeployment",
  "metadata": {"name": "${SENTINEL_NAME}", "namespace": "${SENTINEL_CLUSTER_ID}"},
  "spec": {"installed": false, "clusterName": "${SENTINEL_NAME}"},
  "status": {
    "conditions": [
      {
        "type": "Provisioned",
        "status": "False",
        "reason": "ProvisionFailed${SENTINEL_REASON}",
        "message": "${SENTINEL_MESSAGE} could not reach ${SENTINEL_HOST}",
        "lastTransitionTime": "${stamp}"
      },
      {
        "type": "DNSNotReady",
        "status": "True",
        "reason": "DNSNotReady${SENTINEL_REASON}",
        "message": "${SENTINEL_MESSAGE}",
        "lastTransitionTime": "${stamp}"
      },
      {
        "type": "RequirementsMet",
        "status": "True",
        "reason": "AllRequirementsMet${SENTINEL_REASON}",
        "lastTransitionTime": "${stamp}"
      },
      {
        "type": "ClusterInstallStopped",
        "status": "whatever-${SENTINEL_REASON}",
        "reason": "InstallPaused${SENTINEL_REASON}",
        "lastTransitionTime": "2026-01-02T03:04:05+01:00"
      },
      {
        "type": "InstallLaunchError",
        "status": "False",
        "reason": "LaunchTimedOut${SENTINEL_REASON}",
        "lastTransitionTime": "${stamp}"
      },
      {
        "type": "ClusterInstallRequirementsMet",
        "status": "True",
        "reason": "WaitingForProvisioner${SENTINEL_REASON}",
        "lastTransitionTime": "${stamp}"
      },
      {
        "type": "Unreachable",
        "status": "True",
        "reason": "Indeterminate${SENTINEL_REASON}",
        "lastTransitionTime": "${stamp}"
      },
      {
        "type": "Hibernating",
        "status": "Unknown"
      },
      {
        "type": "ProvisionStopped",
        "status": true,
        "reason": 1234,
        "lastTransitionTime": "not-a-timestamp"
      },
      {
        "type": "${SENTINEL_CONDITION}",
        "status": "True",
        "reason": "Whatever${SENTINEL_REASON}",
        "lastTransitionTime": "${stamp}"
      },
      "this entry is not an object"
    ]
  }
}
EOF
}

# live_resources <cluster_deployment json literal>
live_resources() {
  printf '{"resources": {"cluster_deployment": %s}}\n' "$1"
}

# Wrap a JSON document as the JSON-encoded string form the live-resource API also uses.
as_json_string() {
  jq -Rs '.' | jq -c 'fromjson | tojson'
}

# Prepare the per-case fixture files. $1 case name, $2 describe JSON, $3 install log
# text, $4 live-resources JSON.
prepare_fixtures() {
  local fixture_dir="${TEST_ROOT}/fixtures/$1"
  mkdir -p "${fixture_dir}"
  printf '%s\n' "$2" > "${fixture_dir}/describe.json"
  printf '%s\n' "$3" > "${fixture_dir}/install.log"
  printf '%s\n' "$4" > "${fixture_dir}/live-resources.json"
  FIXTURE_DESCRIBE="${fixture_dir}/describe.json"
  FIXTURE_LOG="${fixture_dir}/install.log"
  FIXTURE_LIVE="${fixture_dir}/live-resources.json"
  FIXTURE_DIR="${fixture_dir}"
}

# run_step_with <script> <obstruct-evidence: yes|no> <case-name> [env assignments...]
#
# Executes <script> with the mocks on PATH and a private TMPDIR. Sets RUN_STATUS,
# RUN_ARTIFACTS, RUN_SHARED, RUN_TMPDIR and RUN_LOG for the assertions. When
# <obstruct-evidence> is "yes" the evidence path is occupied by a directory, so writing
# the summary cannot succeed.
run_step_with() {
  local script="$1" obstruct="$2" case_name="$3"
  shift 3
  local case_dir="${TEST_ROOT}/${case_name}"
  rm -rf "${case_dir}"
  mkdir -p "${case_dir}/artifacts" "${case_dir}/shared" "${case_dir}/profile" \
    "${case_dir}/bin" "${case_dir}/tmp" "${case_dir}/state"
  make_mocks "${case_dir}/bin"
  [[ "${obstruct}" != "yes" ]] || mkdir -p "${case_dir}/artifacts/${EVIDENCE_FILE}"
  printf '%s' "${SENTINEL_CLUSTER_ID}" > "${case_dir}/shared/cluster-id"
  printf '{}' > "${case_dir}/shared/cluster-config"
  printf 'synthetic-credentials-not-real' > "${case_dir}/profile/.awscred"
  printf 'synthetic-offline-token-not-real' > "${case_dir}/profile/ocm-token"

  RUN_ARTIFACTS="${case_dir}/artifacts"
  RUN_SHARED="${case_dir}/shared"
  RUN_TMPDIR="${case_dir}/tmp"
  RUN_CALLS="${case_dir}/state/calls"
  RUN_LOG="${case_dir}/output.log"
  EVIDENCE="${case_dir}/artifacts/${EVIDENCE_FILE}"
  RUN_STATUS=0
  env -i \
    HOME="${case_dir}" \
    PATH="${case_dir}/bin:${PATH}" \
    TMPDIR="${case_dir}/tmp" \
    MOCK_STATE_DIR="${case_dir}/state" \
    SHARED_DIR="${case_dir}/shared" \
    ARTIFACT_DIR="${case_dir}/artifacts" \
    CLUSTER_PROFILE_DIR="${case_dir}/profile" \
    LEASED_RESOURCE="synthetic-region-1" \
    OCM_LOGIN_ENV="staging" \
    REGION="" \
    CLUSTER_TIMEOUT="100000" \
    STALL_TIMEOUT="100000" \
    PROVISIONER_LAUNCH_TIMEOUT="900" \
    OCM_RECONCILIATION_TIMEOUT="0" \
    "$@" \
    bash "${script}" > "${RUN_LOG}" 2>&1 || RUN_STATUS=$?
}

run_step() {
  run_step_with "${COMMAND_SCRIPT}" "no" "$@"
}

# The fixture env every stall case passes to run_step.
stall_env() {
  printf '%s\n' \
    "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
    "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
    "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
}

INSTALL_LOG_COMPLETE='time="2026-12-11T10:00:00Z" level=info msg="Install complete!"'
INSTALL_LOG_WAITING='time="2026-12-11T10:00:00Z" level=info msg="waiting for installation to begin"'
# The wait loop reads the cluster six times before the reconciliation stall breaks it:
# once on the state change into "installing" and once per poll up to the fifth, which is
# the poll that runs the install-log health check. The seventh read is the failure path's
# own readiness snapshot.
LOOP_DESCRIBE_CALLS=6

PAST_STAMP="2026-01-02T03:04:05Z"
FUTURE_STAMP=$(date -u -d '+2 hours' '+%Y-%m-%dT%H:%M:%SZ')

#######################################################################################
start_case "classic stall publishes allowlisted evidence from an object snapshot"
#######################################################################################
prepare_fixtures "object" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "$(cluster_deployment_fixture "${FUTURE_STAMP}")")"
run_step "object" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_equals "${RUN_STATUS}" "1" "step exit status"
assert_file_exists "${EVIDENCE}"
assert_contains "${RUN_LOG}" "FATAL: OCM state reconciliation failure detected."
# What the step observed while waiting.
assert_field "${EVIDENCE}" "reconciliation-timeout-seconds" "0"
assert_field "${EVIDENCE}" "reconciliation-elapsed-seconds" "0"
assert_field "${EVIDENCE}" "poll" "5"
assert_field "${EVIDENCE}" "ocm-state-at-detection" "installing"
if ! normalized "${EVIDENCE}" | grep -Eq \
  '^installer-completion-first-observed-at: [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z \(UTC, clock of this CI step pod\)$'; then
  fail "installer-completion-first-observed-at is not a UTC timestamp"
fi
# Final readiness snapshot, with the identifier reported only as present.
assert_field "${EVIDENCE}" "snapshot-form" "object"
assert_field "${EVIDENCE}" "ocm-state" "installing"
assert_field "${EVIDENCE}" "infra-id" "present (value not published here)"
assert_field "${EVIDENCE}" "status-dns-ready" "true"
assert_field "${EVIDENCE}" "status-oidc-ready" "false"
# Hive snapshot: typed installed status and allowlisted conditions only.
assert_field "${EVIDENCE}" "snapshot" "available"
assert_field "${EVIDENCE}" "spec-installed" "false"
assert_field "${EVIDENCE}" "conditions" "available"
assert_field "${EVIDENCE}" "conditions-in-snapshot" "11"
assert_field "${EVIDENCE}" "conditions-published" "9"
assert_field "${EVIDENCE}" "conditions-not-published" \
  "2 (entries of an unlisted type, entries that are not objects, and duplicates of a published type; none of their types is named)"
assert_field_count "${EVIDENCE}" "- type" "9"
for published_type in ClusterInstallRequirementsMet ClusterInstallStopped DNSNotReady \
  Hibernating InstallLaunchError ProvisionStopped Provisioned RequirementsMet Unreachable; do
  assert_field "${EVIDENCE}" "- type" "${published_type}"
done
assert_field "${EVIDENCE}" "last-transition" "${FUTURE_STAMP}"
assert_field "${EVIDENCE}" "latest-published-transition" "${FUTURE_STAMP}"
assert_field "${EVIDENCE}" "latest-transition-vs-observed-installer-completion" \
  "at-or-after-observed-installer-completion"
# Reasons become categories, never text; a wrongly typed or non-UTC field says so.
assert_field "${EVIDENCE}" "reason-category" "failure"
assert_field "${EVIDENCE}" "reason-category" "not-ready"
assert_field "${EVIDENCE}" "reason-category" "succeeded"
assert_field "${EVIDENCE}" "reason-category" "timeout"
assert_field "${EVIDENCE}" "reason-category" "halted"
assert_field "${EVIDENCE}" "reason-category" "in-progress"
assert_field "${EVIDENCE}" "reason-category" "other"
assert_field "${EVIDENCE}" "reason-category" "absent"
assert_field "${EVIDENCE}" "reason-category" "malformed"
assert_field "${EVIDENCE}" "status" "Unknown"
assert_field "${EVIDENCE}" "status" "malformed"
assert_field "${EVIDENCE}" "status" "other"
assert_field "${EVIDENCE}" "last-transition" "absent"
assert_field "${EVIDENCE}" "last-transition" "malformed"
# Scope limits are recorded and no root cause is stated.
assert_contains "${EVIDENCE}" "No controller events were collected."
assert_contains "${EVIDENCE}" "No root cause is stated or implied."
assert_contains "${EVIDENCE}" "It added no API call and no credential."
assert_no_sentinels "${EVIDENCE}"
# Keep the whole-run temp-file count for the parity comparison further down.
STALL_TMPFILES=$(find "${RUN_TMPDIR}" -mindepth 1 | wc -l)

#######################################################################################
start_case "classic stall reads the JSON-encoded form of the live resource"
#######################################################################################
ENCODED=$(cluster_deployment_fixture "${FUTURE_STAMP}" | as_json_string)
prepare_fixtures "encoded" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "${ENCODED}")"
run_step "encoded" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_equals "${RUN_STATUS}" "1" "step exit status"
assert_field "${EVIDENCE}" "snapshot-form" "json-encoded-string"
assert_field "${EVIDENCE}" "spec-installed" "false"
assert_field "${EVIDENCE}" "conditions-published" "9"
assert_no_sentinels "${EVIDENCE}"

#######################################################################################
start_case "stale and incomplete Hive snapshot is reported, not interpreted"
#######################################################################################
STALE_DEPLOYMENT=$(cat <<EOF
{
  "apiVersion": "hive.openshift.io/v1",
  "kind": "ClusterDeployment",
  "status": {
    "conditions": [
      {"type": "Provisioned", "status": "False", "reason": "ProvisionNotStarted${SENTINEL_REASON}",
       "lastTransitionTime": "${PAST_STAMP}"}
    ]
  }
}
EOF
)
prepare_fixtures "stale" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "${STALE_DEPLOYMENT}")"
run_step "stale" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_equals "${RUN_STATUS}" "1" "step exit status"
# spec is missing entirely: reported absent rather than defaulted to false.
assert_field "${EVIDENCE}" "spec-installed" "absent"
assert_field "${EVIDENCE}" "conditions-published" "1"
assert_field "${EVIDENCE}" "latest-published-transition" "${PAST_STAMP}"
assert_field "${EVIDENCE}" "latest-transition-vs-observed-installer-completion" \
  "older-than-observed-installer-completion"
assert_no_sentinels "${EVIDENCE}"

#######################################################################################
start_case "a duplicate condition entry cannot hide the one carrying the data"
#######################################################################################
DUPLICATE_DEPLOYMENT=$(cat <<EOF
{
  "kind": "ClusterDeployment",
  "spec": {"installed": "yes-but-not-a-boolean"},
  "status": {
    "conditions": [
      {"type": "Provisioned"},
      {"type": "Provisioned", "status": "False", "reason": "ProvisionFailed${SENTINEL_REASON}",
       "lastTransitionTime": "${PAST_STAMP}"}
    ]
  }
}
EOF
)
prepare_fixtures "duplicate" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "${DUPLICATE_DEPLOYMENT}")"
run_step "duplicate" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_field "${EVIDENCE}" "- type" "Provisioned"
assert_field "${EVIDENCE}" "status" "False"
assert_field "${EVIDENCE}" "reason-category" "failure"
assert_field "${EVIDENCE}" "last-transition" "${PAST_STAMP}"
assert_field "${EVIDENCE}" "conditions-in-snapshot" "2"
assert_field "${EVIDENCE}" "conditions-published" "1"
# Both entries are of a published type, so none is left unnamed.
assert_field "${EVIDENCE}" "conditions-not-published" \
  "0 (entries of an unlisted type, entries that are not objects, and duplicates of a published type; none of their types is named)"
# A field of the wrong JSON type is never coerced into a readiness answer.
assert_field "${EVIDENCE}" "spec-installed" "not-a-boolean"
assert_no_sentinels "${EVIDENCE}"

#######################################################################################
start_case "a pre-epoch transition time is still the latest one published"
#######################################################################################
EPOCH_DEPLOYMENT=$(cat <<EOF
{
  "kind": "ClusterDeployment",
  "spec": {"installed": false},
  "status": {
    "conditions": [
      {"type": "Provisioned", "status": "False", "reason": "NotStarted${SENTINEL_REASON}",
       "lastTransitionTime": "0001-01-01T00:00:00Z"}
    ]
  }
}
EOF
)
prepare_fixtures "pre-epoch" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "${EPOCH_DEPLOYMENT}")"
run_step "pre-epoch" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_field "${EVIDENCE}" "last-transition" "0001-01-01T00:00:00Z"
assert_field "${EVIDENCE}" "latest-published-transition" "0001-01-01T00:00:00Z"
assert_field "${EVIDENCE}" "latest-transition-vs-observed-installer-completion" \
  "older-than-observed-installer-completion"

#######################################################################################
start_case "a timestamp is published only in the bounded UTC form"
#######################################################################################
LONG_FRACTION=$(printf '9%.0s' $(seq 1 200))
TIMESTAMP_DEPLOYMENT=$(cat <<EOF
{
  "kind": "ClusterDeployment",
  "spec": {"installed": false},
  "status": {
    "conditions": [
      {"type": "Provisioned", "status": "True", "reason": "Provisioned${SENTINEL_REASON}",
       "lastTransitionTime": "${PAST_STAMP%Z}.123Z"},
      {"type": "DNSNotReady", "status": "False", "reason": "Resolved${SENTINEL_REASON}",
       "lastTransitionTime": "${PAST_STAMP%Z}.${LONG_FRACTION}Z"}
    ]
  }
}
EOF
)
prepare_fixtures "timestamps" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "${TIMESTAMP_DEPLOYMENT}")"
run_step "timestamps" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
# A bounded fractional part is published verbatim; an unbounded one is not published.
assert_field "${EVIDENCE}" "last-transition" "${PAST_STAMP%Z}.123Z"
assert_field "${EVIDENCE}" "last-transition" "malformed"
assert_not_contains "${EVIDENCE}" "${LONG_FRACTION}"
assert_no_sentinels "${EVIDENCE}"

#######################################################################################
start_case "Hive snapshot without conditions reports them absent"
#######################################################################################
prepare_fixtures "no-conditions" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources '{"kind": "ClusterDeployment", "spec": {"installed": true}, "status": {}}')"
run_step "no-conditions" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_field "${EVIDENCE}" "spec-installed" "true"
assert_field "${EVIDENCE}" "conditions" "absent"
assert_field_absent "${EVIDENCE}" "conditions-published"

#######################################################################################
start_case "live-resource call failure leaves the Hive snapshot unavailable"
#######################################################################################
prepare_fixtures "unavailable" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources 'null')"
run_step "unavailable" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}" \
  "MOCK_OCM_FAIL=1"
assert_equals "${RUN_STATUS}" "1" "step exit status"
assert_file_absent "${RUN_ARTIFACTS}/cluster-deployment.json"
assert_field "${EVIDENCE}" "snapshot" "unavailable"
assert_field "${EVIDENCE}" "snapshot-form" "n/a"
assert_field_absent "${EVIDENCE}" "spec-installed"
# The readiness snapshot is still read and reported.
assert_field "${EVIDENCE}" "ocm-state" "installing"

#######################################################################################
start_case "live-resource answer without the ClusterDeployment reports it absent"
#######################################################################################
prepare_fixtures "absent" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  '{"resources": {}}'
run_step "absent" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_field "${EVIDENCE}" "snapshot" "absent"
assert_field_absent "${EVIDENCE}" "spec-installed"

#######################################################################################
start_case "malformed Hive snapshots are reported as malformed"
#######################################################################################
for malformed_case in \
  'string:{"resources": {"cluster_deployment": "this is not JSON at all"}}' \
  'array:{"resources": {"cluster_deployment": [{"spec": {"installed": true}}]}}' \
  'number:{"resources": {"cluster_deployment": 42}}'; do
  malformed_name="${malformed_case%%:*}"
  prepare_fixtures "malformed-${malformed_name}" \
    "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
    "${INSTALL_LOG_COMPLETE}" \
    "${malformed_case#*:}"
  run_step "malformed-${malformed_name}" \
    "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
    "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
    "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
  assert_equals "${RUN_STATUS}" "1" "step exit status (${malformed_name})"
  assert_field "${EVIDENCE}" "snapshot" "malformed"
  assert_field_absent "${EVIDENCE}" "spec-installed"
done

#######################################################################################
start_case "an oversized snapshot is refused rather than parsed"
#######################################################################################
# The limit bounds the parsing and the temporary disk the summary can spend on a step
# that has already failed, so an answer past it is reported and not read.
prepare_fixtures "too-large" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources '{"kind": "ClusterDeployment"}')"
# Streamed into the fixture rather than built in a variable: a padding this size does
# not fit in an argument list.
{
  printf '{"resources": {"cluster_deployment": {"kind": "ClusterDeployment", "spec": {"installed": false, "padding": "'
  head -c 4500000 /dev/zero | tr '\0' 'x'
  printf '"}}}}\n'
} > "${FIXTURE_LIVE}"
run_step "too-large" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_equals "${RUN_STATUS}" "1" "step exit status"
assert_field "${EVIDENCE}" "snapshot" "too-large"
assert_field_absent "${EVIDENCE}" "spec-installed"
# The oversized snapshot is still published beside the summary, untouched.
assert_file_exists "${RUN_ARTIFACTS}/cluster-deployment.json"
assert_no_sentinels "${EVIDENCE}"

#######################################################################################
start_case "a readiness snapshot that could not be taken is reported unavailable"
#######################################################################################
prepare_fixtures "describe-failure" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "$(cluster_deployment_fixture "${FUTURE_STAMP}")")"
run_step "describe-failure" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}" \
  "MOCK_DESCRIBE_FAIL_AFTER=${LOOP_DESCRIBE_CALLS}"
assert_equals "${RUN_STATUS}" "1" "step exit status"
# The redirection created the file before the client failed, so it exists and is empty:
# reported as such, and not as a capture that never ran.
assert_field "${EVIDENCE}" "snapshot" "empty"
assert_field_absent "${EVIDENCE}" "ocm-state"
assert_field_absent "${EVIDENCE}" "infra-id"
assert_field_absent "${EVIDENCE}" "status-dns-ready"
# What the step observed while waiting is independent of that snapshot.
assert_field "${EVIDENCE}" "ocm-state-at-detection" "installing"
# The Hive snapshot is still summarised.
assert_field "${EVIDENCE}" "spec-installed" "false"

#######################################################################################
start_case "a readiness snapshot in an unexpected shape is reported malformed"
#######################################################################################
prepare_fixtures "describe-malformed" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "$(cluster_deployment_fixture "${FUTURE_STAMP}")")"
printf '"a JSON string, which the readiness snapshot never is"\n' > "${FIXTURE_DIR}/final.json"
run_step "describe-malformed" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}" \
  "MOCK_DESCRIBE_FINAL_FILE=${FIXTURE_DIR}/final.json" \
  "MOCK_DESCRIBE_SWITCH_AFTER=${LOOP_DESCRIBE_CALLS}"
assert_field "${EVIDENCE}" "snapshot" "malformed"
assert_field_absent "${EVIDENCE}" "ocm-state"

#######################################################################################
start_case "an unknown cluster state and a missing infra ID stay inside the allowlist"
#######################################################################################
prepare_fixtures "unknown-state" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "$(cluster_deployment_fixture "${FUTURE_STAMP}")")"
describe_fixture "frobnicating-${SENTINEL_REASON}" "null" '"yes"' 'null' \
  > "${FIXTURE_DIR}/final.json"
run_step "unknown-state" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}" \
  "MOCK_DESCRIBE_FINAL_FILE=${FIXTURE_DIR}/final.json" \
  "MOCK_DESCRIBE_SWITCH_AFTER=${LOOP_DESCRIBE_CALLS}"
assert_equals "${RUN_STATUS}" "1" "step exit status"
# The loop still saw "installing"; only the final snapshot changed.
assert_field "${EVIDENCE}" "ocm-state-at-detection" "installing"
assert_field "${EVIDENCE}" "ocm-state" "other"
assert_field "${EVIDENCE}" "infra-id" "absent (value not published here)"
assert_field "${EVIDENCE}" "status-dns-ready" "not-a-boolean"
assert_field "${EVIDENCE}" "status-oidc-ready" "absent"
assert_no_sentinels "${EVIDENCE}"

#######################################################################################
start_case "artifact write failure does not change the step outcome"
#######################################################################################
prepare_fixtures "write-failure" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "$(cluster_deployment_fixture "${FUTURE_STAMP}")")"
run_step_with "${COMMAND_SCRIPT}" "yes" "write-failure" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_equals "${RUN_STATUS}" "1" "step exit status with an unwritable evidence path"
assert_contains "${RUN_LOG}" "Unable to save the OCM state reconciliation stall evidence"
assert_not_contains "${RUN_LOG}" "UNEXPECTED EXIT"
# The failure path's own artifacts are unaffected.
assert_file_exists "${RUN_ARTIFACTS}/cluster-description.json"
assert_file_exists "${RUN_ARTIFACTS}/cluster-deployment.json"
assert_file_exists "${RUN_ARTIFACTS}/.install.log"

#######################################################################################
start_case "outcome parity: the stall path behaves as it did before the summary"
#######################################################################################
# Build a baseline copy of the step script with only the call to the summary removed,
# run it over the same fixtures, and require everything except the new artifact and its
# one log line to match.
BASELINE_SCRIPT="${TEST_ROOT}/baseline-commands.sh"
awk '
  /^[[:space:]]*if \[\[ "\$\{ocm_state_stall_seen\}" == "yes" \]\]; then$/ {
    stripping = 1; stripped = 1; next
  }
  stripping == 1 { if ($0 ~ /^[[:space:]]*fi$/) { stripping = 0 } ; next }
  { print }
  END { if (stripped != 1) { exit 3 } }
' "${COMMAND_SCRIPT}" > "${BASELINE_SCRIPT}" \
  || fail "could not strip the summary call out of the step script"
chmod +x "${BASELINE_SCRIPT}"
if grep -q "record_ocm_state_stall_evidence \\\\$" "${BASELINE_SCRIPT}"; then
  fail "the baseline script still calls the summary"
fi
bash -n "${BASELINE_SCRIPT}" || fail "the baseline script is not valid bash"

prepare_fixtures "parity" \
  "$(describe_fixture "installing" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "$(cluster_deployment_fixture "${FUTURE_STAMP}")")"
run_step_with "${BASELINE_SCRIPT}" "no" "parity-baseline" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
BASELINE_STATUS="${RUN_STATUS}"
BASELINE_ARTIFACTS="${RUN_ARTIFACTS}"
BASELINE_SHARED="${RUN_SHARED}"
BASELINE_LOG="${RUN_LOG}"
BASELINE_CALLS="${RUN_CALLS}"
assert_file_absent "${BASELINE_ARTIFACTS}/${EVIDENCE_FILE}"

run_step_with "${COMMAND_SCRIPT}" "no" "parity-current" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_equals "${RUN_STATUS}" "${BASELINE_STATUS}" "exit status against the baseline"
assert_file_exists "${EVIDENCE}"

# The same artifacts, with the same contents, apart from the new one.
baseline_listing=$(cd "${BASELINE_ARTIFACTS}" && find . -type f | sort)
current_listing=$(cd "${RUN_ARTIFACTS}" && find . -type f | grep -vF "${EVIDENCE_FILE}" | sort)
assert_equals "${current_listing}" "${baseline_listing}" "artifact file list"
while IFS= read -r artifact; do
  [[ -n "${artifact}" ]] || continue
  diff -q "${BASELINE_ARTIFACTS}/${artifact}" "${RUN_ARTIFACTS}/${artifact}" >/dev/null \
    || fail "artifact ${artifact} differs from the baseline"
done <<< "${baseline_listing}"

# The same shared-directory state, including the recorded timers.
baseline_shared=$(cd "${BASELINE_SHARED}" && find . -type f | sort)
current_shared=$(cd "${RUN_SHARED}" && find . -type f | sort)
assert_equals "${current_shared}" "${baseline_shared}" "shared-directory file list"
assert_equals "$(jq -S '.' "${RUN_SHARED}/cluster-config")" \
  "$(jq -S '.' "${BASELINE_SHARED}/cluster-config")" "recorded timers"
assert_equals "$(jq -r '.timers.status' "${RUN_SHARED}/cluster-config")" "ocm_state_stall" \
  "recorded timer status"

# Exactly the same calls to the ROSA and OCM clients, in the same order: the summary
# must add no API call and no credential use of its own.
assert_equals "$(cat "${RUN_CALLS}")" "$(cat "${BASELINE_CALLS}")" "rosa and ocm invocations"
assert_contains "${RUN_CALLS}" "ocm get"

# The same log, apart from the one line the summary adds. Step log lines are timestamped,
# so the timestamps are normalised away before comparing.
normalize_log() {
  sed -E 's/[0-9]{2}-[0-9]{2}-[0-9]{4}T[0-9]{2}:[0-9]{2}:[0-9]{2}/<time>/g' "$1"
}
strip_log() {
  normalize_log "$1" | grep -vF "OCM state reconciliation stall evidence"
}
assert_equals "$(strip_log "${RUN_LOG}")" "$(strip_log "${BASELINE_LOG}")" "step log"
# And the one line it does add is the only difference, so nothing else of the cluster's
# data can reach stdout or stderr through this change. diff exits non-zero whenever the
# logs differ, which they must, so its status is taken out of the pipeline here.
log_diff_status=0
log_diff=$(diff <(normalize_log "${BASELINE_LOG}") <(normalize_log "${RUN_LOG}")) || log_diff_status=$?
(( log_diff_status <= 1 )) || fail "diff could not compare the two step logs (status ${log_diff_status})"
assert_equals "$(grep -c '^> ' <<< "${log_diff}" || true)" "1" "log lines added by the summary"
assert_equals "$(grep -c '^< ' <<< "${log_diff}" || true)" "0" "log lines removed by the summary"
if ! grep -q '^> .*OCM state reconciliation stall evidence saved to .*/'"${EVIDENCE_FILE}" \
  <<< "${log_diff}"; then
  fail "the added log line is not the expected evidence-saved line"
fi

# And no additional temporary file is left behind by the summary.
PARITY_TMPFILES=$(find "${RUN_TMPDIR}" -mindepth 1 | wc -l)
BASELINE_TMPFILES=$(find "${TEST_ROOT}/parity-baseline/tmp" -mindepth 1 | wc -l)
assert_equals "${PARITY_TMPFILES}" "${BASELINE_TMPFILES}" "leftover temporary files"
assert_equals "${STALL_TMPFILES}" "${BASELINE_TMPFILES}" "leftover temporary files in the first case"

#######################################################################################
start_case "outcome parity: another Classic failure writes no evidence artifact"
#######################################################################################
prepare_fixtures "parity-provisioner" \
  "$(describe_fixture "installing" "null")" \
  "${INSTALL_LOG_WAITING}" \
  "$(live_resources "$(cluster_deployment_fixture "${FUTURE_STAMP}")")"
run_step "parity-provisioner" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}" \
  "PROVISIONER_LAUNCH_TIMEOUT=0"
assert_equals "${RUN_STATUS}" "1" "step exit status"
assert_contains "${RUN_LOG}" "FATAL: Hive provisioner never launched."
assert_file_exists "${RUN_ARTIFACTS}/cluster-deployment.json"
assert_file_absent "${EVIDENCE}"
assert_equals "$(jq -r '.timers.status' "${RUN_SHARED}/cluster-config")" "provisioner_stall" \
  "recorded timer status"

#######################################################################################
start_case "outcome parity: HCP clusters are untouched"
#######################################################################################
prepare_fixtures "parity-hcp" \
  "$(describe_fixture "error" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "$(cluster_deployment_fixture "${FUTURE_STAMP}")")"
run_step "parity-hcp" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}" \
  "HOSTED_CP=true" \
  "REGION=synthetic-region-1"
assert_equals "${RUN_STATUS}" "1" "step exit status"
assert_file_absent "${EVIDENCE}"
assert_file_absent "${RUN_ARTIFACTS}/cluster-deployment.json"
assert_file_exists "${RUN_ARTIFACTS}/machinepools.json"

#######################################################################################
start_case "outcome parity: a ready cluster still succeeds and writes no evidence"
#######################################################################################
prepare_fixtures "parity-ready" \
  "$(describe_fixture "ready" "\"${SENTINEL_INFRA_ID}\"")" \
  "${INSTALL_LOG_COMPLETE}" \
  "$(live_resources "$(cluster_deployment_fixture "${FUTURE_STAMP}")")"
run_step "parity-ready" \
  "MOCK_DESCRIBE_FILE=${FIXTURE_DESCRIBE}" \
  "MOCK_INSTALL_LOG_FILE=${FIXTURE_LOG}" \
  "MOCK_LIVE_RESOURCES_FILE=${FIXTURE_LIVE}"
assert_equals "${RUN_STATUS}" "0" "step exit status for a ready cluster"
assert_file_absent "${EVIDENCE}"
assert_file_exists "${RUN_SHARED}/api.url"
assert_file_exists "${RUN_SHARED}/console.url"

#######################################################################################
start_case "the published allowlists are pinned"
#######################################################################################
# Widening either allowlist widens what the artifact may contain, so both are asserted
# against the step script itself.
assert_contains "${COMMAND_SCRIPT}" \
  'OCM_STATE_ALLOWLIST="error hibernating installing pending powering_down ready resuming uninstalling unknown validating waiting"'
assert_contains "${COMMAND_SCRIPT}" \
  'HIVE_LIFECYCLE_CONDITIONS="ClusterInstallCompleted ClusterInstallFailed ClusterInstallRequirementsMet ClusterInstallStopped DNSNotReady Hibernating InstallImagesNotResolved InstallLaunchError ProvisionFailed ProvisionStopped Provisioned RequirementsMet Unreachable"'

#######################################################################################
start_case "both scripts pass shellcheck at the severity the registry presubmit uses"
#######################################################################################
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -S warning "${COMMAND_SCRIPT}" || fail "shellcheck reported findings in the step script"
  shellcheck -S warning "${BASH_SOURCE[0]}" || fail "shellcheck reported findings in this test"
else
  echo "    shellcheck is not installed; skipping"
fi

echo
if (( FAILURES > 0 )); then
  echo "${FAILURES} assertion(s) failed across ${CASES} cases" >&2
  exit 1
fi
echo "PASS: rosa-cluster-wait-ready-cluster OCM state stall evidence: all ${CASES} cases passed"
