#!/bin/bash

# Behavioural tests for the service-cluster (provision shard) lookup evidence
# emitted by rosa-cluster-provision-commands.sh.
#
# Everything here is synthetic and offline: the ocm, rosa, jq, dig, sleep and
# mktemp mocks never touch a network, an account, a cluster or a real OCM
# endpoint, and every fixture body is invented. The tests cover the five
# lookup outcomes the artifact has to tell apart, the maintenance fallback,
# the retry schedule, the incremental write, the artifact write failure paths,
# and the guarantee that nothing from a response reaches the artifact.
#
# The file is named for the behaviour it covers rather than for the command
# script, because the same command script has a second, independent evidence
# artifact under review with its own suite.
#
# They also assert parity with the behaviour the step had before the artifact
# existed: the number and order of `ocm get` calls, the retry sleeps, the
# selected provision shard and the exit status are all pinned.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/cluster/provision/rosa-cluster-provision-commands.sh"
EVIDENCE_NAME="rosa-shard-lookup-evidence.json"
TEST_ROOT=$(mktemp -d)
CASE_DIR=""
cleanup() {
  chmod -R u+rwX "${TEST_ROOT}" 2>/dev/null || true
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

# Sentinels planted in the mocked credentials and in every service-cluster
# response body. None of them may ever appear in the evidence artifact.
SECRET_TOKEN='OCM_OFFLINE_TOKEN_SENTINEL'
SECRET_ACCOUNT='999988887777'
SECRET_ENDPOINT='https://api.example.invalid/api/osd_fleet_mgmt/v1/service_clusters'
SHARD_ID='shard-sentinel-aaaaaaaa'
SERVICE_CLUSTER_ID='sc-sentinel-bbbbbbbb'
TEST_SECTOR='sector-sentinel'
TEST_REGION='us-sentinel-1'
# The exit status the mocked `rosa create cluster` uses, so that reaching
# cluster creation is distinguishable from any other failure.
CREATE_SENTINEL_STATUS=97

fail() {
  echo "FAIL: ${CASE_NAME:-setup}: $*" >&2
  exit 1
}

# The CI image for this test (openshift/ci:ci_shellcheck_latest) ships neither
# cmp(1) nor diff(1), so file comparisons are done with bash builtins only.
# Reading with `read -d ''` consumes the whole file, trailing newlines
# included, which keeps the comparison byte-exact rather than line-wise. A
# bash variable cannot hold a NUL, so the comparison stops at one; everything
# compared here is argv log lines and rendered JSON, which never contain one.
FILE_RAW=""
read_file_raw() {
  FILE_RAW=""
  [[ -f "$1" ]] || return 0
  IFS= read -r -d '' FILE_RAW < "$1" || true
  return 0
}

assert_contains() {
  local file="$1" expected="$2"
  [[ -f "${file}" ]] || fail "expected file ${file} to exist"
  if ! grep -Fq -- "${expected}" "${file}"; then
    sed -n '1,240p' "${file}" >&2
    fail "expected '${expected}' in ${file}"
  fi
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  [[ -f "${file}" ]] || fail "expected file ${file} to exist"
  if grep -Fq -- "${unexpected}" "${file}"; then
    sed -n '1,240p' "${file}" >&2
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_equals() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] \
    || fail "${description}: expected '${expected}', got '${actual}'"
}

assert_missing() {
  local path="$1" description="$2"
  [[ ! -e "${path}" ]] || fail "${description}: did not expect ${path} to exist"
}

# The step wraps `rosa create cluster` in its own retry/report logic and then
# exits 1, so reaching cluster creation is asserted from the recorded argv and
# the sentinel status it reported, not from the step's own exit status.
assert_reached_cluster_creation() {
  assert_equals "${STEP_STATUS}" "1" "the step reports the failed cluster creation"
  [[ -f "${CREATE_LOG}" ]] || fail "expected the step to reach rosa create cluster"
  assert_contains "${CASE_DIR}/stdout" "exit code: ${CREATE_SENTINEL_STATUS}"
}

assert_file_lines() {
  local file="$1" expected="$2" description="$3"
  local actual=0
  [[ ! -f "${file}" ]] || actual=$(grep -c '' "${file}")
  assert_equals "${actual}" "${expected}" "${description}"
}

# Parity guard: the two service-cluster lookups must keep hitting the same
# endpoint with the same search parameters, in the same order, as before the
# evidence artifact existed. Takes the expected query sequence as arguments.
assert_service_cluster_calls() {
  local expected_file="${CASE_DIR}/expected-sc-argv" query
  : > "${expected_file}"
  for query in "$@"; do
    printf "get /api/osd_fleet_mgmt/v1/service_clusters --parameter search=sector is '%s' and region is '%s' and status in ('%s')\n" \
      "${TEST_SECTOR}" "${TEST_REGION}" "${query}" >> "${expected_file}"
  done
  grep -F "status in (" "${CASE_DIR}/state/ocm-argv" > "${CASE_DIR}/actual-sc-argv" || true
  local expected_raw actual_raw
  read_file_raw "${expected_file}"; expected_raw="${FILE_RAW}"
  read_file_raw "${CASE_DIR}/actual-sc-argv"; actual_raw="${FILE_RAW}"
  if [[ "${expected_raw}" != "${actual_raw}" ]]; then
    printf -- '--- expected service-cluster calls ---\n%s--- actual service-cluster calls ---\n%s' \
      "${expected_raw}" "${actual_raw}" >&2
    fail "the service-cluster lookup calls changed"
  fi
}

# The artifact is hand-rendered JSON with a fixed v1 schema, and the CI image
# for this test (openshift/ci:ci_shellcheck_latest) ships neither python3 nor
# jq, so a check that depended on a JSON library would silently stop running
# exactly where it matters. The primary check is therefore a strict
# whole-document match built only on perl, which both the CI image and local
# environments provide. It is stronger than well-formedness: key order,
# indentation, value grammars and the closed token sets all have to hold.
# assert_strict_matcher_rejects_damage proves it is not a rubber stamp, and a
# real JSON parser runs as a cross-check wherever one exists.
command -v perl >/dev/null 2>&1 || fail "perl is required to validate the evidence artifact"

EVIDENCE_OUTCOME_RE='"(?:skipped|command_failed|empty_response|unreadable_response|empty_result|no_usable_references|candidates)"'
EVIDENCE_COUNT_RE='(?:null|\d{1,6})'
EVIDENCE_LOOKUP_RE='\{"attempt":[ ]\d{1,3},[ ]"query":[ ]"(?:ready|maintenance)",[ ]"executed":[ ](?:true|false),[ ]"outcome":[ ]'"${EVIDENCE_OUTCOME_RE}"',[ ]"get_exit_code":[ ]'"${EVIDENCE_COUNT_RE}"',[ ]"extract_exit_code":[ ]'"${EVIDENCE_COUNT_RE}"',[ ]"shard_references":[ ]'"${EVIDENCE_COUNT_RE}"',[ ]"usable_shard_references":[ ]'"${EVIDENCE_COUNT_RE}"',[ ]"step_saw_references":[ ](?:true|false)\}'
# shellcheck disable=SC2089 # A perl regex handed to perl through the environment, never run as a command.
EVIDENCE_SCHEMA_RE='
\A\{\n
[ ]{2}"schema":[ ]"rosa-shard-lookup-evidence/v1",\n
[ ]{2}"step":[ ]"rosa-cluster-provision",\n
[ ]{2}"scope":[ ]"client_lookup_only",\n
[ ]{2}"phase":[ ]"(?:service_cluster_lookup|provision_shard_selection|provision_shard_selected)",\n
[ ]{2}"outcome":[ ]"(?:in_progress|references_found|exhausted|aborted)",\n
[ ]{2}"max_attempts":[ ]\d{1,3},\n
[ ]{2}"attempts_started":[ ]\d{1,3},\n
[ ]{2}"maintenance_fallback_executed":[ ](?:true|false),\n
[ ]{2}"lookups":[ ]\[(?:\n[ ]{4}'"${EVIDENCE_LOOKUP_RE}"'(?:,\n[ ]{4}'"${EVIDENCE_LOOKUP_RE}"')*)?\n[ ]{2}\],\n
[ ]{2}"lookups_total":[ ]\d{1,6}\n
\}\n\z
'
# shellcheck disable=SC2090 # As above: exported verbatim for perl, never re-split by the shell.
export EVIDENCE_SCHEMA_RE

matches_evidence_schema() {
  perl -0777 -ne 'exit(/$ENV{EVIDENCE_SCHEMA_RE}/x ? 0 : 1)' "$1"
}

JSON_PARSER="none"
if command -v python3 >/dev/null 2>&1; then
  JSON_PARSER="python3"
elif command -v jq >/dev/null 2>&1; then
  JSON_PARSER="jq"
fi
echo "evidence validation: strict perl schema matcher, JSON parser cross-check: ${JSON_PARSER}"

assert_valid_evidence() {
  local file="$1"
  [[ -f "${file}" ]] || fail "expected evidence file ${file} to exist"
  matches_evidence_schema "${file}" \
    || { cat "${file}" >&2; fail "${file} does not match the v1 evidence schema"; }
  case "${JSON_PARSER}" in
    python3)
      python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "${file}" \
        || { cat "${file}" >&2; fail "${file} is not valid JSON"; }
      ;;
    jq)
      jq -e . "${file}" >/dev/null \
        || { cat "${file}" >&2; fail "${file} is not valid JSON"; }
      ;;
  esac
  # No response content, credential, endpoint or identifier may survive into
  # the artifact, and neither may the sector or region the step searched for.
  local sentinel
  for sentinel in "${SECRET_TOKEN}" "${SECRET_ACCOUNT}" "${SECRET_ENDPOINT}" \
    "${SHARD_ID}" "${SERVICE_CLUSTER_ID}" "${TEST_SECTOR}" "${TEST_REGION}" \
    "provision_shard_reference" "osd_fleet_mgmt" "sector is" "Traceback" "error"; do
    assert_not_contains "${file}" "${sentinel}"
  done
}

# Prove the strict matcher rejects a damaged artifact, so a passing match
# cannot be mistaken for the matcher simply never failing.
assert_strict_matcher_rejects_damage() {
  local file="$1" damaged="${TEST_ROOT}/damaged.json"
  sed 's/"outcome": "\([a-z_]*\)"/"outcome": "unexpected_token"/' "${file}" > "${damaged}"
  local original_raw damaged_raw
  read_file_raw "${file}"; original_raw="${FILE_RAW}"
  read_file_raw "${damaged}"; damaged_raw="${FILE_RAW}"
  if [[ "${original_raw}" == "${damaged_raw}" ]]; then
    fail "could not damage ${file} for the negative matcher check"
  fi
  if matches_evidence_schema "${damaged}"; then
    fail "the strict schema matcher accepted an artifact with an out-of-set token"
  fi
  rm -f "${damaged}"
}

# ---------------------------------------------------------------------------
# Fixtures
#
# A service-cluster lookup fixture is the triple the step actually observes:
# the exit status of `ocm get`, the body it printed, and the exit status and
# stdout of the `jq` extraction the step runs over that body. The mocks replay
# the triple; assert_fixture_parity_with_jq re-derives the extraction halves
# with real jq wherever jq is installed, so the scripted values cannot drift
# away from jq's actual behaviour.
# ---------------------------------------------------------------------------
FIXTURE_DIR=""

define_fixture() {
  local name="$1" get_rc="$2" body="$3" extract_rc="$4" extract_out="$5"
  mkdir -p "${FIXTURE_DIR}/${name}"
  printf '%s' "${get_rc}" > "${FIXTURE_DIR}/${name}/get_rc"
  printf '%s' "${body}" > "${FIXTURE_DIR}/${name}/body"
  printf '%s' "${extract_rc}" > "${FIXTURE_DIR}/${name}/extract_rc"
  printf '%s' "${extract_out}" > "${FIXTURE_DIR}/${name}/extract_out"
}

# Bodies shared by several cases. Each carries the sentinels so that any leak
# into the artifact is caught.
body_with_shards() {
  local count="$1" index id_json=""
  for (( index = 0; index < count; index++ )); do
    id_json+="${id_json:+,}"'{"id": "'"${SERVICE_CLUSTER_ID}-${index}"'", "provision_shard_reference": {"id": "'"${SHARD_ID}-${index}"'", "href": "'"${SECRET_ENDPOINT}"'"}}'
  done
  printf '{"kind": "ServiceClusterList", "items": [%s]}\n' "${id_json}"
}

body_without_references() {
  printf '{"kind": "ServiceClusterList", "items": [{"id": "%s", "provision_shard_reference": {"href": "%s"}}]}\n' \
    "${SERVICE_CLUSTER_ID}" "${SECRET_ENDPOINT}"
}

body_empty_items() {
  printf '{"kind": "ServiceClusterList", "page": 1, "size": 0, "total": 0, "items": []}\n'
}

body_no_items_key() {
  printf '{"kind": "Error", "reason": "%s is unavailable"}\n' "${SECRET_ENDPOINT}"
}

body_invalid_json() {
  printf 'Gateway timeout while calling %s\n' "${SECRET_ENDPOINT}"
}

# ---------------------------------------------------------------------------
# Mocks
# ---------------------------------------------------------------------------
make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  # ocm: login is a no-op; a service-cluster search replays the next fixture
  # queued for that query; a provision shard read returns the topology the
  # case asked for. Every invocation is logged so call counts can be pinned.
  cat > "${mock_dir}/ocm" <<'EOF'
#!/bin/bash
state="${MOCK_STATE_DIR}"
printf '%s\n' "$*" >> "${state}/ocm-argv"
case "$1" in
  login)
    echo "ocm login ok"
    exit 0
    ;;
esac
if [[ "$*" == *"status in ('ready')"* ]]; then
  query="ready"
elif [[ "$*" == *"status in ('maintenance')"* ]]; then
  query="maintenance"
elif [[ "$*" == *"/api/clusters_mgmt/v1/provision_shards/"* ]]; then
  printf '%s\n' "$*" >> "${state}/ocm-topology-argv"
  printf '{"id": "requested", "hypershift_config": {"topology": "%s"}}\n' "${MOCK_TOPOLOGY:-dedicated}"
  exit 0
elif [[ "$*" == *"/api/osd_fleet_mgmt/v1/service_clusters"* ]]; then
  # The sector-only query the step logs for debugging once the retries are
  # exhausted. It is not one of the two lookups under test.
  printf '%s\n' "$*" >> "${state}/ocm-debug-argv"
  printf '{"kind": "ServiceClusterList", "items": []}\n'
  exit 0
else
  echo "unexpected ocm invocation: $*" >&2
  exit 64
fi
count=0
[[ ! -f "${state}/${query}-count" ]] || count=$(cat "${state}/${query}-count")
count=$(( count + 1 ))
printf '%s' "${count}" > "${state}/${query}-count"
# A case lists one fixture per attempt; the last one repeats for any further
# attempt, so a five-attempt case needs only the fixture that keeps repeating.
list="${MOCK_FIXTURES_READY}"
[[ "${query}" != "maintenance" ]] || list="${MOCK_FIXTURES_MAINTENANCE}"
read -r -a names <<< "${list}"
index=$(( count - 1 ))
(( index < ${#names[@]} )) || index=$(( ${#names[@]} - 1 ))
fixture="${MOCK_FIXTURE_DIR}/${names[${index}]}"
printf '%s' "${fixture}" > "${state}/last-sc-fixture"
cat "${fixture}/body"
exit "$(cat "${fixture}/get_rc")"
EOF

  # jq is mocked because the step-registry shellcheck image does not ship it.
  # Only the filters this step runs are implemented. The provision shard
  # reference extraction replays the fixture triple after checking that the
  # body it was handed is the one the ocm mock just served, so the mock cannot
  # drift out of step with the response under test.
  cat > "${mock_dir}/jq" <<'EOF'
#!/bin/bash
state="${MOCK_STATE_DIR}"
filter="${*: -1}"
input=$(cat)
case "${filter}" in
  '.items[].provision_shard_reference.id')
    printf '%s\n' "extract" >> "${state}/jq-extract-calls"
    fixture=$(cat "${state}/last-sc-fixture")
    expected=$(cat "${fixture}/body")
    if [[ "${input}" != "${expected}" ]]; then
      echo "jq mock: extraction input did not match the served body" >&2
      exit 70
    fi
    out=$(cat "${fixture}/extract_out")
    [[ -z "${out}" ]] || printf '%s\n' "${out}"
    exit "$(cat "${fixture}/extract_rc")"
    ;;
  '.hypershift_config.topology')
    printf '%s\n' "${MOCK_TOPOLOGY:-dedicated}"
    ;;
  '."AWS Account ID"')
    printf '%s\n' "${MOCK_AWS_ACCOUNT_ID}"
    ;;
  '.[].raw_id'|'.[] | select(.available_upgrades!=null) .raw_id')
    printf '%s\n' "${MOCK_VERSION}"
    ;;
  '.id')
    printf '%s\n' "oidc-config-id"
    ;;
  '.refs.pulls[].author // empty'|'.job // empty'|'(.extra_refs // [])[] | .repo + "-" + .base_ref'|'.management_cluster // empty')
    : # The step tolerates empty output for all of these.
    ;;
  *)
    # record_cluster builds its filter dynamically; the resulting
    # cluster-config is not under test here, so pass the payload through.
    printf '%s\n' "${input}"
    ;;
esac
exit 0
EOF

  cat > "${mock_dir}/rosa" <<'EOF'
#!/bin/bash
state="${MOCK_STATE_DIR}"
printf '%s\n' "$*" >> "${state}/rosa-argv"
case "$1 ${2:-}" in
  "login "*)      echo "rosa login ok" ;;
  "whoami "*)     printf '{"AWS Account ID": "%s"}\n' "${MOCK_AWS_ACCOUNT_ID}" ;;
  "list clusters") echo "NAME STATE" ;;
  "list versions") printf '[{"raw_id": "%s"}]\n' "${MOCK_VERSION}" ;;
  "create cluster")
    printf '%s\n' "$*" > "${state}/rosa-create"
    exit "${MOCK_CREATE_STATUS}"
    ;;
  *) echo "unexpected rosa invocation: $*" >&2; exit 64 ;;
esac
exit 0
EOF

  # Keep the step offline and fast: no DNS probe and no real retry delays.
  cat > "${mock_dir}/dig" <<'EOF'
#!/bin/bash
echo "203.0.113.1"
EOF

  cat > "${mock_dir}/sleep" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/sleep-argv"
# A non-zero status stands in for the step dying mid-loop, which is how the
# incremental write is observed.
exit "${MOCK_SLEEP_STATUS:-0}"
EOF

  # mktemp is only intercepted to exercise the staging failure paths; every
  # other call is delegated to the real binary found on the standard PATH.
  # MOCK_MKTEMP_STAGED hands back a staging path the case prepared itself,
  # relative to the directory the step asked for, so a case can decide what
  # kind of filesystem object the step finds there.
  cat > "${mock_dir}/mktemp" <<'EOF'
#!/bin/bash
if [[ "$*" == *"rosa-shard-lookup-evidence"* ]]; then
  if [[ "${MOCK_MKTEMP_FAIL:-false}" == "true" ]]; then
    echo "mktemp: refusing to create the staging file" >&2
    exit 1
  fi
  if [[ -n "${MOCK_MKTEMP_STAGED:-}" ]]; then
    # Only the bare "<dir>/<template>XXXXXX" shape the step uses can be
    # rewritten this way. Fail loudly rather than hand back a bad path if the
    # step ever starts calling mktemp differently.
    template="${!#}"
    if [[ $# -ne 1 || "${template}" != */*XXXXXX ]]; then
      echo "mktemp mock: unexpected staging invocation: $*" >&2
      exit 64
    fi
    printf '%s\n' "${template%/*}/${MOCK_MKTEMP_STAGED}"
    exit 0
  fi
fi
PATH=/usr/local/bin:/usr/bin:/bin exec mktemp "$@"
EOF

  chmod 0755 "${mock_dir}"/*
}

# ---------------------------------------------------------------------------
# Step invocation
# ---------------------------------------------------------------------------
run_step() {
  local case_name="$1" ready_fixtures="$2" maintenance_fixtures="$3"
  shift 3

  CASE_NAME="${case_name}"
  CASE_DIR="${TEST_ROOT}/${case_name}"
  local mock_dir="${CASE_DIR}/bin"
  local shared_dir="${CASE_DIR}/shared"
  local profile_dir="${CASE_DIR}/profile"
  local artifact_dir="${CASE_DIR}/artifacts"
  rm -rf "${CASE_DIR}"
  mkdir -p "${mock_dir}" "${shared_dir}" "${profile_dir}" "${artifact_dir}" "${CASE_DIR}/state"
  make_mocks "${mock_dir}"

  printf 'ci-rosa-test\n' > "${shared_dir}/cluster-prefix"
  printf '%s' "${SECRET_TOKEN}" > "${profile_dir}/ocm-token"
  printf 'fake-aws-credentials\n' > "${profile_dir}/.awscred"
  printf 'subnet-public\n' > "${shared_dir}/public_subnet_ids"
  printf 'subnet-private\n' > "${shared_dir}/private_subnet_ids"
  printf 'arn:aws:iam::account:role/ci-Installer-Role\narn:aws:iam::account:role/ci-Support-Role\narn:aws:iam::account:role/ci-Worker-Role\n' \
    > "${shared_dir}/account-roles-arns"
  printf '{"id": "oidc-config-id"}\n' > "${shared_dir}/oidc-config"

  # Case-specific tweaks (for example making ARTIFACT_DIR unwritable) run
  # after the fixtures are in place and before the step starts.
  local hook
  for hook in "$@"; do
    "${hook}" "${CASE_DIR}"
  done

  set +o errexit
  env -i \
    PATH="${mock_dir}:/usr/local/bin:/usr/bin:/bin" \
    HOME="${CASE_DIR}" \
    MOCK_STATE_DIR="${CASE_DIR}/state" \
    MOCK_FIXTURE_DIR="${FIXTURE_DIR}" \
    MOCK_FIXTURES_READY="${ready_fixtures}" \
    MOCK_FIXTURES_MAINTENANCE="${maintenance_fixtures}" \
    MOCK_TOPOLOGY="${CASE_TOPOLOGY:-dedicated}" \
    MOCK_MKTEMP_FAIL="${CASE_MKTEMP_FAIL:-false}" \
    MOCK_MKTEMP_STAGED="${CASE_MKTEMP_STAGED:-}" \
    MOCK_SLEEP_STATUS="${CASE_SLEEP_STATUS:-0}" \
    MOCK_CREATE_STATUS="${CREATE_SENTINEL_STATUS}" \
    MOCK_AWS_ACCOUNT_ID="${SECRET_ACCOUNT}" \
    MOCK_VERSION="4.99.0" \
    SHARED_DIR="${shared_dir}" \
    CLUSTER_PROFILE_DIR="${profile_dir}" \
    ARTIFACT_DIR="${artifact_dir}" \
    LEASED_RESOURCE="${TEST_REGION}" \
    REGION="" \
    OCM_LOGIN_ENV="staging" \
    JOB_SPEC='{"job": "synthetic"}' \
    JOB_TYPE="periodic" \
    HOSTED_CP="true" \
    CLUSTER_SECTOR="${TEST_SECTOR}" \
    STS="true" \
    CLUSTER_NAME="" \
    COMPUTE_MACHINE_TYPE="m5.xlarge" \
    WORKER_DISK_SIZE="" \
    POD_CIDR="" \
    MULTI_AZ="false" \
    AVAILABILITY_ZONES="" \
    REPLICAS="2" \
    ENABLE_AUTOSCALING="false" \
    MIN_REPLICAS="2" \
    MAX_REPLICAS="6" \
    DEFAULT_MACHINE_POOL_LABELS="" \
    OPENSHIFT_VERSION="4.99.0" \
    VERSION_OFFSET_FROM_LATEST="" \
    CHANNEL_GROUP="nightly" \
    EC_BUILD="false" \
    ENABLE_BYOVPC="false" \
    ETCD_ENCRYPTION="false" \
    STORAGE_ENCRYPTION="false" \
    PRIVATE="false" \
    PRIVATE_LINK="false" \
    PRIVATE_DEFAULT_INGRESS="false" \
    ENABLE_PROXY="false" \
    BYO_OIDC="false" \
    ENABLE_AUDIT_LOG="false" \
    EC2_METADATA_HTTP_TOKENS="optional" \
    DISABLE_WORKLOAD_MONITORING="false" \
    DISABLE_SCP_CHECKS="false" \
    ADDITIONAL_SECURITY_GROUP="false" \
    FIPS="false" \
    CLUSTER_TAGS="" \
    ADDITIONAL_PROPERTIES="" \
    ENABLE_SHARED_VPC="no" \
    AVAILABLE_UPGRADE="no" \
    DRY_RUN="false" \
    CLUSTER_TIMEOUT="7200" \
    NO_CNI="false" \
    CONFIGURE_CLUSTER_AUTOSCALER="false" \
    LONG_CLUSTER_NAME_ENABLED="false" \
    SPECIFY_DOMAIN_PREFIX="false" \
    ENABLE_BILLING_ACCOUNT="no" \
    EXTERNAL_AUTH_PROVIDERS_ENABLED="false" \
    bash "${COMMAND_SCRIPT}" > "${CASE_DIR}/stdout" 2> "${CASE_DIR}/stderr"
  STEP_STATUS=$?
  set -o errexit

  # Nothing that is a credential or an endpoint may reach the job log. The
  # step legitimately prints the sector, the region and psList, so those are
  # checked only against the artifact.
  local stream
  for stream in stdout stderr; do
    assert_not_contains "${CASE_DIR}/${stream}" "${SECRET_TOKEN}"
    assert_not_contains "${CASE_DIR}/${stream}" "${SECRET_ENDPOINT}"
  done

  EVIDENCE="${artifact_dir}/${EVIDENCE_NAME}"
  SLEEP_LOG="${CASE_DIR}/state/sleep-argv"
  CREATE_LOG="${CASE_DIR}/state/rosa-create"
}

# Count the lookup entries recorded in the artifact without needing a JSON
# parser: every entry is rendered on its own line.
evidence_lookup_entries() {
  grep -c '"attempt": ' "${EVIDENCE}" || true
}

# ---------------------------------------------------------------------------
# Fixture definitions
# ---------------------------------------------------------------------------
FIXTURE_DIR="${TEST_ROOT}/fixtures"
mkdir -p "${FIXTURE_DIR}"

define_fixture "two-candidates" 0 "$(body_with_shards 2)" 0 \
  "$(printf '%s-0\n%s-1' "${SHARD_ID}" "${SHARD_ID}")"
define_fixture "one-candidate" 0 "$(body_with_shards 1)" 0 "${SHARD_ID}-0"
define_fixture "empty-items" 0 "$(body_empty_items)" 0 ""
define_fixture "null-references" 0 "$(body_without_references)" 0 "null"
define_fixture "no-items-key" 0 "$(body_no_items_key)" 5 ""
define_fixture "invalid-json" 0 "$(body_invalid_json)" 5 ""
define_fixture "empty-response" 0 "" 0 ""
define_fixture "get-failed" 23 "" 0 ""

# Confirm the scripted extraction halves really are what jq does to each body.
# Skipped, with a notice, where jq is not installed.
assert_fixture_parity_with_jq() {
  if ! command -v jq >/dev/null 2>&1; then
    echo "NOTE: jq is not installed, skipping the fixture/jq parity cross-check"
    return 0
  fi
  local name body expected_out expected_rc actual_out actual_rc
  for name in two-candidates one-candidate empty-items null-references \
    no-items-key invalid-json empty-response; do
    body=$(cat "${FIXTURE_DIR}/${name}/body")
    expected_out=$(cat "${FIXTURE_DIR}/${name}/extract_out")
    expected_rc=$(cat "${FIXTURE_DIR}/${name}/extract_rc")
    actual_rc=0
    actual_out=$(jq -r '.items[].provision_shard_reference.id' <<< "${body}" 2>/dev/null) || actual_rc=$?
    assert_equals "${actual_out}" "${expected_out}" "fixture ${name}: jq stdout parity"
    # jq's exact non-zero status varies between releases; the step only
    # distinguishes zero from non-zero, so parity is checked the same way.
    if [[ "${expected_rc}" == "0" ]]; then
      assert_equals "${actual_rc}" "0" "fixture ${name}: jq exit status parity"
    else
      [[ "${actual_rc}" != "0" ]] \
        || fail "fixture ${name}: expected real jq to fail, it exited 0"
    fi
  done
  echo "PASS: fixtures replay real jq behaviour"
}

# ---------------------------------------------------------------------------
# Cases
# ---------------------------------------------------------------------------
CASE_NAME="startup"
STEP_STATUS=0
EVIDENCE=""
SLEEP_LOG=""
CREATE_LOG=""
CASE_TOPOLOGY="dedicated"
CASE_MKTEMP_FAIL="false"
CASE_SLEEP_STATUS="0"

assert_fixture_parity_with_jq

# 1. The ready lookup returns usable references on the first attempt. The
#    maintenance query must not run, and the step must reach cluster creation
#    with the shard it has always picked.
test_candidates_on_first_attempt() {
  run_step "candidates-first-attempt" "two-candidates" "empty-items"
  assert_reached_cluster_creation
  assert_valid_evidence "${EVIDENCE}"
  assert_strict_matcher_rejects_damage "${EVIDENCE}"
  assert_service_cluster_calls ready
  assert_missing "${SLEEP_LOG}" "no retry sleep on a first-attempt success"
  assert_contains "${EVIDENCE}" '"phase": "provision_shard_selected"'
  assert_contains "${EVIDENCE}" '"outcome": "references_found"'
  assert_contains "${EVIDENCE}" '"maintenance_fallback_executed": false'
  assert_contains "${EVIDENCE}" '"attempts_started": 1'
  assert_contains "${EVIDENCE}" '"lookups_total": 2'
  assert_contains "${EVIDENCE}" '"query": "ready", "executed": true, "outcome": "candidates", "get_exit_code": 0, "extract_exit_code": 0, "shard_references": 2, "usable_shard_references": 2, "step_saw_references": true'
  # The skipped maintenance lookup is recorded, so an absent entry is never
  # read as a lookup that came back empty.
  assert_contains "${EVIDENCE}" '"query": "maintenance", "executed": false, "outcome": "skipped"'
  assert_equals "$(evidence_lookup_entries)" "2" "two lookup entries"
  # mktemp stages at 0600; the artifact carries no secrets and has to be
  # readable by the job's artifact uploader.
  assert_equals "$(stat -c '%a' "${EVIDENCE}")" "644" "artifact mode"
  # Parity: the shard the step selected is unchanged.
  assert_contains "${CREATE_LOG}" "--properties provision_shard_id:${SHARD_ID}-1"
  echo "PASS: ${CASE_NAME}"
}

# 2. A successful but empty ready result falls back to maintenance, which
#    succeeds. The fallback has to be visible, and both outcomes distinct.
test_maintenance_fallback() {
  run_step "maintenance-fallback" "empty-items" "one-candidate"
  assert_reached_cluster_creation
  assert_valid_evidence "${EVIDENCE}"
  assert_service_cluster_calls ready maintenance
  assert_missing "${SLEEP_LOG}" "no retry sleep once the fallback succeeds"
  assert_contains "${EVIDENCE}" '"maintenance_fallback_executed": true'
  assert_contains "${EVIDENCE}" '"phase": "provision_shard_selected"'
  assert_contains "${EVIDENCE}" '"query": "ready", "executed": true, "outcome": "empty_result", "get_exit_code": 0, "extract_exit_code": 0, "shard_references": 0, "usable_shard_references": 0, "step_saw_references": false'
  assert_contains "${EVIDENCE}" '"query": "maintenance", "executed": true, "outcome": "candidates", "get_exit_code": 0, "extract_exit_code": 0, "shard_references": 1, "usable_shard_references": 1, "step_saw_references": true'
  assert_contains "${CREATE_LOG}" "--properties provision_shard_id:${SHARD_ID}-0"
  echo "PASS: ${CASE_NAME}"
}

# 3. Both queries keep returning an empty list. The retry schedule, the exit
#    status and the absence of a cluster all have to be unchanged, and every
#    attempt has to appear in the artifact.
test_exhausted_retries() {
  run_step "exhausted-retries" "empty-items" "empty-items"
  assert_equals "${STEP_STATUS}" "1" "exits 1 after exhausting the retries"
  assert_valid_evidence "${EVIDENCE}"
  assert_missing "${CREATE_LOG}" "no cluster is created without a shard"
  assert_service_cluster_calls ready maintenance ready maintenance ready maintenance ready maintenance ready maintenance
  assert_file_lines "${CASE_DIR}/state/ocm-debug-argv" 1 "the sector-only debug query still runs once"
  assert_file_lines "${SLEEP_LOG}" 4 "four retry sleeps"
  assert_contains "${SLEEP_LOG}" "30"
  assert_contains "${EVIDENCE}" '"outcome": "exhausted"'
  assert_contains "${EVIDENCE}" '"phase": "service_cluster_lookup"'
  assert_contains "${EVIDENCE}" '"attempts_started": 5'
  assert_contains "${EVIDENCE}" '"maintenance_fallback_executed": true'
  assert_contains "${EVIDENCE}" '"lookups_total": 10'
  assert_equals "$(evidence_lookup_entries)" "10" "ten lookup entries"
  assert_contains "${EVIDENCE}" '{"attempt": 5, "query": "maintenance", "executed": true, "outcome": "empty_result"'
  echo "PASS: ${CASE_NAME}"
}

# 4. The `ocm get` itself fails. The step has always died on the spot with the
#    command's own status; the evidence must be on disk before it does, and it
#    must not be confused with an empty result.
test_command_failure() {
  run_step "command-failure" "get-failed" "one-candidate"
  assert_equals "${STEP_STATUS}" "23" "re-raises the ocm exit status"
  assert_valid_evidence "${EVIDENCE}"
  assert_missing "${CREATE_LOG}" "no cluster is created after a failed lookup"
  assert_service_cluster_calls ready
  assert_contains "${EVIDENCE}" '"outcome": "aborted"'
  assert_contains "${EVIDENCE}" '"query": "ready", "executed": true, "outcome": "command_failed", "get_exit_code": 23, "extract_exit_code": 0, "shard_references": null, "usable_shard_references": null, "step_saw_references": false'
  assert_contains "${EVIDENCE}" '"maintenance_fallback_executed": false'
  assert_contains "${EVIDENCE}" '"lookups_total": 1'
  echo "PASS: ${CASE_NAME}"
}

# 5. The response is not JSON at all. The extraction fails, so the step dies
#    with the extraction's status, and the artifact says the response could
#    not be read rather than that nothing was found.
test_invalid_json_response() {
  run_step "invalid-json" "invalid-json" "one-candidate"
  assert_equals "${STEP_STATUS}" "5" "re-raises the extraction exit status"
  assert_valid_evidence "${EVIDENCE}"
  assert_missing "${CREATE_LOG}" "no cluster is created after an unreadable response"
  assert_service_cluster_calls ready
  assert_contains "${EVIDENCE}" '"outcome": "aborted"'
  assert_contains "${EVIDENCE}" '"query": "ready", "executed": true, "outcome": "unreadable_response", "get_exit_code": 0, "extract_exit_code": 5, "shard_references": null, "usable_shard_references": null, "step_saw_references": false'
  echo "PASS: ${CASE_NAME}"
}

# 6. The response is JSON but carries no items array at all. Same bucket as
#    invalid JSON, and still clearly not an empty result.
test_missing_items_response() {
  run_step "missing-items" "no-items-key" "one-candidate"
  assert_equals "${STEP_STATUS}" "5" "re-raises the extraction exit status"
  assert_valid_evidence "${EVIDENCE}"
  assert_contains "${EVIDENCE}" '"outcome": "aborted"'
  assert_contains "${EVIDENCE}" '"query": "ready", "executed": true, "outcome": "unreadable_response"'
  assert_not_contains "${EVIDENCE}" '"outcome": "empty_result"'
  echo "PASS: ${CASE_NAME}"
}

# 7. The command succeeds and prints nothing. That is neither a failure nor a
#    successfully empty list, and the step still falls back to maintenance.
test_empty_response() {
  run_step "empty-response" "empty-response" "one-candidate"
  assert_reached_cluster_creation
  assert_valid_evidence "${EVIDENCE}"
  assert_service_cluster_calls ready maintenance
  assert_contains "${EVIDENCE}" '"query": "ready", "executed": true, "outcome": "empty_response", "get_exit_code": 0, "extract_exit_code": 0'
  assert_contains "${EVIDENCE}" '"maintenance_fallback_executed": true'
  echo "PASS: ${CASE_NAME}"
}

# 8. Service clusters are listed, but none of them carries a usable provision
#    shard reference. The step has always treated the resulting "null" line as
#    a reference and gone on to look it up; that behaviour is preserved, and
#    the artifact separates it from a genuine candidate.
test_no_usable_references() {
  CASE_TOPOLOGY="shared"
  run_step "no-usable-references" "null-references" "empty-items"
  CASE_TOPOLOGY="dedicated"
  assert_equals "${STEP_STATUS}" "1" "exits 1 when no shard has a usable topology"
  assert_valid_evidence "${EVIDENCE}"
  assert_missing "${CREATE_LOG}" "no cluster is created without a shard"
  assert_service_cluster_calls ready
  assert_contains "${EVIDENCE}" '"query": "ready", "executed": true, "outcome": "no_usable_references", "get_exit_code": 0, "extract_exit_code": 0, "shard_references": 1, "usable_shard_references": 0, "step_saw_references": true'
  # The step got past the lookup loop, so the evidence has to say so rather
  # than claim the lookups were exhausted.
  assert_contains "${EVIDENCE}" '"outcome": "references_found"'
  assert_contains "${EVIDENCE}" '"phase": "provision_shard_selection"'
  echo "PASS: ${CASE_NAME}"
}

# 9. The step dies between two retry attempts. Everything observed up to that
#    point must already be on disk, marked as still in progress, because the
#    artifact is rewritten after every lookup rather than only at the end.
test_incremental_write_survives_death_mid_loop() {
  CASE_SLEEP_STATUS="40"
  run_step "interrupted-mid-loop" "empty-items" "empty-items"
  CASE_SLEEP_STATUS="0"
  assert_equals "${STEP_STATUS}" "40" "the step dies on the retry sleep"
  assert_valid_evidence "${EVIDENCE}"
  assert_missing "${CREATE_LOG}" "no cluster is created"
  assert_service_cluster_calls ready maintenance
  # Neither of the terminal writes ran, so only the per-lookup writes can
  # account for what is on disk.
  assert_contains "${EVIDENCE}" '"outcome": "in_progress"'
  assert_contains "${EVIDENCE}" '"phase": "service_cluster_lookup"'
  assert_contains "${EVIDENCE}" '"attempts_started": 1'
  assert_contains "${EVIDENCE}" '"lookups_total": 2'
  assert_equals "$(evidence_lookup_entries)" "2" "both attempt-1 lookups are already recorded"
  echo "PASS: ${CASE_NAME}"
}

# 10. The destination is a symlink. The step must refuse to write through it,
#    leave the target alone, and still behave exactly as it otherwise would.
#
#    An ARTIFACT_DIR that is missing or wholly unwritable is handled by the
#    same helper but is not reachable here: the step writes payload-tag into
#    ARTIFACT_DIR hundreds of lines before the lookups, so it has already
#    failed by then for reasons unrelated to these diagnostics.
make_evidence_path_a_symlink() {
  printf 'untouched\n' > "$1/symlink-target"
  ln -s "$1/symlink-target" "$1/artifacts/${EVIDENCE_NAME}"
}
test_destination_is_a_symlink() {
  run_step "destination-symlink" "empty-items" "one-candidate" make_evidence_path_a_symlink
  assert_reached_cluster_creation
  assert_service_cluster_calls ready maintenance
  assert_contains "${CREATE_LOG}" "--properties provision_shard_id:${SHARD_ID}-0"
  assert_contains "${CASE_DIR}/stderr" "destination is not a regular file"
  assert_equals "$(cat "${CASE_DIR}/symlink-target")" "untouched" "the symlink target is not written through"
  [[ -L "${EVIDENCE}" ]] || fail "the symlink should still be a symlink"
  echo "PASS: ${CASE_NAME}"
}

# 11. Staging the artifact fails. Same requirement: diagnostics never change
#     the step, and nothing partial is left behind.
test_staging_failure() {
  CASE_MKTEMP_FAIL="true"
  run_step "staging-failure" "two-candidates" "empty-items"
  CASE_MKTEMP_FAIL="false"
  assert_reached_cluster_creation
  assert_missing "${EVIDENCE}" "no artifact is left behind when staging fails"
  assert_contains "${CASE_DIR}/stderr" "could not stage the artifact"
  assert_contains "${CREATE_LOG}" "--properties provision_shard_id:${SHARD_ID}-1"
  echo "PASS: ${CASE_NAME}"
}

# 12. The destination exists but is not a regular file. The step must refuse
#     to write through it and must still succeed.
make_evidence_path_a_directory() {
  mkdir -p "$1/artifacts/${EVIDENCE_NAME}"
}
test_destination_not_a_regular_file() {
  run_step "destination-not-a-file" "two-candidates" "empty-items" make_evidence_path_a_directory
  assert_reached_cluster_creation
  [[ -d "${EVIDENCE}" ]] || fail "the blocking directory should still be a directory"
  assert_contains "${CASE_DIR}/stderr" "destination is not a regular file"
  echo "PASS: ${CASE_NAME}"
}

# 13. and 14. Both artifact write failure paths clean up the staging file
#     before giving up, and on both of them that cleanup can itself fail --
#     the same filesystem problem that stopped the write usually also stops
#     the unlink. The step runs under `errexit`, and the helper is called as a
#     plain command, so a failing cleanup would propagate and kill a step that
#     is only collecting diagnostics. Both cases therefore pin the whole
#     provisioning flow, not just the log line: the lookups, the selected
#     shard and the exit status must be exactly what they are without the
#     artifact.
#
# 13. The write itself fails and the staging file cannot be removed. A staging
#     path that is a non-empty directory produces both at once, and does so
#     for any user.
make_staging_path_a_directory() {
  mkdir -p "$1/artifacts/.staged-as-directory"
  printf 'keep\n' > "$1/artifacts/.staged-as-directory/keep"
}
test_staging_write_failure_is_best_effort() {
  CASE_MKTEMP_STAGED=".staged-as-directory"
  run_step "staging-write-unremovable" "two-candidates" "empty-items" make_staging_path_a_directory
  CASE_MKTEMP_STAGED=""
  assert_reached_cluster_creation
  assert_service_cluster_calls ready
  assert_contains "${CREATE_LOG}" "--properties provision_shard_id:${SHARD_ID}-1"
  assert_missing "${EVIDENCE}" "no artifact is left behind when the write fails"
  assert_contains "${CASE_DIR}/stderr" "could not write the artifact"
  [[ -d "${CASE_DIR}/artifacts/.staged-as-directory" ]] \
    || fail "the unremovable staging path should still be there"
  echo "PASS: ${CASE_NAME}"
}

# 14. The write succeeds but the rename fails, and the staging file cannot be
#     removed either. A staging file inside a read-only directory produces
#     both: the file is still writable, but it can be neither unlinked from
#     its directory by `mv` nor by `rm`. A privileged user bypasses the
#     directory mode, so the case probes for the condition first and reports
#     a skip rather than passing vacuously.
staging_removal_can_be_blocked() {
  local probe="${TEST_ROOT}/rm-probe"
  rm -rf "${probe}"
  mkdir -p "${probe}/locked"
  : > "${probe}/locked/staged"
  chmod 0555 "${probe}/locked"
  # The status this function returns: 0 only when the probe file survived.
  local status=0
  if rm -f "${probe}/locked/staged" 2>/dev/null; then
    status=1
  fi
  # Restore the mode before the cleanup, or the probe directory outlives it.
  chmod 0755 "${probe}/locked"
  rm -rf "${probe}"
  return "${status}"
}
make_staging_path_unremovable() {
  mkdir -p "$1/artifacts/locked"
  : > "$1/artifacts/locked/staged"
  chmod 0555 "$1/artifacts/locked"
}
test_staging_place_failure_is_best_effort() {
  if ! staging_removal_can_be_blocked; then
    echo "NOTE: this user can remove files from a read-only directory, skipping staging-place-unremovable"
    return 0
  fi
  CASE_MKTEMP_STAGED="locked/staged"
  run_step "staging-place-unremovable" "two-candidates" "empty-items" make_staging_path_unremovable
  CASE_MKTEMP_STAGED=""
  assert_reached_cluster_creation
  assert_service_cluster_calls ready
  assert_contains "${CREATE_LOG}" "--properties provision_shard_id:${SHARD_ID}-1"
  assert_missing "${EVIDENCE}" "no artifact is left behind when the rename fails"
  assert_contains "${CASE_DIR}/stderr" "could not place the artifact"
  [[ -f "${CASE_DIR}/artifacts/locked/staged" ]] \
    || fail "the unremovable staging file should still be there"
  echo "PASS: ${CASE_NAME}"
}

test_candidates_on_first_attempt
test_maintenance_fallback
test_exhausted_retries
test_command_failure
test_invalid_json_response
test_missing_items_response
test_empty_response
test_no_usable_references
test_incremental_write_survives_death_mid_loop
test_destination_is_a_symlink
test_staging_failure
test_destination_not_a_regular_file
test_staging_write_failure_is_best_effort
test_staging_place_failure_is_best_effort

echo "PASS: rosa cluster provision shard lookup evidence tests"
