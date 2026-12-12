#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Behavioral tests for the failure-path CloudFormation diagnostics in the
# aws-deprovision-stacks step. Every AWS call is mocked; no cloud account,
# credential or network access is required.
#
# ---------------------------------------------------------------------------
# Hermeticity and the mock boundary
# ---------------------------------------------------------------------------
# These tests run in the CI step-registry shellcheck image, which has bash,
# coreutils, grep, sed, awk and perl but no jq and no Python. They therefore use
# nothing outside that set, and they shadow BOTH `aws` and `jq` on the mock PATH
# so the suite behaves identically with or without a system jq.
#
# What is REAL production code under test:
#   * report_delete_failed_resources' row splitting (IFS=$'\t' read), its field
#     allowlisting (safe_field), its classifier (classify_delete_failure), its
#     status-code extraction, its resource-count bound and its best-effort
#     error handling;
#   * delete_stacks' cleanup order, retry count, exit status and the rule that
#     diagnostics are emitted only after every attempt has failed.
#
# What is EMULATED:
#   * jq's `@tsv` escaping, by tsv_escape_field below. The jq stand-in installed
#     by make_jq_mock is not a general jq: it refuses any invocation that is not
#     byte-for-byte the production one, refuses any stdin that is not byte-for-byte
#     the payload the mocked `aws` produced, and then replays rows this harness
#     precomputed. It cannot silently absorb a change to the production filter.
#
# How that boundary is closed:
#   * test_production_filter_is_pinned asserts the filter the stand-in accepts
#     appears verbatim in the step script, so the two cannot drift.
#   * test_emulated_tsv_matches_real_jq runs every scenario's payload through a
#     real jq with the filter read from the step script and requires the output
#     to be byte-identical to the emulation. Byte-identical jq output means
#     identical downstream behavior, so this closes the boundary rather than
#     sampling it. It runs wherever a real jq exists (developer workspaces today,
#     the CI image if it ever gains jq) and says so loudly when it cannot run.
#     It is an equivalence proof for the emulation only: every leak, bound and
#     classification assertion in this file is made against the real step code
#     and holds with or without it.

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/aws/deprovision/stacks/aws-deprovision-stacks-commands.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT INT TERM

# The exact jq program the step runs. The stand-in accepts nothing else, and
# test_production_filter_is_pinned proves this string is still in the step.
PRODUCTION_JQ_FILTER='.[] | map(. // "" | if . == "" then "-" else . end) | @tsv'

# Mirrors DELETE_FAILED_RESOURCE_LIMIT in the step under test.
RESOURCE_LIMIT=5
# Mirrors DELETE_FAILED_FIELD_MAX_CHARS in the step under test.
FIELD_MAX_CHARS=400

# Sentinel for a JSON null field, which the production filter maps through
# `. // ""` before the empty-field substitution.
JSON_NULL=$'\x01JSON_NULL\x01'

# Dynamic values a status reason can carry. None of them may appear anywhere in the
# step's output, whatever the reason text around them looks like.
SECRET_VPC_ID="vpc-0a1b2c3d4e5f60718"
SECRET_ENI_ID="eni-0f1e2d3c4b5a69788"
SECRET_ACCOUNT="123456789012"
SECRET_REQUEST_ID="0f0e0d0c-0b0a-4908-8706-050403020100"
SECRET_ZONE_ID="Z1D633PJN98FT9"
SECRET_ARN="arn:aws:cloudformation:us-east-1:${SECRET_ACCOUNT}:stack/ci-op-secret-vpc/8bb6a2d0"
SECRET_ALNUM_TOKEN="TESTSENTINELVALUE001"
SECRET_CANONICAL_USER="79a59df900b949e55d96a1e698fbacedfd6e09d98eacf8f8d5218e7cd47ef2be"
SECRET_S3_REQUEST_ID="9Gjjt1m2cjU4OPvX9O98RuvnG41MRbQwertyuiopASDFGHJKLzxcvbnm1234567890"
SECRET_PRIVATE_IP="10.0.129.37"
SECRET_PUBLIC_IP="52.23.188.14"
SECRET_INTERNAL_HOSTNAME="ip-10-0-129-37"
SECRET_IPV6="2600:1f18:63c3:4a00:6e3d:1f5a:9b2c:0d1e"
# The classes a shape-based denylist cannot catch, which is why the step emits an
# allowlist instead. Each is a bare word or dotted name indistinguishable from prose.
SECRET_FQDN="api.customer-cluster.corp.example.com"
SECRET_RECORD_NAME="\\052.apps.acme-prod.devcluster.openshift.com."
SECRET_BUCKET="acme-prod-financial-reports-archive"
SECRET_IAM_ROLE="AcmeProdFinanceReadOnlyAuditor"
SECRET_IAM_PATH="arn:aws:iam::${SECRET_ACCOUNT}:role/acme/prod/FinanceAuditor"
SECRET_IAM_BARE_PATH="role/acme-prod/FinanceAuditor"
SECRET_ASSUMED_ROLE="assumed-role/AcmeProdAdmin/jdoe@customer.example.com"
SECRET_KMS_ALIAS="alias/acme-prod-financials-cmk"
# Pure alphanumeric secrets. These are the dangerous shape: they satisfy the
# logicalResourceId pattern, so only correct row splitting keeps them out.
SECRET_ALNUM_VALUES=(
  "${SECRET_ACCOUNT}"
  "${SECRET_ZONE_ID}"
  "${SECRET_ALNUM_TOKEN}"
  "${SECRET_CANONICAL_USER}"
  "${SECRET_IAM_ROLE}"
)

# Every classification literal the step is allowed to emit.
ALLOWED_REASON_CLASSES=(
  dependency-violation resource-not-empty resource-in-use access-denied
  resource-not-found delete-conflict throttling timeout invalid-request
  internal-error details-omitted
)

CASE_SEQUENCE=0

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

dump() {
  echo "--- captured output (${1}) ---" >&2
  sed -n '1,200p' "${1}" >&2
  echo "--- end captured output ---" >&2
}

assert_contains() {
  local file="$1" expected="$2"
  if ! grep -Fq -- "${expected}" "${file}"; then
    dump "${file}"
    fail "expected '${expected}' in ${file}"
  fi
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  if grep -Fq -- "${unexpected}" "${file}"; then
    dump "${file}"
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_occurrences() {
  local file="$1" pattern="$2" expected="$3"
  local actual
  actual=$(grep -Fo -- "${pattern}" "${file}" | wc -l | tr -d '[:space:]' || true)
  if [[ "${actual}" != "${expected}" ]]; then
    dump "${file}"
    fail "expected ${expected} occurrences of '${pattern}' in ${file}, got ${actual}"
  fi
}

assert_status() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected exit status ${expected}, got ${actual}"
}

assert_file_lines() {
  local file="$1" expected="$2" description="$3"
  local actual=0
  [[ ! -f "${file}" ]] || actual=$(wc -l < "${file}" | tr -d '[:space:]')
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected ${expected}, got ${actual}"
}

# Byte-exact file comparison. The CI image has neither cmp nor diff, so this
# compares octal dumps, which od renders identically for identical bytes.
files_are_identical() {
  local left right
  left=$(od -An -v -tx1 < "$1")
  right=$(od -An -v -tx1 < "$2")
  [[ "${left}" == "${right}" ]]
}

# ---------------------------------------------------------------------------
# Fixture encoding
#
# Both encoders below are serializers over field values this harness owns. There
# is deliberately no JSON or TSV *parser* anywhere in this file: a hand-written
# parser would be a second place for the escaping bugs these tests exist to
# catch, and the only parser that matters is the step's own tab splitting, which
# runs for real.
# ---------------------------------------------------------------------------

# Serialize one field as a JSON value. The null sentinel becomes a bare null so
# the production filter's `. // ""` is exercised with a real JSON null. Any byte
# this cannot encode is rejected rather than emitted subtly wrong, so a future
# fixture cannot quietly produce a payload that differs from what the test
# intends.
json_value() {
  local value="$1"
  if [[ "${value}" == "${JSON_NULL}" ]]; then
    printf 'null'
    return 0
  fi
  if [[ "${value}" == *[$'\x01'-$'\x08'$'\x0b'$'\x0c'$'\x0e'-$'\x1f'$'\x7f']* ]]; then
    fail "fixture value contains a control byte the JSON serializer does not encode"
  fi
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\t'/\\t}"
  value="${value//$'\n'/\\n}"
  value="${value//$'\r'/\\r}"
  printf '"%s"' "${value}"
}

# Escape one field exactly as jq's @tsv does: backslash, tab, line feed and
# carriage return become \\, \t, \n and \r, and nothing else is altered.
tsv_escape_field() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//$'\t'/\\t}"
  value="${value//$'\n'/\\n}"
  value="${value//$'\r'/\\r}"
  printf '%s' "${value}"
}

# The value the filter feeds to @tsv: `. // ""` turns null into the empty string,
# and the empty string then becomes "-". It writes to TSV_SOURCE rather than
# stdout so a value ending in a newline survives, which command substitution
# would not allow.
TSV_SOURCE=""
tsv_source_value() {
  local value="$1"
  [[ "${value}" != "${JSON_NULL}" ]] || value=""
  [[ -n "${value}" ]] || value="-"
  TSV_SOURCE="${value}"
}

# Apply the production filter's per-field transform and then escape the result.
tsv_field_value() {
  tsv_source_value "$1"
  tsv_escape_field "${TSV_SOURCE}"
}

# The inverse of tsv_escape_field, used only to assert that the escaping
# round-trips. An assertion-only inverse is safe where a second parser would not
# be: if the inverse is itself wrong the round-trip fails, so it cannot make a
# broken escaper look correct. It writes to UNESCAPED rather than stdout because
# command substitution would strip a trailing newline, which is exactly one of
# the bytes under test.
UNESCAPED=""
tsv_unescape_field() {
  local value="$1"
  # The placeholder stands in for an escaped backslash while the other
  # sequences are decoded, so a decoded byte can never be re-read as an escape.
  [[ "${value}" != *$'\x01'* ]] \
    || fail "the @tsv emulation emitted the byte reserved as the unescape placeholder"
  value="${value//\\\\/$'\x01'}"
  value="${value//\\t/$'\t'}"
  value="${value//\\n/$'\n'}"
  value="${value//\\r/$'\r'}"
  [[ "${value}" != *\\* ]] \
    || fail "the @tsv emulation produced an invalid escape sequence"
  UNESCAPED="${value//$'\x01'/\\}"
}

# ---------------------------------------------------------------------------
# Scenario fixtures
# ---------------------------------------------------------------------------

# Rows are held in parallel arrays because a packed representation would need a
# delimiter, and the reasons under test deliberately contain every delimiter.
ROW_LOGICAL=()
ROW_TYPE=()
ROW_STATUS=()
ROW_REASON=()

add_row() {
  ROW_LOGICAL+=("$1")
  ROW_TYPE+=("$2")
  ROW_STATUS+=("$3")
  ROW_REASON+=("$4")
}

# Every alternative spelling classify_delete_failure accepts, as
# "<logicalId>|<reason>|<expected class>". Each reason is written so that no
# branch earlier than the intended one matches, which is what makes the table a
# test of the classifier's branch order and not just of its output vocabulary.
#
# This is misclassification coverage, not leak coverage. Every branch can only
# printf a literal from the closed set, and assert_emitted_vocabulary_is_closed
# runs on the output of every scenario in this file, so an untested or
# mis-ordered spelling can report the wrong class but can never emit any part of
# its input.
CLASSIFIER_ALTERNATIVES=(
  'DepPhrase|the vpc has dependencies and cannot be deleted|dependency-violation'
  'DepWord|DependencyViolation was returned|dependency-violation'
  'DepObjects|the resource has dependent objects|dependency-violation'
  'EmptyPhrase|the bucket is not empty|resource-not-empty'
  'EmptyWord|BucketNotEmpty was returned|resource-not-empty'
  'MustBeEmpty|the target must be empty before it can be removed|resource-not-empty'
  'ContainsObjects|the target still contains objects|resource-not-empty'
  'AuthPhrase|the user is not authorized to perform this action|access-denied'
  'AuthWord|AccessDenied while removing the resource|access-denied'
  'AuthOperation|UnauthorizedOperation while removing the resource|access-denied'
  'AuthDeny|blocked by an explicit deny in a policy|access-denied'
  'AuthNone|the caller has no permission for this action|access-denied'
  'MissingZone|no hosted zone found with that identifier|resource-not-found'
  'MissingExist|the target does not exist|resource-not-found'
  'MissingWord|NoSuchEntity NotFound|resource-not-found'
  'MissingFound|the target cannot be found|resource-not-found'
  'UsedPhrase|the subnet is in use|resource-in-use'
  'UsedWord|ResourceInUseException was returned|resource-in-use'
  'UsedCurrently|address currently in use by another resource|resource-in-use'
  'UsedBeing|the subnet is being used by another resource|resource-in-use'
  'ConflictWord|DeleteConflict: cannot remove|delete-conflict'
  'ConflictDetach|cannot delete entity, must detach all policies first|delete-conflict'
  'ConflictDetached|the policy must be detached first|delete-conflict'
  'ConflictPhrase|a delete conflict was reported|delete-conflict'
  'ThrottleWord|the request was throttled|throttling'
  'ThrottleRate|Rate exceeded for this operation|throttling'
  'ThrottleMany|too many requests for this operation|throttling'
  'TimeoutPhrase|the request timed out while waiting|timeout'
  'TimeoutWord|connection timeout while removing the resource|timeout'
  'TimeoutMax|the operation exceeded the maximum allowed duration|timeout'
  'InvalidWord|ValidationError was returned|invalid-request'
  'InvalidParamWord|InvalidParameterValue was returned|invalid-request'
  'InvalidParamPhrase|an invalid parameter was supplied|invalid-request'
  'InvalidIs|the argument is invalid|invalid-request'
  'InternalPhrase|we encountered an internal error, please try again|internal-error'
  'InternalWord|InternalFailure was returned|internal-error'
  'InternalUnavailable|service unavailable, retry later|internal-error'
)

# Batch of CLASSIFIER_ALTERNATIVES entries the classifier_alternatives scenario
# should materialize, set by run_classifier_batch.
CLASSIFIER_BATCH=()

# Populates the ROW_* arrays for a scenario.
define_rows() {
  local scenario="$1"
  local reason_vpc reason_zone reason_eni index entry fields

  ROW_LOGICAL=()
  ROW_TYPE=()
  ROW_STATUS=()
  ROW_REASON=()

  reason_vpc="The vpc '${SECRET_VPC_ID}' has dependencies and cannot be deleted. (Service: Ec2, Status Code: 400, Request ID: ${SECRET_REQUEST_ID})"
  reason_zone="No hosted zone found with ID: ${SECRET_ZONE_ID} (Service: Route53, Status Code: 404)"
  reason_eni="User ${SECRET_ACCOUNT} is not authorized to detach ${SECRET_ENI_ID} on ${SECRET_ARN}"

  case "${scenario}" in
    field_length_boundary)
      add_row "$(printf "%0${FIELD_MAX_CHARS}d" 0 | tr '0' 'L')" 'AWS::EC2::VPC' 'DELETE_FAILED' "${reason_vpc}"
      add_row "$(printf "%0$(( FIELD_MAX_CHARS + 1 ))d" 0 | tr '0' 'M')" 'AWS::EC2::VPC' 'DELETE_FAILED' "${reason_vpc}"
      ;;
    field_shape_rejected)
      # Non-empty but wrongly shaped fields must be replaced wholesale, not
      # truncated and not passed through. The first row's logical ID is itself a
      # value that must never be emitted.
      add_row "${SECRET_VPC_ID}" 'AWS::EC2::VPC' 'DELETE_FAILED' "${reason_vpc}"
      add_row 'My VPC' 'AWS::EC2::VPC' 'DELETE_FAILED' "${reason_vpc}"
      add_row 'Zone' 'aws::ec2::vpc' 'DELETE_FAILED' "${reason_vpc}"
      add_row 'Deep' 'AWS::EC2::VPC::Extra' 'DELETE_FAILED' "${reason_vpc}"
      add_row 'Status' 'AWS::EC2::VPC' 'delete_failed' "${reason_vpc}"
      ;;
    field_shape_accepted)
      # The resource-type pattern's Custom:: alternative and its optional third
      # segment, neither of which any other scenario reaches.
      add_row 'Two' 'Custom::MyResource' 'DELETE_FAILED' "${reason_vpc}"
      add_row 'Three' 'Custom::Group::MyResource' 'DELETE_FAILED' "${reason_vpc}"
      add_row 'Aws' 'AWS::EC2::VPC' 'UPDATE_ROLLBACK_FAILED' "${reason_vpc}"
      ;;
    dynamic_values)
      # Every class of dynamic value a reason can carry, including the ones no
      # shape-based rule can recognize, inside reasons that DO classify. The
      # classification must survive while none of the values are emitted.
      add_row 'Record' 'AWS::Route53::RecordSet' 'DELETE_FAILED' \
        "The record ${SECRET_RECORD_NAME} for ${SECRET_FQDN} is in use by ${SECRET_ZONE_ID} (Service: Route53, Status Code: 400)"
      add_row 'Bucket' 'AWS::S3::Bucket' 'DELETE_FAILED' \
        "The bucket ${SECRET_BUCKET} is not empty; owner ${SECRET_CANONICAL_USER} key ${SECRET_ALNUM_TOKEN} (Request ID: ${SECRET_REQUEST_ID}; Extended: ${SECRET_S3_REQUEST_ID})"
      add_row 'Role' 'AWS::IAM::Role' 'DELETE_FAILED' \
        "User ${SECRET_IAM_PATH} with ${SECRET_IAM_BARE_PATH} and ${SECRET_ASSUMED_ROLE} is not authorized; role ${SECRET_IAM_ROLE} key ${SECRET_KMS_ALIAS}"
      add_row 'Interface' 'AWS::EC2::NetworkInterface' 'DELETE_FAILED' \
        "Interface ${SECRET_ENI_ID} on host ${SECRET_INTERNAL_HOSTNAME} (${SECRET_PRIVATE_IP} / ${SECRET_PUBLIC_IP} / ${SECRET_IPV6}) has dependencies and cannot be deleted"
      add_row 'Vpc' 'AWS::EC2::VPC' 'DELETE_FAILED' "${reason_vpc}"
      ;;
    unrecognized_reason)
      # A reason matching no classification must fall back to the fixed
      # placeholder and must not pass any of its own text through.
      add_row 'Mystery' 'AWS::EC2::Subnet' 'DELETE_FAILED' \
        "Brand new failure mode nobody has catalogued yet for ${SECRET_BUCKET} on ${SECRET_FQDN} owned by ${SECRET_IAM_ROLE}"
      ;;
    classification_matrix)
      add_row 'Vpc' 'AWS::EC2::VPC' 'DELETE_FAILED' 'The vpc has dependencies and cannot be deleted. (Service: Ec2, Status Code: 400)'
      add_row 'Bucket' 'AWS::S3::Bucket' 'DELETE_FAILED' 'The bucket you tried to delete is not empty (Service: Amazon S3; Status Code: 409)'
      add_row 'Zone' 'AWS::Route53::HostedZone' 'DELETE_FAILED' 'No hosted zone found with ID (Service: Route53, Status Code: 404)'
      add_row 'Policy' 'AWS::IAM::Role' 'DELETE_FAILED' 'Cannot delete entity, must detach all policies first. (Status Code: 409)'
      add_row 'Gateway' 'AWS::EC2::NatGateway' 'DELETE_FAILED' 'Rate exceeded (Service: AmazonEC2; Status Code: 503)'
      ;;
    classification_matrix_two)
      # The classes the first matrix does not reach, paired with status codes.
      add_row 'Waiter' 'AWS::EC2::Subnet' 'DELETE_FAILED' 'The request timed out while waiting for the resource'
      add_row 'Param' 'AWS::EC2::Subnet' 'DELETE_FAILED' 'ValidationError: the parameter is invalid (Status Code: 400)'
      add_row 'Broken' 'AWS::EC2::Subnet' 'DELETE_FAILED' 'We encountered an internal error. Please try again. (Status Code: 500)'
      add_row 'Dep' 'AWS::EC2::Subnet' 'DELETE_FAILED' 'DependencyViolation: the resource has dependent objects'
      add_row 'Busy' 'AWS::EC2::Subnet' 'DELETE_FAILED' 'ResourceInUseException: the resource is still attached'
      ;;
    classifier_alternatives)
      (( ${#CLASSIFIER_BATCH[@]} > 0 )) \
        || fail "the classifier_alternatives scenario needs a non-empty CLASSIFIER_BATCH"
      for entry in "${CLASSIFIER_BATCH[@]}"; do
        IFS='|' read -r -a fields <<< "${entry}"
        add_row "${fields[0]}" 'AWS::EC2::Subnet' 'DELETE_FAILED' "${fields[1]}"
      done
      ;;
    status_code_edges)
      # Lower case and no space after the colon must still be recognised.
      add_row 'Lower' 'AWS::EC2::Subnet' 'DELETE_FAILED' 'the bucket is not empty (service: s3; status code:409)'
      # A longer digit run is not a status code; its prefix must not be reported.
      add_row 'Long' 'AWS::EC2::Subnet' 'DELETE_FAILED' "is not empty, Status Code: ${SECRET_ACCOUNT}"
      # Extra spaces are tolerated.
      add_row 'Spaced' 'AWS::EC2::Subnet' 'DELETE_FAILED' 'is not empty, Status Code:   503'
      ;;
    forged_record)
      # One real resource whose reason embeds newlines and tabs shaped exactly like
      # another record, including a pure alphanumeric account number in the leading
      # column. Correct row splitting is the only thing keeping it out of the log.
      add_row 'VPC' 'AWS::EC2::VPC' 'DELETE_FAILED' \
        "$(printf 'is in use here\n%s\tAWS::IAM::Role\tDELETE_FAILED\tnested\n%s\tAWS::IAM::Role\tDELETE_FAILED\tnested' \
          "${SECRET_ACCOUNT}" "${SECRET_ALNUM_TOKEN}")"
      ;;
    forged_leading_tab)
      # A reason beginning with a newline and a tab, which would shift columns if
      # adjacent delimiters were ever collapsed.
      add_row 'VPC' 'AWS::EC2::VPC' 'DELETE_FAILED' \
        "$(printf 'is in use\n\t%s\tDELETE_FAILED\tx' "${SECRET_CANONICAL_USER}")"
      ;;
    forged_backslash)
      # A reason whose own backslashes could re-create an escape sequence if the
      # escaping were applied in the wrong order.
      add_row 'VPC' 'AWS::EC2::VPC' 'DELETE_FAILED' \
        "$(printf 'is in use \\t%s\\n%s\tAWS::IAM::Role\tDELETE_FAILED\tnested' \
          "${SECRET_ACCOUNT}" "${SECRET_ALNUM_TOKEN}")"
      ;;
    empty_fields)
      # Empty leading fields must not shift the later columns.
      add_row '' '' 'DELETE_FAILED' 'has dependencies and cannot be deleted (Status Code: 400)'
      ;;
    null_fields)
      # The API omits ResourceStatusReason entirely for some resources, so the
      # filter's `. // ""` has to turn JSON null into the same placeholder.
      add_row "${JSON_NULL}" "${JSON_NULL}" 'DELETE_FAILED' "${JSON_NULL}"
      ;;
    whitespace_reason)
      # Tabs, a carriage return and leading and trailing spaces, so every byte
      # @tsv escapes appears in at least one fixture.
      add_row 'VPC' 'AWS::EC2::VPC' 'DELETE_FAILED' "$(printf '   spaced\treason\rwith\ttabs   ')"
      ;;
    multiline_reason)
      add_row 'VPC' 'AWS::EC2::VPC' 'DELETE_FAILED' \
        "$(printf 'first line of the reason\nsecond line is in use by %s' "${SECRET_VPC_ID}")"
      ;;
    count_at_limit)
      for index in $(seq 1 "${RESOURCE_LIMIT}"); do
        add_row "Subnet${index}" 'AWS::EC2::Subnet' 'DELETE_FAILED' \
          "subnet ${index} has dependencies and cannot be deleted"
      done
      ;;
    count_over_limit)
      for index in $(seq 1 $(( RESOURCE_LIMIT + 1 ))); do
        add_row "Subnet${index}" 'AWS::EC2::Subnet' 'DELETE_FAILED' \
          "subnet ${index} has dependencies and cannot be deleted"
      done
      ;;
    many_resources)
      for index in $(seq 1 $(( RESOURCE_LIMIT + 2 ))); do
        add_row "Subnet${index}" 'AWS::EC2::Subnet' 'DELETE_FAILED' \
          "subnet ${index} has dependencies and cannot be deleted"
      done
      ;;
    *)
      add_row 'VPC' 'AWS::EC2::VPC' 'DELETE_FAILED' "${reason_vpc}"
      add_row 'InternalAppsRecord' 'AWS::Route53::RecordSet' 'DELETE_FAILED' "${reason_zone}"
      add_row 'NetworkInterface' 'AWS::EC2::NetworkInterface' 'DELETE_FAILED' "${reason_eni}"
      ;;
  esac
}

# Self-check on the emulated rows. @tsv renders each array as exactly one line
# with exactly one tab between fields, and the escaping must round-trip, so this
# asserts the row count, the delimiter count and that unescaping every field
# reproduces the fixture value it came from.
#
# This runs everywhere, including in the CI image where the real-jq comparison
# cannot, so a broken emulation fails the suite rather than silently feeding the
# step malformed rows. The round-trip is what catches a backslash-escaping or
# escaping-order mistake, which the line and tab counts alone cannot see; an
# unescaped newline forges a whole extra record and an unescaped tab shifts
# fields, and both show up in the counts.
assert_emulated_rows_are_well_formed() {
  local rows_file="$1" line tabs expected index=0 field
  local -a got
  while IFS= read -r line; do
    tabs="${line//[^$'\t']/}"
    [[ "${#tabs}" -eq 3 ]] \
      || fail "the @tsv emulation produced a row with ${#tabs} tabs instead of 3"
    # A raw carriage return survives the round-trip below, because neither the
    # escaper nor its inverse touches it, so it needs its own check.
    [[ "${line}" != *$'\r'* ]] \
      || fail "the @tsv emulation left a raw carriage return in a row"
    [[ "${index}" -lt "${#ROW_LOGICAL[@]}" ]] \
      || fail "the @tsv emulation produced more rows than the fixture has resources"

    # No emitted field is ever empty, because the filter substitutes "-", so the
    # collapsing IFS-whitespace behaviour of tab cannot lose a field here.
    IFS=$'\t' read -r -a got <<< "${line}"
    [[ "${#got[@]}" -eq 4 ]] \
      || fail "the @tsv emulation produced ${#got[@]} fields instead of 4"

    for field in 0 1 2 3; do
      case "${field}" in
        0) tsv_source_value "${ROW_LOGICAL[${index}]}" ;;
        1) tsv_source_value "${ROW_TYPE[${index}]}" ;;
        2) tsv_source_value "${ROW_STATUS[${index}]}" ;;
        *) tsv_source_value "${ROW_REASON[${index}]}" ;;
      esac
      expected="${TSV_SOURCE}"
      tsv_unescape_field "${got[${field}]}"
      [[ "${UNESCAPED}" == "${expected}" ]] \
        || fail "the @tsv emulation does not round-trip field ${field} of row ${index}"
    done
    index=$(( index + 1 ))
  done < "${rows_file}"

  [[ "${index}" -eq "${#ROW_LOGICAL[@]}" ]] \
    || fail "the @tsv emulation produced ${index} rows for ${#ROW_LOGICAL[@]} resources"
}

# Writes, for one scenario:
#   <state>/failed-resources.json  the bytes the mocked `aws` prints
#   <state>/jq-stdin               the bytes the step must hand to jq, which is
#                                  the above with the trailing newline that
#                                  command substitution strips removed
#   <state>/jq-stdout              what jq must print for that input
#   <state>/jq-exit                the status jq exits with. A valid payload is
#                                  pinned to 0; a malformed one only has to be
#                                  rejected, so the value is some nonzero status
#                                  and the conformance check compares only
#                                  zero against nonzero for it.
build_payload() {
  local state="$1" scenario="$2"
  local payload='' row index field

  case "${scenario}" in
    diag_empty)
      # The query matched nothing. jq prints nothing and succeeds.
      payload='[]'
      : > "${state}/jq-stdout"
      printf '0' > "${state}/jq-exit"
      ;;
    diag_malformed)
      # The CLI emitted something unparseable. Real jq prints nothing and fails,
      # but which nonzero status it reports is version-specific: jq 1.6 exits 4
      # (src/main.c sets ret = 4 on a parse error) and jq 1.8 exits 5. The step
      # only tests success or failure, so the stand-in replays a nonzero status
      # and the conformance check below requires nonzero rather than this value.
      payload='not json at all'
      : > "${state}/jq-stdout"
      printf '5' > "${state}/jq-exit"
      ;;
    *)
      define_rows "${scenario}"
      : > "${state}/jq-stdout"
      payload='['
      for index in "${!ROW_LOGICAL[@]}"; do
        [[ "${index}" -eq 0 ]] || payload+=','
        payload+='['
        payload+="$(json_value "${ROW_LOGICAL[${index}]}"),"
        payload+="$(json_value "${ROW_TYPE[${index}]}"),"
        payload+="$(json_value "${ROW_STATUS[${index}]}"),"
        payload+="$(json_value "${ROW_REASON[${index}]}")"
        payload+=']'

        row=''
        for field in "${ROW_LOGICAL[${index}]}" "${ROW_TYPE[${index}]}" \
          "${ROW_STATUS[${index}]}" "${ROW_REASON[${index}]}"; do
          [[ -z "${row}" ]] || row+=$'\t'
          row+="$(tsv_field_value "${field}")"
        done
        printf '%s\n' "${row}" >> "${state}/jq-stdout"
      done
      payload+=']'
      printf '0' > "${state}/jq-exit"
      assert_emulated_rows_are_well_formed "${state}/jq-stdout"
      ;;
  esac

  printf '%s\n' "${payload}" > "${state}/failed-resources.json"
  printf '%s' "${payload}" > "${state}/jq-stdin"
}

make_aws_mock() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"
  cat > "${mock_dir}/aws" <<'EOF'
#!/bin/bash
# Minimal `aws` stand-in: records every invocation and answers the read-only
# CloudFormation calls the step makes. Mutating calls are no-ops.
state="${MOCK_STATE_DIR}"
scenario="${MOCK_SCENARIO:-}"
printf '%s\n' "$*" >> "${state}/aws-calls"

service="${3:-}"
action="${4:-}"

bump() {
  local counter="${state}/$1"
  local value=1
  [[ ! -f "${counter}" ]] || value=$(( $(cat "${counter}") + 1 ))
  printf '%s' "${value}" > "${counter}"
  printf '%s' "${value}"
}

case "${service}/${action}" in
  cloudformation/delete-stack)
    printf 'delete-stack\n' >> "${state}/delete-stack-calls"
    if [[ "$*" == *--retain-resources* ]]; then
      printf 'retain\n' >> "${state}/retain-calls"
    fi
    ;;
  cloudformation/wait)
    printf 'wait\n' >> "${state}/wait-calls"
    ;;
  cloudformation/describe-stacks)
    attempt=$(bump describe-stacks-count)
    case "${scenario}" in
      success)
        printf 'DELETE_COMPLETE\n'
        ;;
      recovers_on_retry)
        if [[ "${attempt}" == "1" ]]; then
          printf 'DELETE_FAILED\n'
        else
          printf 'DELETE_COMPLETE\n'
        fi
        ;;
      *)
        printf 'DELETE_FAILED\n'
        ;;
    esac
    ;;
  cloudformation/list-stack-resources)
    # The apps-DNS probe is a pre-existing --output text query for one field.
    if [[ "$*" == *InternalAppsRecord* ]]; then
      printf '%s\n' "${MOCK_APPS_DNS_REASON:-None}"
      exit 0
    fi
    printf 'list-stack-resources\n' >> "${state}/diagnostic-calls"
    if [[ "${scenario}" == "diag_api_error" ]]; then
      echo "An error occurred (Throttling) when calling the ListStackResources operation" >&2
      exit 254
    fi
    cat "${state}/failed-resources.json"
    ;;
  cloudformation/describe-stack-resources)
    # Only the cleanup_vpc scenario reports a VPC, so the other scenarios keep
    # the pre-existing cleanup quiet.
    if [[ "${scenario}" == "cleanup_vpc_runs" ]]; then
      printf '%s\n' "${MOCK_VPC_ID}"
    fi
    ;;
  ec2/*)
    : # every EC2 cleanup call is a no-op in these tests
    ;;
esac
exit 0
EOF
  chmod +x "${mock_dir}/aws"
}

# Installs the strictly validating `jq` stand-in described at the top of this
# file. It is deliberately not a jq: it accepts exactly one program, verifies
# that the step handed it the mocked API payload unchanged, and then replays
# rows this harness precomputed. Anything else is recorded as a shim violation
# that run_step turns into a test failure, which matters because the step runs
# jq with stderr redirected to /dev/null.
make_jq_mock() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"
  cat > "${mock_dir}/jq" <<'EOF'
#!/bin/bash
state="${MOCK_STATE_DIR}"

violation() {
  printf '%s\n' "$1" >> "${state}/jq-shim-violations"
  exit 90
}

if [[ "$#" -ne 2 || "$1" != "-r" || "$2" != "${MOCK_JQ_FILTER}" ]]; then
  violation "jq invoked with an unexpected program or arguments: $*"
fi

cat > "${state}/jq-actual-stdin"
actual=$(od -An -v -tx1 < "${state}/jq-actual-stdin")
expected=$(od -An -v -tx1 < "${state}/jq-stdin")
if [[ "${actual}" != "${expected}" ]]; then
  violation "jq stdin differed from the payload the mocked aws produced"
fi

cat "${state}/jq-stdout"
exit "$(cat "${state}/jq-exit")"
EOF
  chmod +x "${mock_dir}/jq"
}

# Runs the step script against the mocks and returns its exit status in STATUS.
run_step() {
  local scenario="$1" stack_name="${2:-ci-op-test-vpc}" apps_dns_reason="${3:-None}"
  CASE_SEQUENCE=$(( CASE_SEQUENCE + 1 ))
  CASE_DIR="${TEST_ROOT}/${CASE_SEQUENCE}-${scenario}"
  mkdir -p "${CASE_DIR}/state" "${CASE_DIR}/shared" "${CASE_DIR}/profile" "${CASE_DIR}/bin"
  make_aws_mock "${CASE_DIR}/bin"
  make_jq_mock "${CASE_DIR}/bin"
  build_payload "${CASE_DIR}/state" "${scenario}"
  printf '%s\n' "${stack_name}" > "${CASE_DIR}/shared/to_be_removed_cf_stack_list"
  : > "${CASE_DIR}/profile/.awscred"

  OUTPUT="${CASE_DIR}/output.log"
  STATE="${CASE_DIR}/state"
  STATUS=0
  # rc is unset too: the step ends in `exit ${rc:-0}`, so an inherited rc would
  # decide the exit status and make these assertions depend on the caller.
  env -u CLUSTER_TYPE -u rc \
    PATH="${CASE_DIR}/bin:${PATH}" \
    REGION=us-east-1 \
    LEASED_RESOURCE=us-east-1 \
    SHARED_DIR="${CASE_DIR}/shared" \
    CLUSTER_PROFILE_DIR="${CASE_DIR}/profile" \
    MOCK_SCENARIO="${scenario}" \
    MOCK_STATE_DIR="${CASE_DIR}/state" \
    MOCK_APPS_DNS_REASON="${apps_dns_reason}" \
    MOCK_VPC_ID="${SECRET_VPC_ID}" \
    MOCK_JQ_FILTER="${PRODUCTION_JQ_FILTER}" \
    bash "${COMMAND_SCRIPT}" < /dev/null > "${OUTPUT}" 2>&1 || STATUS=$?

  DIAGNOSTIC_OUTPUT="${CASE_DIR}/diagnostics.log"
  grep -E '^(DELETE_FAILED |No DELETE_FAILED |  logicalResourceId=|  \.\.\. )' "${OUTPUT}" \
    > "${DIAGNOSTIC_OUTPUT}" || true

  # The step hides jq's stderr, so a rejected invocation would otherwise look
  # like an ordinary "query unreadable" result instead of a broken test.
  if [[ -f "${STATE}/jq-shim-violations" ]]; then
    dump "${STATE}/jq-shim-violations"
    fail "the jq stand-in rejected the step's invocation in scenario ${scenario}"
  fi

  # Applied to every scenario, so the emitted vocabulary is pinned everywhere and
  # not just where a test happens to look at it.
  assert_emitted_vocabulary_is_closed "${OUTPUT}"
}

# Whatever the input, every emitted diagnostic line must match the closed shape
# end to end: each field is either a fixed placeholder, a literal from the closed
# set, a three digit status code, or a value matching the strict pattern its
# column allows. Asserting the whole line rather than each field separately is
# what makes this total, because a leaked value containing a space would
# otherwise only be compared up to its first space.
#
# run_step applies this to every scenario, so all thirty of them are leak tests
# for all five emitted fields, not only the ones whose assertions look at them.
assert_diagnostic_lines_match_the_closed_shape() {
  local file="$1" classes offenders
  classes=$(printf '%s|' "${ALLOWED_REASON_CLASSES[@]}")
  classes="${classes%|}"

  offenders=$(grep '^  logicalResourceId=' "${file}" \
    | grep -cvE "^  logicalResourceId=(omitted|[A-Za-z0-9]+)\
 resourceType=(omitted|(AWS|Custom)::[A-Za-z0-9]+(::[A-Za-z0-9]+)?)\
 resourceStatus=(omitted|[A-Z][A-Z_]*)\
 reasonClass=(${classes})\
 httpStatusCode=([0-9][0-9][0-9]|none)$" || true)

  if [[ "${offenders}" != "0" ]]; then
    dump "${file}"
    fail "${offenders} diagnostic line(s) do not match the closed output shape"
  fi
}

# Whatever the input, reasonClass must be one of the closed set and httpStatusCode
# must be three digits or "none". This also covers any such token that appears
# outside a well-formed diagnostic line.
assert_emitted_vocabulary_is_closed() {
  local file="$1" value allowed class
  assert_diagnostic_lines_match_the_closed_shape "${file}"
  while read -r value; do
    allowed=no
    for class in "${ALLOWED_REASON_CLASSES[@]}"; do
      [[ "${value}" != "${class}" ]] || allowed=yes
    done
    [[ "${allowed}" == yes ]] || { dump "${file}"; fail "reasonClass outside the closed set: '${value}'"; }
  done < <(grep -o 'reasonClass=[^ ]*' "${file}" | cut -d= -f2)

  while read -r value; do
    [[ "${value}" == "none" || "${value}" =~ ^[0-9][0-9][0-9]$ ]] \
      || { dump "${file}"; fail "httpStatusCode is not three digits or none: '${value}'"; }
  done < <(grep -o 'httpStatusCode=[^ ]*' "${file}" | cut -d= -f2)
}

# Every dynamic value, including the ones no shape-based rule could recognize.
# Applied to the step's whole output, not just the diagnostic lines, so a leak on
# any line is caught.
assert_no_dynamic_values() {
  local file="$1" name value
  for name in SECRET_VPC_ID SECRET_ENI_ID SECRET_ACCOUNT SECRET_REQUEST_ID \
    SECRET_ZONE_ID SECRET_ARN SECRET_ALNUM_TOKEN SECRET_CANONICAL_USER \
    SECRET_S3_REQUEST_ID SECRET_PRIVATE_IP SECRET_PUBLIC_IP \
    SECRET_INTERNAL_HOSTNAME SECRET_IPV6 SECRET_FQDN SECRET_RECORD_NAME \
    SECRET_BUCKET SECRET_IAM_ROLE SECRET_IAM_PATH SECRET_IAM_BARE_PATH \
    SECRET_ASSUMED_ROLE SECRET_KMS_ALIAS; do
    value="${!name}"
    assert_not_contains "${file}" "${value}"
  done
  # Nothing resembling an ARN, a dotted hostname or an IAM path may survive at all.
  if grep -Eq 'arn:|[A-Za-z0-9-]+\.[A-Za-z0-9-]+\.[A-Za-z]|role/' "${file}"; then
    dump "${file}"
    fail "output contains an ARN, hostname or IAM path shape"
  fi
}

# Counts every mocked AWS invocation as "<service> <action>" so a test can pin
# the exact API surface a scenario exercises.
assert_aws_call_profile() {
  local state="$1"
  shift
  local expected actual
  expected=$(printf '%s\n' "$@" | sort)
  actual=$(awk '{ print $3, $4 }' "${state}/aws-calls" | sort | uniq -c \
    | awk '{ print $2, $3, $1 }' | sort)
  if [[ "${actual}" != "${expected}" ]]; then
    echo "--- expected AWS calls ---" >&2
    printf '%s\n' "${expected}" >&2
    echo "--- actual AWS calls ---" >&2
    printf '%s\n' "${actual}" >&2
    fail "unexpected AWS call profile"
  fi
}

assert_no_diagnostics() {
  local description="$1"
  assert_not_contains "${OUTPUT}" "DELETE_FAILED resources for stack"
  assert_not_contains "${OUTPUT}" "DELETE_FAILED diagnostics unavailable"
  assert_not_contains "${OUTPUT}" "No DELETE_FAILED resources reported"
  assert_not_contains "${OUTPUT}" "logicalResourceId="
  [[ ! -f "${STATE}/diagnostic-calls" ]] \
    || fail "${description}: diagnostics queried CloudFormation"
  assert_file_lines "${DIAGNOSTIC_OUTPUT}" 0 "${description}: diagnostic lines"
}

# ---------------------------------------------------------------------------
# Mock-boundary tests
# ---------------------------------------------------------------------------

# The jq stand-in only emulates one program. If the step's filter ever changes,
# this fails rather than letting the emulation quietly diverge from production.
test_production_filter_is_pinned() {
  grep -Fq -- "jq -r '${PRODUCTION_JQ_FILTER}'" "${COMMAND_SCRIPT}" \
    || fail "the step no longer runs the jq program these tests emulate; update PRODUCTION_JQ_FILTER and re-verify the emulation"
}

# Scenarios whose payload the emulation has to reproduce. Keeping the list
# explicit means a new scenario is only conformance-checked once it is added
# here, so the list is asserted to cover every scenario run_step is called with.
CONFORMANCE_SCENARIOS=(
  delete_failed cleanup_vpc_runs diag_empty diag_malformed diag_api_error
  field_length_boundary field_shape_rejected field_shape_accepted dynamic_values
  unrecognized_reason classification_matrix classification_matrix_two
  status_code_edges forged_record forged_leading_tab forged_backslash
  empty_fields null_fields whitespace_reason multiline_reason
  count_at_limit count_over_limit many_resources success recovers_on_retry
  classifier_alternatives
)

# Proves the emulated @tsv output is byte-identical to what the real jq program
# in the step produces for the same payload. Where this runs, the emulation is
# not an approximation of jq, it is the same bytes; where it cannot run, it says
# so, and every other assertion in this file still exercises the real step code.
test_emulated_tsv_matches_real_jq() {
  local scenario dir real_status expected_status
  local checked=0

  # The classifier batch has to be populated for its scenario to build rows.
  CLASSIFIER_BATCH=("${CLASSIFIER_ALTERNATIVES[@]}")

  if ! command -v jq > /dev/null 2>&1; then
    echo "NOTE: no real jq on PATH, so the @tsv emulation could not be compared against jq." >&2
    echo "NOTE: every behavioral assertion below still ran against the real step code." >&2
    return 0
  fi

  for scenario in "${CONFORMANCE_SCENARIOS[@]}"; do
    dir="${TEST_ROOT}/conformance-${scenario}"
    mkdir -p "${dir}"
    build_payload "${dir}" "${scenario}"

    real_status=0
    jq -r "${PRODUCTION_JQ_FILTER}" < "${dir}/jq-stdin" > "${dir}/jq-real-stdout" 2>/dev/null \
      || real_status=$?
    expected_status=$(cat "${dir}/jq-exit")

    # A valid payload has to parse cleanly, so its status is pinned to 0. A
    # malformed payload only has to be rejected, and jq's parse-error status is
    # version-specific, so requiring a particular value there would fail the
    # suite on whichever jq the developer happens to have rather than on a real
    # defect. Both runs must still agree on rejecting the input.
    if [[ "${expected_status}" == "0" ]]; then
      [[ "${real_status}" == "0" ]] \
        || fail "real jq exited ${real_status} for scenario ${scenario}, expected 0"
    else
      [[ "${real_status}" != "0" ]] \
        || fail "real jq accepted the payload for scenario ${scenario}, expected it to be rejected"
    fi
    files_are_identical "${dir}/jq-real-stdout" "${dir}/jq-stdout" \
      || fail "the @tsv emulation does not match real jq for scenario ${scenario}"
    checked=$(( checked + 1 ))
  done

  (( checked > 0 )) || fail "the conformance check compared nothing"
  echo "NOTE: @tsv emulation verified byte-identical to real jq for ${checked} payloads." >&2
}

# A scenario that is never conformance-checked would let the emulation drift for
# exactly the input it was written to exercise.
test_every_scenario_is_conformance_checked() {
  local scenario listed found count=0
  while read -r scenario; do
    count=$(( count + 1 ))
    found=no
    for listed in "${CONFORMANCE_SCENARIOS[@]}"; do
      [[ "${listed}" != "${scenario}" ]] || found=yes
    done
    [[ "${found}" == yes ]] \
      || fail "scenario '${scenario}' is run by a test but missing from CONFORMANCE_SCENARIOS"
  done < <(grep -oE '^[[:space:]]*run_step[[:space:]]+[A-Za-z0-9_]+' "${BASH_SOURCE[0]}" \
           | awk '{ print $2 }' | sort -u)

  # Without these the check would pass by extracting nothing, which is exactly
  # how it would behave if the pattern above ever stopped matching the call sites.
  (( count > 0 )) || fail "found no run_step call sites; the scenario extraction is broken"
  (( count == ${#CONFORMANCE_SCENARIOS[@]} )) \
    || fail "CONFORMANCE_SCENARIOS lists ${#CONFORMANCE_SCENARIOS[@]} scenarios but ${count} are run"
}

# Every alternative spelling in the step's classifier must appear in the table
# above, so adding a branch or an alternative to the step without a test fails
# here. The comparison is per class rather than a single total, so moving an
# alternative from one branch to another cannot keep the totals balanced while
# leaving a branch uncovered.
test_classifier_table_covers_every_alternative() {
  local line pattern="" class total=0 tested entry
  local -a alternatives fields
  local -A branch_alternatives=()
  local in_function=0

  while IFS= read -r line; do
    if [[ "${line}" == "function classify_delete_failure"* ]]; then
      in_function=1
      continue
    fi
    (( in_function )) || continue
    [[ "${line}" != "    esac"* ]] || break

    if [[ "${line}" =~ ^[[:space:]]+(\*.*)\)[[:space:]]*$ ]]; then
      pattern="${BASH_REMATCH[1]}"
      continue
    fi
    [[ -n "${pattern}" ]] || continue
    # The default arm prints a variable rather than a literal, so it is skipped;
    # the fixed placeholder it emits is asserted by the vocabulary check instead.
    if [[ "${line}" =~ printf\ \'([a-z][a-z-]*)\' ]]; then
      class="${BASH_REMATCH[1]}"
      IFS='|' read -r -a alternatives <<< "${pattern}"
      branch_alternatives["${class}"]=$(( ${branch_alternatives["${class}"]:-0} + ${#alternatives[@]} ))
      total=$(( total + ${#alternatives[@]} ))
    fi
    pattern=""
  done < "${COMMAND_SCRIPT}"

  (( total > 0 )) || fail "could not read the classifier's alternatives from the step script"
  (( total == ${#CLASSIFIER_ALTERNATIVES[@]} )) \
    || fail "the step classifier has ${total} alternatives but CLASSIFIER_ALTERNATIVES lists ${#CLASSIFIER_ALTERNATIVES[@]}"

  for class in "${!branch_alternatives[@]}"; do
    tested=0
    for entry in "${CLASSIFIER_ALTERNATIVES[@]}"; do
      IFS='|' read -r -a fields <<< "${entry}"
      [[ "${fields[2]}" != "${class}" ]] || tested=$(( tested + 1 ))
    done
    (( tested == branch_alternatives["${class}"] )) \
      || fail "classifier branch '${class}' has ${branch_alternatives[${class}]} alternatives but ${tested} are tested"
  done
}

# ---------------------------------------------------------------------------
# Behavioral tests
# ---------------------------------------------------------------------------

test_successful_deletion_emits_no_diagnostics() {
  run_step success
  assert_status "${STATUS}" 0 "successful deletion"
  assert_contains "${OUTPUT}" "Stack ci-op-test-vpc deleted successfully"
  assert_no_diagnostics "successful deletion"
  assert_file_lines "${STATE}/delete-stack-calls" 1 "delete-stack calls on success"
}

# The diagnostics run only after every cleanup attempt has failed, so a stack that
# fails once and then deletes on retry stays completely silent and still exits 0.
test_retry_success_emits_no_diagnostics() {
  run_step recovers_on_retry
  assert_status "${STATUS}" 0 "successful retry exit status"
  assert_contains "${OUTPUT}" "Stack ci-op-test-vpc deleted successfully on retry"
  assert_no_diagnostics "deletion that recovers on retry"
  assert_file_lines "${STATE}/delete-stack-calls" 2 "delete-stack calls when the first retry succeeds"
}

test_final_failure_reports_blocking_resources() {
  run_step delete_failed
  assert_status "${STATUS}" 1 "failed deletion"

  # Exactly one report, emitted after the retries are exhausted, and after the
  # pre-existing final error line.
  assert_occurrences "${OUTPUT}" "DELETE_FAILED resources for stack ci-op-test-vpc: 3" 1
  local error_line report_line
  error_line=$(grep -n "ERROR: Failed to delete stack" "${OUTPUT}" | head -n1 | cut -d: -f1)
  report_line=$(grep -n "DELETE_FAILED resources for stack" "${OUTPUT}" | head -n1 | cut -d: -f1)
  (( report_line > error_line )) || fail "diagnostics were emitted before the final error line"

  assert_contains "${OUTPUT}" "logicalResourceId=VPC resourceType=AWS::EC2::VPC resourceStatus=DELETE_FAILED reasonClass=dependency-violation httpStatusCode=400"
  assert_contains "${OUTPUT}" "logicalResourceId=InternalAppsRecord resourceType=AWS::Route53::RecordSet resourceStatus=DELETE_FAILED reasonClass=resource-not-found httpStatusCode=404"
  assert_contains "${OUTPUT}" "logicalResourceId=NetworkInterface resourceType=AWS::EC2::NetworkInterface resourceStatus=DELETE_FAILED reasonClass=access-denied httpStatusCode=none"
  assert_no_dynamic_values "${OUTPUT}"

  # Only the four fields are requested, so no physical resource ID, property or
  # tag can reach the log even before filtering runs.
  local query
  query=$(grep -F 'list-stack-resources' "${STATE}/aws-calls" | tail -n 1)
  [[ "${query}" == *"LogicalResourceId,ResourceType,ResourceStatus,ResourceStatusReason"* ]] \
    || fail "diagnostic query does not project exactly the four fields: ${query}"
  [[ "${query}" != *PhysicalResourceId* ]] || fail "diagnostic query requests PhysicalResourceId: ${query}"
  [[ "${query}" != *Properties* ]] || fail "diagnostic query requests resource properties: ${query}"
  [[ "${query}" != *Tags* ]] || fail "diagnostic query requests resource tags: ${query}"
  [[ "${query}" != *--output\ text* ]] || fail "diagnostic query uses ambiguous text output: ${query}"
}

# The core guarantee: whatever dynamic text a reason carries, none of it is emitted.
test_dynamic_values_never_reach_the_artifact() {
  run_step dynamic_values
  assert_status "${STATUS}" 1 "dynamic values exit status"
  assert_no_dynamic_values "${OUTPUT}"
  # The classification still lands, so the diagnostic stays useful.
  assert_contains "${OUTPUT}" "logicalResourceId=Record resourceType=AWS::Route53::RecordSet resourceStatus=DELETE_FAILED reasonClass=resource-in-use httpStatusCode=400"
  assert_contains "${OUTPUT}" "logicalResourceId=Bucket resourceType=AWS::S3::Bucket resourceStatus=DELETE_FAILED reasonClass=resource-not-empty httpStatusCode=none"
  assert_contains "${OUTPUT}" "logicalResourceId=Role resourceType=AWS::IAM::Role resourceStatus=DELETE_FAILED reasonClass=access-denied httpStatusCode=none"
  assert_contains "${OUTPUT}" "logicalResourceId=Interface resourceType=AWS::EC2::NetworkInterface resourceStatus=DELETE_FAILED reasonClass=dependency-violation httpStatusCode=none"
}

# A reason that embeds a complete, well-formed record, including a pure
# alphanumeric value that would satisfy the logicalResourceId pattern, must not be
# split into extra resources.
test_forged_record_in_reason_cannot_leak_or_inflate() {
  run_step forged_record
  assert_status "${STATUS}" 1 "forged record exit status"
  assert_contains "${OUTPUT}" "DELETE_FAILED resources for stack ci-op-test-vpc: 1"
  assert_occurrences "${OUTPUT}" "  logicalResourceId=" 1
  assert_contains "${OUTPUT}" "logicalResourceId=VPC resourceType=AWS::EC2::VPC resourceStatus=DELETE_FAILED reasonClass=resource-in-use"
  assert_not_contains "${OUTPUT}" "nested"
  assert_no_dynamic_values "${OUTPUT}"
  local alnum
  for alnum in "${SECRET_ALNUM_VALUES[@]}"; do
    assert_not_contains "${OUTPUT}" "${alnum}"
  done
}

test_forged_leading_tab_cannot_shift_columns() {
  run_step forged_leading_tab
  assert_status "${STATUS}" 1 "forged leading tab exit status"
  assert_contains "${OUTPUT}" "DELETE_FAILED resources for stack ci-op-test-vpc: 1"
  assert_contains "${OUTPUT}" "logicalResourceId=VPC resourceType=AWS::EC2::VPC resourceStatus=DELETE_FAILED"
  assert_no_dynamic_values "${OUTPUT}"
}

# A reason whose own backslashes spell out escape sequences must not be able to
# re-create a delimiter once the escaping is applied.
test_forged_backslash_escapes_cannot_forge_a_record() {
  run_step forged_backslash
  assert_status "${STATUS}" 1 "forged backslash exit status"
  assert_contains "${OUTPUT}" "DELETE_FAILED resources for stack ci-op-test-vpc: 1"
  assert_occurrences "${OUTPUT}" "  logicalResourceId=" 1
  assert_not_contains "${OUTPUT}" "nested"
  assert_no_dynamic_values "${OUTPUT}"
}

test_empty_fields_do_not_shift_columns() {
  run_step empty_fields
  assert_status "${STATUS}" 1 "empty fields exit status"
  # The status and classification stay in their own columns rather than sliding left.
  assert_contains "${OUTPUT}" "logicalResourceId=omitted resourceType=omitted resourceStatus=DELETE_FAILED reasonClass=dependency-violation httpStatusCode=400"
}

# CloudFormation omits ResourceStatusReason for some resources, so the fields
# arrive as JSON null rather than as empty strings.
test_null_fields_do_not_shift_columns() {
  run_step null_fields
  assert_status "${STATUS}" 1 "null fields exit status"
  assert_contains "${OUTPUT}" "logicalResourceId=omitted resourceType=omitted resourceStatus=DELETE_FAILED reasonClass=details-omitted httpStatusCode=none"
}

# An unrecognized reason must fall back to the fixed placeholder, never to its text.
test_unrecognized_reason_falls_back_safely() {
  run_step unrecognized_reason
  assert_status "${STATUS}" 1 "unrecognized reason exit status"
  assert_contains "${OUTPUT}" "logicalResourceId=Mystery resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=details-omitted httpStatusCode=none"
  assert_no_dynamic_values "${OUTPUT}"
  assert_not_contains "${OUTPUT}" "Brand new failure mode"
  assert_not_contains "${OUTPUT}" "catalogued"
}

test_reason_classifications_cover_the_closed_set() {
  run_step classification_matrix
  assert_status "${STATUS}" 1 "classification matrix exit status"
  assert_contains "${OUTPUT}" "reasonClass=dependency-violation httpStatusCode=400"
  assert_contains "${OUTPUT}" "reasonClass=resource-not-empty httpStatusCode=409"
  assert_contains "${OUTPUT}" "reasonClass=resource-not-found httpStatusCode=404"
  assert_contains "${OUTPUT}" "reasonClass=delete-conflict httpStatusCode=409"
  assert_contains "${OUTPUT}" "reasonClass=throttling httpStatusCode=503"

  run_step classification_matrix_two
  assert_status "${STATUS}" 1 "second classification matrix exit status"
  assert_contains "${OUTPUT}" "logicalResourceId=Waiter resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=timeout httpStatusCode=none"
  assert_contains "${OUTPUT}" "logicalResourceId=Param resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=invalid-request httpStatusCode=400"
  assert_contains "${OUTPUT}" "logicalResourceId=Broken resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=internal-error httpStatusCode=500"
  assert_contains "${OUTPUT}" "logicalResourceId=Dep resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=dependency-violation"
  assert_contains "${OUTPUT}" "logicalResourceId=Busy resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=resource-in-use"
}

# Runs one batch of CLASSIFIER_ALTERNATIVES entries, which must be no larger than
# the step's per-report resource bound so every row is printed.
run_classifier_batch() {
  local entry
  local -a fields
  CLASSIFIER_BATCH=("$@")
  run_step classifier_alternatives
  assert_status "${STATUS}" 1 "classifier alternatives exit status"
  for entry in "${CLASSIFIER_BATCH[@]}"; do
    IFS='|' read -r -a fields <<< "${entry}"
    assert_contains "${OUTPUT}" \
      "logicalResourceId=${fields[0]} resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=${fields[2]}"
  done
}

# Every alternative spelling the classifier accepts, each with a reason written so
# that no earlier branch matches. This is what makes the branch order testable,
# since two branches can otherwise both match and hide a mis-ordering.
test_every_classifier_alternative_is_classified() {
  local entry
  local -a batch=()
  for entry in "${CLASSIFIER_ALTERNATIVES[@]}"; do
    batch+=("${entry}")
    if (( ${#batch[@]} == RESOURCE_LIMIT )); then
      run_classifier_batch "${batch[@]}"
      batch=()
    fi
  done
  if (( ${#batch[@]} > 0 )); then
    run_classifier_batch "${batch[@]}"
  fi
}

test_status_code_extraction_edges() {
  run_step status_code_edges
  assert_status "${STATUS}" 1 "status code edges exit status"
  # Lower case and no space after the colon.
  assert_contains "${OUTPUT}" "logicalResourceId=Lower resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=resource-not-empty httpStatusCode=409"
  # A twelve digit account number must not be reported as its first three digits.
  assert_contains "${OUTPUT}" "logicalResourceId=Long resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=resource-not-empty httpStatusCode=none"
  # Several spaces after the colon.
  assert_contains "${OUTPUT}" "logicalResourceId=Spaced resourceType=AWS::EC2::Subnet resourceStatus=DELETE_FAILED reasonClass=resource-not-empty httpStatusCode=503"
  assert_no_dynamic_values "${OUTPUT}"
}

test_diagnostic_lines_stay_clean_while_cleanup_logs_ids() {
  run_step cleanup_vpc_runs
  assert_status "${STATUS}" 1 "cleanup_vpc scenario exit status"
  # The pre-existing cleanup prints the physical VPC ID; that behavior is
  # unchanged and out of scope, so this is the one scenario where the guarantee
  # is scoped to the diagnostic lines rather than the whole log.
  assert_contains "${OUTPUT}" "Cleaning up VPC ${SECRET_VPC_ID} dependencies"
  assert_no_dynamic_values "${DIAGNOSTIC_OUTPUT}"
  assert_contains "${DIAGNOSTIC_OUTPUT}" "logicalResourceId=VPC"
}

test_reason_whitespace_cannot_reach_the_output() {
  run_step whitespace_reason
  assert_status "${STATUS}" 1 "whitespace reason exit status"
  assert_contains "${OUTPUT}" "logicalResourceId=VPC resourceType=AWS::EC2::VPC resourceStatus=DELETE_FAILED reasonClass=details-omitted"
  assert_not_contains "${OUTPUT}" "spaced"
  # Pure Bash so the check cannot pass silently when grep lacks PCRE support.
  local content
  content=$(cat "${DIAGNOSTIC_OUTPUT}")
  if [[ "${content}" == *$'\t'* ]]; then
    dump "${DIAGNOSTIC_OUTPUT}"
    fail "diagnostic output contains a literal tab"
  fi
  assert_file_lines "${DIAGNOSTIC_OUTPUT}" 2 "diagnostic lines for a single whitespace-heavy resource"
}

test_multiline_reason_is_classified_but_not_printed() {
  run_step multiline_reason
  assert_status "${STATUS}" 1 "multiline reason exit status"
  assert_contains "${OUTPUT}" "DELETE_FAILED resources for stack ci-op-test-vpc: 1"
  # The continuation line decides the classification but contributes no text.
  assert_contains "${OUTPUT}" "reasonClass=resource-in-use"
  assert_not_contains "${OUTPUT}" "second line"
  assert_no_dynamic_values "${OUTPUT}"
}

test_failed_deletion_preserves_cleanup_and_retries() {
  run_step delete_failed
  assert_status "${STATUS}" 1 "failed deletion exit status"
  assert_contains "${OUTPUT}" "cleaning up VPC resources (attempt 1/2)"
  assert_contains "${OUTPUT}" "cleaning up VPC resources (attempt 2/2)"
  assert_contains "${OUTPUT}" "ERROR: Failed to delete stack ci-op-test-vpc after 2 cleanup attempts"
  # One initial delete plus exactly two retries, unchanged by the diagnostics.
  assert_file_lines "${STATE}/delete-stack-calls" 3 "delete-stack calls on failure"
  assert_file_lines "${STATE}/wait-calls" 3 "stack-delete-complete waits on failure"

  # Pinning the exact call profile, including every EC2 verb, is what keeps a
  # mutating or chatty call from being added to the diagnostics unnoticed. The
  # only addition over the pre-diagnostic step is a single list-stack-resources.
  assert_aws_call_profile "${STATE}" \
    "cloudformation delete-stack 3" \
    "cloudformation wait 3" \
    "cloudformation describe-stacks 4" \
    "cloudformation describe-stack-resources 2" \
    "cloudformation list-stack-resources 1"
}

# Exactly at the bound every resource is printed and there is no omission notice;
# one over it the notice appears and names the right number.
test_report_bound_is_exact_at_the_limit() {
  run_step count_at_limit
  assert_status "${STATUS}" 1 "report at the bound exit status"
  assert_contains "${OUTPUT}" "DELETE_FAILED resources for stack ci-op-test-vpc: ${RESOURCE_LIMIT}"
  assert_occurrences "${OUTPUT}" "  logicalResourceId=" "${RESOURCE_LIMIT}"
  assert_contains "${OUTPUT}" "logicalResourceId=Subnet${RESOURCE_LIMIT} "
  assert_not_contains "${OUTPUT}" "more DELETE_FAILED resource(s) omitted"

  run_step count_over_limit
  assert_status "${STATUS}" 1 "report one over the bound exit status"
  assert_contains "${OUTPUT}" "DELETE_FAILED resources for stack ci-op-test-vpc: $(( RESOURCE_LIMIT + 1 ))"
  assert_occurrences "${OUTPUT}" "  logicalResourceId=" "${RESOURCE_LIMIT}"
  assert_occurrences "${OUTPUT}" "... 1 more DELETE_FAILED resource(s) omitted" 1
  assert_not_contains "${OUTPUT}" "logicalResourceId=Subnet$(( RESOURCE_LIMIT + 1 ))"
}

test_report_is_bounded_by_resource_count() {
  run_step many_resources
  assert_status "${STATUS}" 1 "bounded report exit status"
  assert_contains "${OUTPUT}" "DELETE_FAILED resources for stack ci-op-test-vpc: $(( RESOURCE_LIMIT + 2 ))"
  # Five resources in the single report, plus one omission notice.
  assert_occurrences "${OUTPUT}" "  logicalResourceId=" "${RESOURCE_LIMIT}"
  assert_occurrences "${OUTPUT}" "... 2 more DELETE_FAILED resource(s) omitted" 1
  assert_not_contains "${OUTPUT}" "logicalResourceId=Subnet$(( RESOURCE_LIMIT + 1 ))"
  assert_not_contains "${OUTPUT}" "logicalResourceId=Subnet$(( RESOURCE_LIMIT + 2 ))"
}

test_field_length_bound_is_exact() {
  run_step field_length_boundary
  assert_status "${STATUS}" 1 "bounded field exit status"
  # Exactly at the bound is emitted; one character over is replaced wholesale,
  # so no partial value is ever printed.
  assert_contains "${OUTPUT}" "logicalResourceId=$(printf "%0${FIELD_MAX_CHARS}d" 0 | tr '0' 'L') resourceType=AWS::EC2::VPC"
  assert_contains "${OUTPUT}" "logicalResourceId=omitted resourceType=AWS::EC2::VPC"
  assert_not_contains "${OUTPUT}" "MMMMMMMMMM"
  # This scenario's reasons carry secrets, so the long-field path is held to the
  # same no-leak guarantee as every other printing path.
  assert_no_dynamic_values "${OUTPUT}"
}

# Non-empty fields that do not match their allowed shape are replaced, not
# truncated and not passed through.
test_malformed_fields_are_omitted() {
  run_step field_shape_rejected
  assert_status "${STATUS}" 1 "malformed fields exit status"
  # A physical resource ID in the logical ID column is replaced, not printed.
  assert_contains "${OUTPUT}" "logicalResourceId=omitted resourceType=AWS::EC2::VPC resourceStatus=DELETE_FAILED"
  assert_contains "${OUTPUT}" "logicalResourceId=Zone resourceType=omitted resourceStatus=DELETE_FAILED"
  assert_contains "${OUTPUT}" "logicalResourceId=Deep resourceType=omitted resourceStatus=DELETE_FAILED"
  assert_contains "${OUTPUT}" "logicalResourceId=Status resourceType=AWS::EC2::VPC resourceStatus=omitted"
  assert_not_contains "${OUTPUT}" "My VPC"
  assert_not_contains "${OUTPUT}" "aws::ec2::vpc"
  assert_not_contains "${OUTPUT}" "AWS::EC2::VPC::Extra"
  assert_not_contains "${OUTPUT}" "delete_failed"
  assert_no_dynamic_values "${OUTPUT}"
  assert_occurrences "${OUTPUT}" "  logicalResourceId=" "${RESOURCE_LIMIT}"
}

# The positive side of the same patterns, including the Custom:: alternative and
# the optional third segment no other scenario reaches.
test_well_shaped_fields_are_emitted() {
  run_step field_shape_accepted
  assert_status "${STATUS}" 1 "well shaped fields exit status"
  assert_contains "${OUTPUT}" "logicalResourceId=Two resourceType=Custom::MyResource resourceStatus=DELETE_FAILED"
  assert_contains "${OUTPUT}" "logicalResourceId=Three resourceType=Custom::Group::MyResource resourceStatus=DELETE_FAILED"
  assert_contains "${OUTPUT}" "logicalResourceId=Aws resourceType=AWS::EC2::VPC resourceStatus=UPDATE_ROLLBACK_FAILED"
  assert_not_contains "${OUTPUT}" "resourceType=omitted"
  assert_no_dynamic_values "${OUTPUT}"
}

test_diagnostic_api_failure_is_best_effort() {
  run_step diag_api_error
  assert_status "${STATUS}" 1 "diagnostic API failure exit status"
  assert_contains "${OUTPUT}" "DELETE_FAILED diagnostics unavailable for stack ci-op-test-vpc: resource query failed"
  # The raw API error text is never echoed.
  assert_not_contains "${OUTPUT}" "An error occurred (Throttling)"
  # Cleanup, retry count and the final error are untouched by the failed query.
  assert_contains "${OUTPUT}" "cleaning up VPC resources (attempt 1/2)"
  assert_contains "${OUTPUT}" "cleaning up VPC resources (attempt 2/2)"
  assert_contains "${OUTPUT}" "ERROR: Failed to delete stack ci-op-test-vpc after 2 cleanup attempts"
  assert_file_lines "${STATE}/delete-stack-calls" 3 "delete-stack calls when diagnostics fail"
}

test_unparseable_response_is_best_effort() {
  run_step diag_malformed
  assert_status "${STATUS}" 1 "malformed response exit status"
  assert_contains "${OUTPUT}" "DELETE_FAILED diagnostics unavailable for stack ci-op-test-vpc: resource query unreadable"
  # The unparseable payload itself is never echoed.
  assert_not_contains "${OUTPUT}" "not json at all"
  assert_contains "${OUTPUT}" "ERROR: Failed to delete stack ci-op-test-vpc after 2 cleanup attempts"
  assert_file_lines "${STATE}/delete-stack-calls" 3 "delete-stack calls on an unreadable response"
}

test_empty_diagnostic_result_is_reported_without_noise() {
  run_step diag_empty
  assert_status "${STATUS}" 1 "empty diagnostic result exit status"
  assert_contains "${OUTPUT}" "No DELETE_FAILED resources reported for stack ci-op-test-vpc"
  assert_not_contains "${OUTPUT}" "logicalResourceId="
  assert_file_lines "${STATE}/delete-stack-calls" 3 "delete-stack calls on an empty diagnostic result"
}

test_apps_dns_retention_path_is_unaffected() {
  run_step delete_failed ci-op-test-apps-dns \
    "No hosted zone found with ID: ${SECRET_ZONE_ID} (Service: Route53, Status Code: 404)"
  assert_status "${STATUS}" 1 "apps DNS retention exit status"
  assert_contains "${OUTPUT}" "retaining InternalAppsRecord (attempt 1/2)"
  assert_contains "${OUTPUT}" "retaining InternalAppsRecord (attempt 2/2)"
  assert_contains "${OUTPUT}" "DELETE_FAILED resources for stack ci-op-test-apps-dns: 3"
  assert_not_contains "${OUTPUT}" "cleaning up VPC resources"
  assert_file_lines "${STATE}/retain-calls" 2 "retain-resources delete-stack calls"
  assert_no_dynamic_values "${OUTPUT}"
}

test_production_filter_is_pinned
test_classifier_table_covers_every_alternative
test_every_scenario_is_conformance_checked
test_emulated_tsv_matches_real_jq
test_successful_deletion_emits_no_diagnostics
test_retry_success_emits_no_diagnostics
test_final_failure_reports_blocking_resources
test_dynamic_values_never_reach_the_artifact
test_forged_record_in_reason_cannot_leak_or_inflate
test_forged_leading_tab_cannot_shift_columns
test_forged_backslash_escapes_cannot_forge_a_record
test_empty_fields_do_not_shift_columns
test_null_fields_do_not_shift_columns
test_unrecognized_reason_falls_back_safely
test_reason_classifications_cover_the_closed_set
test_every_classifier_alternative_is_classified
test_status_code_extraction_edges
test_diagnostic_lines_stay_clean_while_cleanup_logs_ids
test_reason_whitespace_cannot_reach_the_output
test_multiline_reason_is_classified_but_not_printed
test_failed_deletion_preserves_cleanup_and_retries
test_report_bound_is_exact_at_the_limit
test_report_is_bounded_by_resource_count
test_field_length_bound_is_exact
test_malformed_fields_are_omitted
test_well_shaped_fields_are_emitted
test_diagnostic_api_failure_is_best_effort
test_unparseable_response_is_best_effort
test_empty_diagnostic_result_is_reported_without_noise
test_apps_dns_retention_path_is_unaffected

echo "PASS: aws deprovision stacks DELETE_FAILED diagnostics tests"
