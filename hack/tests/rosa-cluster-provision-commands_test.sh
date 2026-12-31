#!/bin/bash

# Behavioural tests for the version lookup evidence emitted by
# rosa-cluster-provision-commands.sh. Everything here is synthetic: the rosa,
# ocm, jq and dig mocks never touch a network, an account or a cluster.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/cluster/provision/rosa-cluster-provision-commands.sh"
EVIDENCE_NAME="rosa-version-lookup-evidence.json"
TEST_ROOT=$(mktemp -d)
cleanup() {
  chmod -R u+rwX "${TEST_ROOT}" 2>/dev/null || true
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

# Sentinels that must never reach the evidence artifact. They are planted in
# the fixture catalog, the mocked credentials and the mocked command output.
SECRET_TOKEN='OCM_OFFLINE_TOKEN_SENTINEL'
SECRET_ACCOUNT='999988887777'
SECRET_ENDPOINT='https://api.example.invalid/api/clusters_mgmt/v1/versions'
CATALOG_VERSION='4.21.7'

fail() {
  echo "FAIL: $*" >&2
  exit 1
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
    sed -n '1,120p' "${file}" >&2
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_status() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected status ${expected}, got ${actual}"
}

assert_missing() {
  local path="$1" description="$2"
  [[ ! -e "${path}" ]] || fail "${description}: did not expect ${path} to exist"
}

# The artifact is hand-rendered JSON with a fixed v1 schema, and the CI image
# for this test (openshift/ci:ci_shellcheck_latest) ships neither python3 nor
# jq, so a check that depends on a JSON library would silently stop running
# exactly where it matters. The primary check is therefore a strict
# whole-document match against the schema, built only on perl, which both the
# CI image and local environments provide. It is stronger than mere
# well-formedness: key order, indentation, value grammars and the closed token
# sets all have to hold. assert_strict_matcher_rejects_damage proves it is not
# a rubber stamp, and a real parser runs as a cross-check where one exists.
command -v perl >/dev/null 2>&1 || fail "perl is required to validate the evidence artifact"

EVIDENCE_CHANNEL_RE='"(?:stable|candidate|nightly|fast|eus|other)"'
EVIDENCE_ATTEMPT_RE='\{"channel":[ ]'"${EVIDENCE_CHANNEL_RE}"',[ ]"outcome":[ ]"(?:lookup_error|empty_result|no_match)"\}'
# shellcheck disable=SC2089 # A perl regex handed to perl through the environment, never run as a command.
EVIDENCE_SCHEMA_RE='
\A\{\n
[ ]{2}"schema":[ ]"rosa-version-lookup-evidence/v1",\n
[ ]{2}"step":[ ]"rosa-cluster-provision",\n
[ ]{2}"scope":[ ]"client_lookup_only",\n
[ ]{2}"recorded_at":[ ]"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z",\n
[ ]{2}"request":[ ]\{\n
[ ]{4}"mode":[ ]"(?:latest|pattern|exact|other)",\n
[ ]{4}"requested_version":[ ]"(?:none|invalid|[0-9][0-9A-Za-z.\-]{0,63})",\n
[ ]{4}"channel_groups":[ ]\[(?:'"${EVIDENCE_CHANNEL_RE}"'(?:,[ ]'"${EVIDENCE_CHANNEL_RE}"')*)?\],\n
[ ]{4}"channel_groups_total":[ ]\d+,\n
[ ]{4}"filters":[ ]\{\n
[ ]{6}"hosted_cp":[ ](?:true|false),\n
[ ]{6}"available_upgrade":[ ](?:true|false),\n
[ ]{6}"ec_build":[ ](?:true|false)\n
[ ]{4}\}\n
[ ]{2}\},\n
[ ]{2}"attempts":[ ]\[(?:\n[ ]{4}'"${EVIDENCE_ATTEMPT_RE}"'(?:,\n[ ]{4}'"${EVIDENCE_ATTEMPT_RE}"')*)?\n[ ]{2}\],\n
[ ]{2}"attempts_total":[ ]\d+,\n
[ ]{2}"result":[ ]"no_version_selected"\n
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

assert_valid_json() {
  local file="$1"
  [[ -f "${file}" ]] || fail "expected JSON file ${file} to exist"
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
}

# Feed the matcher damaged copies of a real artifact and require every one to
# be rejected, so a matcher that silently stopped discriminating cannot pass.
assert_strict_matcher_rejects_damage() {
  local good="$1" scratch="${TEST_ROOT}/matcher-selftest" mutation damaged
  local -i index=0
  mkdir -p "${scratch}"
  matches_evidence_schema "${good}" || fail "the strict matcher rejected a real artifact"
  for mutation in \
    's/\}\n\z//' \
    's/"result"/"result/' \
    's/"no_version_selected"\n\}/"no_version_selected",\n}/' \
    's/"attempts": \[/"attempts": \{/' \
    's/"outcome": "no_match"/"outcome": "surprise"/' \
    's/"channel_groups_total": \d+/"channel_groups_total": "two"/' \
    's/\n//g'
  do
    index+=1
    damaged="${scratch}/damaged-${index}.json"
    perl -0777 -pe "${mutation}" "${good}" > "${damaged}"
    # Compared in the shell: the CI shellcheck image has no cmp or diff.
    [[ "$(cat "${good}")" != "$(cat "${damaged}")" ]] \
      || fail "self-test mutation ${index} (${mutation}) did not change the document"
    matches_evidence_schema "${damaged}" \
      && fail "the strict matcher accepted damaged JSON (mutation ${index}: ${mutation})"
  done
  return 0
}

make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  # rosa list versions prints one raw_id per line for the fixture channels, so
  # the mocked jq below is a pass-through. MOCK_<channel>_MODE selects the
  # synthetic outcome for that channel.
  cat > "${mock_dir}/rosa" <<EOF
#!/bin/bash
set -o nounset
state="\${MOCK_STATE_DIR}"
printf '%s\n' "\$*" >> "\${state}/rosa-argv"

case "\$1" in
  login)
    echo "Logged in (${SECRET_TOKEN} accepted) via ${SECRET_ENDPOINT}"
    exit 0
    ;;
  whoami)
    printf '%s\n' '{"AWS Account ID": "${SECRET_ACCOUNT}"}'
    exit 0
    ;;
  create)
    printf 'create\n' >> "\${state}/rosa-create"
    echo "create cluster halted by the test harness"
    exit 1
    ;;
  list)
    case "\$2" in
      clusters)
        exit 0
        ;;
      versions)
        channel=""
        for arg in "\$@"; do
          [[ "\${prev:-}" != "--channel-group" ]] || channel="\${arg}"
          prev="\${arg}"
        done
        printf '%s\n' "\${channel}" >> "\${state}/version-queries"
        mode_key="\${channel^^}"
        mode_var="MOCK_\${mode_key//[^A-Z0-9]/_}_MODE"
        mode="\${!mode_var:-catalog}"
        case "\${mode}" in
          query_error)
            echo "connection to ${SECRET_ENDPOINT} refused (token ${SECRET_TOKEN})" >&2
            exit 3
            ;;
          unparsable)
            printf 'MOCK_UNPARSABLE_PAYLOAD\n'
            exit 0
            ;;
          empty)
            exit 0
            ;;
          catalog)
            printf '%s\n' '${CATALOG_VERSION}' '4.21.6' '4.20.14' '4.20.0-ec.3'
            exit 0
            ;;
        esac
        exit 0
        ;;
    esac
    exit 0
    ;;
esac
exit 0
EOF

  cat > "${mock_dir}/ocm" <<EOF
#!/bin/bash
echo "ocm logged in via ${SECRET_ENDPOINT}"
exit 0
EOF

  # jq is mocked because the step-registry shellcheck image does not ship it.
  # The version pipeline is a pass-through so the fixture lines flow straight
  # through; "unparsable" input fails the way a real parse error would.
  cat > "${mock_dir}/jq" <<EOF
#!/bin/bash
set -o nounset
input=\$(cat)
case "\$*" in
  *'AWS Account ID'*)
    printf '%s\n' '${SECRET_ACCOUNT}'
    ;;
  *raw_id*)
    if [[ "\${input}" == *MOCK_UNPARSABLE_PAYLOAD* ]]; then
      echo "parse error: invalid input" >&2
      exit 2
    fi
    [[ -z "\${input}" ]] || printf '%s\n' "\${input}"
    ;;
  *'+='*)
    printf '%s\n' '{}'
    ;;
esac
exit 0
EOF

  # Present so the step takes the dig branch of its DNS diagnostics instead of
  # attempting a real getent resolution.
  cat > "${mock_dir}/dig" <<'EOF'
#!/bin/bash
exit 0
EOF

  # Lets a case fail just one of the step's two mktemp uses: the bare call that
  # creates the scratch file, or the templated call that stages the artifact.
  cat > "${mock_dir}/mktemp" <<'EOF'
#!/bin/bash
case "${MOCK_MKTEMP_FAIL:-none}" in
  scratch) [[ $# -ne 0 ]] || exit 1 ;;
  staging) [[ $# -eq 0 ]] || exit 1 ;;
esac
# -p resolves against the standard PATH, so this cannot recurse into the mock.
command -p mktemp "$@"
EOF

  chmod 0755 "${mock_dir}"/*
}

# run_step <case-name> [VAR=VALUE ...]; echoes nothing, sets CASE_DIR.
run_step() {
  local case_name="$1"
  shift
  CASE_DIR="${TEST_ROOT}/${case_name}"
  local shared_dir="${CASE_DIR}/shared" profile_dir="${CASE_DIR}/profile"
  local mock_dir="${CASE_DIR}/bin"
  mkdir -p "${CASE_DIR}/state" "${shared_dir}" "${profile_dir}"
  # -e, not -d: a case may stage a non-directory at this path on purpose.
  [[ -e "${CASE_DIR}/artifacts" ]] || mkdir -p "${CASE_DIR}/artifacts"
  make_mocks "${mock_dir}"
  printf 'ci-rosa-test\n' > "${shared_dir}/cluster-prefix"
  printf '[default]\naws_access_key_id = AKIAEXAMPLE\n' > "${profile_dir}/.awscred"
  printf '%s' "${SECRET_TOKEN}" > "${profile_dir}/ocm-token"

  set +e
  env -i \
    PATH="${mock_dir}:/usr/local/bin:/usr/bin:/bin" \
    HOME="${CASE_DIR}" \
    TMPDIR="${CASE_DIR}/state" \
    MOCK_STATE_DIR="${CASE_DIR}/state" \
    SHARED_DIR="${shared_dir}" \
    ARTIFACT_DIR="${CASE_DIR}/artifacts" \
    CLUSTER_PROFILE_DIR="${profile_dir}" \
    LEASED_RESOURCE="us-east-1" \
    JOB_TYPE="periodic" \
    JOB_SPEC='{}' \
    ORIGINAL_RELEASE_IMAGE_LATEST="registry.example.invalid/release:4.21.0-0.nightly-2026-01-02-030405" \
    OCM_LOGIN_ENV="staging" \
    CLUSTER_NAME="" \
    STS="true" \
    HOSTED_CP="false" \
    COMPUTE_MACHINE_TYPE="" \
    WORKER_DISK_SIZE="" \
    POD_CIDR="" \
    REGION="" \
    MULTI_AZ="false" \
    AVAILABILITY_ZONES="" \
    REPLICAS="2" \
    ENABLE_AUTOSCALING="false" \
    MIN_REPLICAS="2" \
    MAX_REPLICAS="6" \
    DEFAULT_MACHINE_POOL_LABELS="" \
    OPENSHIFT_VERSION="" \
    VERSION_OFFSET_FROM_LATEST="" \
    CHANNEL_GROUP="stable" \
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
    CLUSTER_SECTOR="" \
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
    "$@" \
    bash "${COMMAND_SCRIPT}" > "${CASE_DIR}/output.log" 2>&1
  RUN_STATUS=$?
  set -e
}

# A failed lookup must not leak the credential, the account id, the endpoint or
# the catalog contents into the artifact or claim anything about the service.
assert_evidence_is_clean() {
  local evidence="$1"
  assert_not_contains "${evidence}" "${SECRET_TOKEN}"
  assert_not_contains "${evidence}" "${SECRET_ACCOUNT}"
  assert_not_contains "${evidence}" "api.example.invalid"
  assert_not_contains "${evidence}" "https://"
  assert_not_contains "${evidence}" "${CATALOG_VERSION}"
  assert_not_contains "${evidence}" "4.20.0-ec.3"
  assert_not_contains "${evidence}" "connection"
  assert_not_contains "${evidence}" "parse error"
  assert_not_contains "${evidence}" "published"
  assert_not_contains "${evidence}" "AKIAEXAMPLE"
}

test_pattern_no_match_records_bounded_evidence() {
  run_step pattern-no-match \
    OPENSHIFT_VERSION="4.99" \
    CHANNEL_GROUP="stable,candidate" \
    HOSTED_CP="true" \
    AVAILABLE_UPGRADE="yes" \
    EC_BUILD="true"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "exhausted pattern search"
  assert_valid_json "${evidence}"
  assert_strict_matcher_rejects_damage "${evidence}"
  assert_contains "${evidence}" '"schema": "rosa-version-lookup-evidence/v1"'
  assert_contains "${evidence}" '"step": "rosa-cluster-provision"'
  assert_contains "${evidence}" '"scope": "client_lookup_only"'
  assert_contains "${evidence}" '"mode": "pattern"'
  assert_contains "${evidence}" '"requested_version": "4.99"'
  assert_contains "${evidence}" '"channel_groups": ["stable", "candidate"]'
  assert_contains "${evidence}" '"channel_groups_total": 2'
  assert_contains "${evidence}" '"attempts_total": 2'
  assert_contains "${evidence}" '"hosted_cp": true'
  assert_contains "${evidence}" '"available_upgrade": true'
  assert_contains "${evidence}" '"ec_build": true'
  assert_contains "${evidence}" '{"channel": "stable", "outcome": "no_match"}'
  assert_contains "${evidence}" '{"channel": "candidate", "outcome": "no_match"}'
  assert_contains "${evidence}" '"result": "no_version_selected"'
  # An RFC3339 UTC timestamp, not a local-time string.
  grep -Eq '"recorded_at": "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"' "${evidence}" \
    || fail "expected a UTC recorded_at timestamp in ${evidence}"
  # Exactly the two channels that were attempted, nothing accumulated.
  [[ "$(grep -c '"outcome":' "${evidence}")" == "2" ]] || fail "expected exactly two attempts"
  assert_evidence_is_clean "${evidence}"
  # Selection behaviour is untouched: the pre-existing top-level query plus one
  # query per channel, and no extra catalog query for the evidence itself.
  [[ "$(cat "${CASE_DIR}/state/version-queries")" == $'stable,candidate\nstable\ncandidate' ]] \
    || fail "unexpected catalog queries: $(tr '\n' ' ' < "${CASE_DIR}/state/version-queries")"
  assert_missing "${CASE_DIR}/state/rosa-create" "failed lookup"
  assert_missing "${CASE_DIR}/artifacts/payload-tag" "failed lookup"
}

test_lookup_and_parse_failures_are_distinguished() {
  run_step lookup-error \
    OPENSHIFT_VERSION="4.99.1" \
    CHANNEL_GROUP="stable,candidate" \
    EC_BUILD="true" \
    MOCK_STABLE_MODE="query_error" \
    MOCK_CANDIDATE_MODE="unparsable"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "lookup and parse failures"
  assert_valid_json "${evidence}"
  assert_contains "${evidence}" '"mode": "exact"'
  assert_contains "${evidence}" '"requested_version": "4.99.1"'
  # A failed query and a failed parse are both lookup_error, and neither is
  # reported as an empty catalog or as a missing version.
  assert_contains "${evidence}" '{"channel": "stable", "outcome": "lookup_error"}'
  assert_contains "${evidence}" '{"channel": "candidate", "outcome": "lookup_error"}'
  assert_not_contains "${evidence}" '"outcome": "empty_result"'
  assert_not_contains "${evidence}" '"outcome": "no_match"'
  # EC_BUILD is set, but an exact search never applies it, so the recorded
  # filter is the effective one rather than the raw environment value.
  assert_contains "${evidence}" '"ec_build": false'
  assert_evidence_is_clean "${evidence}"
}

test_empty_result_is_distinguished_from_no_match() {
  run_step empty-result \
    OPENSHIFT_VERSION="" \
    CHANNEL_GROUP="nightly,stable" \
    MOCK_NIGHTLY_MODE="empty" \
    MOCK_STABLE_MODE="empty"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "lookup returned no versions"
  assert_valid_json "${evidence}"
  assert_contains "${evidence}" '"mode": "latest"'
  assert_contains "${evidence}" '"requested_version": "none"'
  assert_contains "${evidence}" '{"channel": "nightly", "outcome": "empty_result"}'
  assert_contains "${evidence}" '{"channel": "stable", "outcome": "empty_result"}'
  assert_not_contains "${evidence}" '"outcome": "lookup_error"'
  assert_evidence_is_clean "${evidence}"
}

test_unknown_tokens_are_replaced_not_echoed() {
  run_step unvalidated-input \
    OPENSHIFT_VERSION='4.99.1; rm -rf /tmp/pwned "$(id)"' \
    CHANNEL_GROUP="bogus-group,stable"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "unvalidated version reference"
  assert_valid_json "${evidence}"
  assert_contains "${evidence}" '"requested_version": "invalid"'
  assert_not_contains "${evidence}" 'rm -rf'
  assert_not_contains "${evidence}" '$(id)'
  # An unsupported channel group is reduced to a fixed token rather than copied.
  assert_contains "${evidence}" '"channel_groups": ["other", "stable"]'
  assert_contains "${evidence}" '{"channel": "other", "outcome":'
  assert_not_contains "${evidence}" 'bogus-group'
  assert_evidence_is_clean "${evidence}"
}

test_successful_selection_emits_no_evidence() {
  run_step success \
    OPENSHIFT_VERSION="${CATALOG_VERSION}" \
    CHANNEL_GROUP="stable,candidate"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  # Selection succeeds and the pre-existing post-selection writers still run.
  # Nothing is asserted about the provisioning that follows: the harness stops
  # supplying inputs there, and that boundary is not what this test owns.
  assert_contains "${CASE_DIR}/output.log" "Choosing openshift version ${CATALOG_VERSION}"
  assert_contains "${CASE_DIR}/artifacts/payload-tag" "${CATALOG_VERSION}"
  assert_contains "${CASE_DIR}/shared/payload-tag" "${CATALOG_VERSION}"
  assert_missing "${evidence}" "successful selection"
  # Only the first channel is consulted, exactly as before the change.
  [[ "$(grep -c . "${CASE_DIR}/state/version-queries")" == "2" ]] \
    || fail "expected the pre-existing top-level query plus one channel query"
  # No scratch file is left behind in the step's temporary directory.
  [[ -z "$(find "${CASE_DIR}/state" -maxdepth 1 -name 'tmp.*' -print -quit)" ]] \
    || fail "evidence scratch file was not removed on the success path"
}

test_recovery_on_a_later_channel_emits_no_evidence() {
  run_step mixed-recovery \
    OPENSHIFT_VERSION="${CATALOG_VERSION}" \
    CHANNEL_GROUP="nightly,stable" \
    MOCK_NIGHTLY_MODE="empty"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  # The first channel records an attempt and the second succeeds, so the
  # collected records must be discarded rather than published.
  assert_contains "${CASE_DIR}/output.log" "No versions found in nightly channel"
  assert_contains "${CASE_DIR}/output.log" "Choosing openshift version ${CATALOG_VERSION}"
  assert_missing "${evidence}" "recovery on a later channel"
  [[ -z "$(find "${CASE_DIR}/state" -maxdepth 1 -name 'tmp.*' -print -quit)" ]] \
    || fail "evidence scratch file was not removed after a recovered lookup"
}

test_validated_nightly_reference_is_recorded_verbatim() {
  local nightly="4.21.0-0.nightly-multi-2026-01-02-030405"
  run_step nightly-reference OPENSHIFT_VERSION="${nightly}"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "validated nightly reference"
  assert_valid_json "${evidence}"
  assert_contains "${evidence}" "\"requested_version\": \"${nightly}\""
}

test_nightly_shaped_free_text_is_rejected() {
  # Nightly-shaped but carrying extra free-text segments. The first fixture is
  # short enough to pass the length bound, so only the bounded segment count
  # can reject it; the second is rejected by the length bound.
  local extra_segments="4.21.0-0.nightly-int-host-abc12-2026-01-02-030405"
  run_step nightly-extra-segments OPENSHIFT_VERSION="${extra_segments}"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "nightly reference with extra segments"
  assert_valid_json "${evidence}"
  assert_contains "${evidence}" '"requested_version": "invalid"'
  assert_not_contains "${evidence}" "abc12"

  local overlong="4.21.0-0.nightly-internal-host-abc123-secretish-2026-01-02-030405"
  run_step nightly-overlong OPENSHIFT_VERSION="${overlong}"
  evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "overlong nightly reference"
  assert_valid_json "${evidence}"
  assert_contains "${evidence}" '"requested_version": "invalid"'
  assert_not_contains "${evidence}" "secretish"
}

test_many_channel_groups_are_capped_and_reported() {
  run_step many-channels \
    OPENSHIFT_VERSION="4.99" \
    CHANNEL_GROUP="stable,candidate,nightly,fast,eus,stable,candidate,nightly,fast,eus,stable,candidate"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "twelve channel groups"
  assert_valid_json "${evidence}"
  # Both lists are capped at eight entries, and both report their true length
  # so that the truncation is visible.
  [[ "$(grep -c '"outcome":' "${evidence}")" == "8" ]] || fail "attempts were not capped at eight"
  assert_contains "${evidence}" '"attempts_total": 12'
  assert_contains "${evidence}" '"channel_groups_total": 12'
  [[ "$(grep -o '"stable"\|"candidate"\|"nightly"\|"fast"\|"eus"' "${evidence}" | sed -n '1,8p' | wc -l)" == "8" ]] \
    || fail "channel_groups was not capped at eight entries"
  # fast and eus are real OCM channel groups and must not collapse to "other".
  assert_contains "${evidence}" '"fast"'
  assert_contains "${evidence}" '"eus"'
  assert_not_contains "${evidence}" '"other"'
  # The cap is on the artifact only; the step still consulted every channel.
  [[ "$(grep -c . "${CASE_DIR}/state/version-queries")" == "13" ]] \
    || fail "expected the top-level query plus one query per channel group"
}

test_scratch_file_failure_still_writes_evidence() {
  run_step scratch-failure \
    OPENSHIFT_VERSION="4.99" \
    MOCK_MKTEMP_FAIL="scratch"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "scratch file could not be created"
  # Per-channel outcomes are lost, but the request context still survives as
  # well-formed JSON rather than the step failing or emitting garbage.
  assert_valid_json "${evidence}"
  assert_contains "${evidence}" '"attempts_total": 0'
  assert_contains "${evidence}" '"requested_version": "4.99"'
  assert_not_contains "${evidence}" '"outcome"'
}

test_staging_failure_leaves_no_partial_artifact() {
  run_step staging-failure \
    OPENSHIFT_VERSION="4.99" \
    MOCK_MKTEMP_FAIL="staging"
  assert_status "${RUN_STATUS}" 1 "artifact could not be staged"
  assert_contains "${CASE_DIR}/output.log" "could not stage the artifact in ARTIFACT_DIR"
  assert_missing "${CASE_DIR}/artifacts/${EVIDENCE_NAME}" "failed staging"
  # No half-written staging file is left in ARTIFACT_DIR either.
  [[ -z "$(find "${CASE_DIR}/artifacts" -maxdepth 1 -name ".${EVIDENCE_NAME}.*" -print -quit)" ]] \
    || fail "a staging file was left behind in ARTIFACT_DIR"
}

test_unset_artifact_dir_is_safe() {
  run_step artifact-dir-unset \
    OPENSHIFT_VERSION="4.99" \
    ARTIFACT_DIR=""
  assert_status "${RUN_STATUS}" 1 "unset ARTIFACT_DIR"
  assert_contains "${CASE_DIR}/output.log" "Skipping ${EVIDENCE_NAME}: ARTIFACT_DIR is not set"
  assert_contains "${CASE_DIR}/output.log" "Error: No versions found in any of the specified channel groups"
}

test_artifact_dir_that_is_not_a_directory_is_safe() {
  # Root-proof counterpart to the mode-based case below: a non-directory
  # ARTIFACT_DIR takes the same guard regardless of the UID the suite runs as,
  # so this branch stays covered in images that run the tests as root.
  local case_dir="${TEST_ROOT}/artifact-dir-not-a-dir"
  mkdir -p "${case_dir}"
  printf 'not a directory\n' > "${case_dir}/artifacts"
  run_step artifact-dir-not-a-dir OPENSHIFT_VERSION="4.99"
  assert_status "${RUN_STATUS}" 1 "ARTIFACT_DIR is a regular file"
  assert_contains "${CASE_DIR}/output.log" "ARTIFACT_DIR is not a writable directory"
  [[ "$(cat "${case_dir}/artifacts")" == "not a directory" ]] \
    || fail "the file at ARTIFACT_DIR was modified"
}

test_unwritable_artifact_dir_is_safe() {
  if [[ "$(id -u)" == "0" ]]; then
    # Root bypasses the mode bits, so the mode-based probe proves nothing here.
    # test_artifact_dir_that_is_not_a_directory_is_safe covers the same guard.
    echo "SKIP: unwritable ARTIFACT_DIR case (running as root bypasses the mode)"
    return 0
  fi
  local case_dir="${TEST_ROOT}/artifact-dir-unwritable"
  mkdir -p "${case_dir}/artifacts"
  chmod 0500 "${case_dir}/artifacts"
  run_step artifact-dir-unwritable OPENSHIFT_VERSION="4.99"
  chmod 0700 "${case_dir}/artifacts"
  assert_status "${RUN_STATUS}" 1 "unwritable ARTIFACT_DIR"
  assert_contains "${CASE_DIR}/output.log" "ARTIFACT_DIR is not a writable directory"
  assert_missing "${CASE_DIR}/artifacts/${EVIDENCE_NAME}" "unwritable ARTIFACT_DIR"
}

test_symlinked_evidence_path_is_not_followed() {
  local case_dir="${TEST_ROOT}/artifact-symlink"
  mkdir -p "${case_dir}/artifacts"
  printf 'untouched\n' > "${case_dir}/symlink-target"
  ln -s "${case_dir}/symlink-target" "${case_dir}/artifacts/${EVIDENCE_NAME}"
  run_step artifact-symlink OPENSHIFT_VERSION="4.99"
  assert_status "${RUN_STATUS}" 1 "symlinked evidence path"
  assert_contains "${CASE_DIR}/output.log" "destination is not a regular file"
  [[ "$(cat "${case_dir}/symlink-target")" == "untouched" ]] \
    || fail "evidence was written through a symlink"
}

test_directory_at_evidence_path_is_skipped() {
  local case_dir="${TEST_ROOT}/artifact-directory"
  mkdir -p "${case_dir}/artifacts/${EVIDENCE_NAME}"
  run_step artifact-directory OPENSHIFT_VERSION="4.99"
  assert_status "${RUN_STATUS}" 1 "directory at the evidence path"
  assert_contains "${CASE_DIR}/output.log" "destination is not a regular file"
  [[ -d "${case_dir}/artifacts/${EVIDENCE_NAME}" ]] || fail "the existing directory was replaced"
}

test_existing_evidence_file_is_replaced() {
  local case_dir="${TEST_ROOT}/artifact-existing"
  mkdir -p "${case_dir}/artifacts"
  printf 'STALE_PREVIOUS_CONTENT\n' > "${case_dir}/artifacts/${EVIDENCE_NAME}"
  run_step artifact-existing OPENSHIFT_VERSION="4.99"
  local evidence="${CASE_DIR}/artifacts/${EVIDENCE_NAME}"
  assert_status "${RUN_STATUS}" 1 "existing evidence file"
  assert_valid_json "${evidence}"
  assert_not_contains "${evidence}" "STALE_PREVIOUS_CONTENT"
  assert_contains "${evidence}" '"result": "no_version_selected"'
}

test_pattern_no_match_records_bounded_evidence
test_lookup_and_parse_failures_are_distinguished
test_empty_result_is_distinguished_from_no_match
test_unknown_tokens_are_replaced_not_echoed
test_successful_selection_emits_no_evidence
test_recovery_on_a_later_channel_emits_no_evidence
test_validated_nightly_reference_is_recorded_verbatim
test_nightly_shaped_free_text_is_rejected
test_many_channel_groups_are_capped_and_reported
test_scratch_file_failure_still_writes_evidence
test_staging_failure_leaves_no_partial_artifact
test_unset_artifact_dir_is_safe
test_artifact_dir_that_is_not_a_directory_is_safe
test_unwritable_artifact_dir_is_safe
test_symlinked_evidence_path_is_not_followed
test_directory_at_evidence_path_is_skipped
test_existing_evidence_file_is_replaced

echo "PASS: rosa cluster provision version lookup evidence tests"
