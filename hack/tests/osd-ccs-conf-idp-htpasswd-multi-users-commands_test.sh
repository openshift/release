#!/bin/bash

# Offline behavioral tests for the osd-ccs-conf-idp-htpasswd-multi-users step.
# They run the real command script with a mocked ocm cli, so no cluster, cloud
# account or network access is involved.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STEP_DIR="${SCRIPT_DIR}/../../ci-operator/step-registry/osd-ccs/conf/idp/htpasswd/multi-users"
COMMAND_SCRIPT="${STEP_DIR}/osd-ccs-conf-idp-htpasswd-multi-users-commands.sh"
REF_FILE="${STEP_DIR}/osd-ccs-conf-idp-htpasswd-multi-users-ref.yaml"
ARTIFACT_NAME="osd-ccs-conf-idp-htpasswd-multi-users-failure.json"
# Obvious placeholder; the step only checks that the profile file is non-empty.
PLACEHOLDER_OCM_TOKEN="placeholder-not-a-real-token"
KNOWN_CODE="CLUSTERS-MGMT-409"
KNOWN_REASON="Another IDP update in progress. Please try again later"
SAMPLE_OPERATION_ID="123e4567-e89b-42d3-a456-426614174000"

TEST_ROOT=$(mktemp -d)
cleanup() {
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
  if [[ ! -f "${file}" ]]; then
    fail "expected ${file} to exist"
  fi
  if ! grep -Fq -- "${expected}" "${file}"; then
    sed -n '1,120p' "${file}" >&2
    fail "expected '${expected}' in ${file}"
  fi
}

# Requires the file to exist, so a vanished log cannot satisfy the assertion.
assert_not_contains() {
  local file="$1" unexpected="$2"
  [[ -f "${file}" ]] || fail "expected ${file} to exist"
  if grep -Fq -- "${unexpected}" "${file}"; then
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_tree_lacks() {
  local dir="$1" unexpected="$2"
  [[ -d "${dir}" ]] || fail "expected ${dir} to exist"
  if grep -RFql -- "${unexpected}" "${dir}"; then
    fail "did not expect '${unexpected}' anywhere under ${dir}"
  fi
}

assert_json() {
  local file="$1" filter="$2" expected="$3"
  local actual
  if [[ ! -f "${file}" ]]; then
    fail "expected ${file} to exist"
  fi
  actual=$(jq -r "${filter}" "${file}") || fail "could not evaluate '${filter}' on ${file}"
  [[ "${actual}" == "${expected}" ]] || fail "expected ${filter} to be '${expected}' in ${file}, got '${actual}'"
}

assert_file_absent() {
  local file="$1"
  [[ ! -e "${file}" ]] || fail "expected ${file} to be absent"
}

assert_post_count() {
  local case_dir="$1" expected="$2"
  local actual=0
  if [[ -f "${case_dir}/state/post-count" ]]; then
    actual=$(cat "${case_dir}/state/post-count")
  fi
  [[ "${actual}" == "${expected}" ]] || fail "expected ${expected} post requests, got ${actual}"
}

make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  cat > "${mock_dir}/ocm" <<'EOF'
#!/bin/bash
set -o nounset
set -o pipefail

case "${1:-}" in
  version)
    printf '1.0.18\n'
    exit 0
    ;;
  login)
    printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/login-arguments"
    exit 0
    ;;
  get)
    printf '%s\n' "${2:-}" >> "${MOCK_STATE_DIR}/get-paths"
    if [[ "${2:-}" == */identity_providers ]]; then
      printf '{"items":[{"id":"idp-mock"}]}\n'
    else
      printf '{"kind":"IdentityProvider","id":"idp-mock"}\n'
    fi
    exit 0
    ;;
  post)
    body=$(cat)
    printf '%s\n' "${body}" >> "${MOCK_STATE_DIR}/post-bodies"
    printf '%s\n' "${2:-}" >> "${MOCK_STATE_DIR}/post-paths"
    count=0
    [[ ! -f "${MOCK_STATE_DIR}/post-count" ]] || count=$(cat "${MOCK_STATE_DIR}/post-count")
    count=$((count + 1))
    printf '%s' "${count}" > "${MOCK_STATE_DIR}/post-count"

    if [[ -n "${MOCK_FAIL_ON_REQUEST:-}" && "${count}" == "${MOCK_FAIL_ON_REQUEST}" ]]; then
      [[ -z "${MOCK_FAIL_DELAY_SECONDS:-}" ]] || sleep "${MOCK_FAIL_DELAY_SECONDS}"
      if [[ -f "${MOCK_STATE_DIR}/failure-response" ]]; then
        # ocm prints the body of a >=400 response to stderr and the body of a
        # successful one to stdout; see cmd/ocm/post/cmd.go upstream.
        if [[ "${MOCK_FAIL_STREAM:-stderr}" == stdout ]]; then
          cat "${MOCK_STATE_DIR}/failure-response"
        else
          cat "${MOCK_STATE_DIR}/failure-response" >&2
        fi
      fi
      exit "${MOCK_FAIL_STATUS:-1}"
    fi
    printf '{"kind":"HTPasswdUser","id":"user-%s"}\n' "${count}"
    exit 0
    ;;
esac
printf 'unexpected ocm invocation: %s\n' "$*" >&2
exit 90
EOF

  chmod 0755 "${mock_dir}/ocm"
}

# run_script <case name> <case dir> [trailing env assignments that win...]
#
# Callers pass per-case options as RUN_* environment prefixes. Bash keeps such
# assignments set after a function call returns, so they are consumed into
# locals and unset here to stop one case leaking into the next.
run_script() {
  local case_name="$1" case_dir="$2"
  shift 2

  local user_count="${RUN_USER_COUNT:-3}"
  local fail_on_request="${RUN_FAIL_ON_REQUEST:-}"
  local fail_status="${RUN_FAIL_STATUS:-1}"
  local failure_response="${RUN_FAILURE_RESPONSE:-}"
  local fail_stream="${RUN_FAIL_STREAM:-stderr}"
  local fail_delay_seconds="${RUN_FAIL_DELAY_SECONDS:-}"
  local bash_flags="${RUN_BASH_FLAGS:-}"
  local skip_artifact_dir="${RUN_SKIP_ARTIFACT_DIR:-false}"
  unset RUN_USER_COUNT RUN_FAIL_ON_REQUEST RUN_FAIL_STATUS RUN_FAILURE_RESPONSE
  unset RUN_FAIL_STREAM RUN_FAIL_DELAY_SECONDS RUN_BASH_FLAGS RUN_SKIP_ARTIFACT_DIR

  local mock_dir="${case_dir}/bin"
  local state_dir="${case_dir}/state"
  local shared_dir="${case_dir}/shared"
  local artifact_dir="${case_dir}/artifacts"
  local profile_dir="${case_dir}/profile"

  mkdir -p "${state_dir}" "${shared_dir}" "${profile_dir}"
  if [[ "${skip_artifact_dir}" != true ]]; then
    mkdir -p "${artifact_dir}"
  fi
  make_mocks "${mock_dir}"

  printf 'mock-cluster-id\n' > "${shared_dir}/cluster-id"
  printf '%s\n' "${PLACEHOLDER_OCM_TOKEN}" > "${profile_dir}/ocm-token"
  if [[ -n "${failure_response}" ]]; then
    printf '%s' "${failure_response}" > "${state_dir}/failure-response"
    # Guard the fixtures themselves: a case whose response was never built
    # would assert the same "unknown" outcome for the wrong reason.
    [[ -s "${state_dir}/failure-response" ]] ||
      fail "${case_name}: the failure response fixture is empty"
  fi

  local status=0
  # shellcheck disable=SC2086 # bash_flags is an intentionally split flag list
  env -i \
    PATH="${mock_dir}:${PATH}" \
    HOME="${case_dir}" \
    MOCK_STATE_DIR="${state_dir}" \
    MOCK_SCENARIO="${case_name}" \
    MOCK_FAIL_ON_REQUEST="${fail_on_request}" \
    MOCK_FAIL_STATUS="${fail_status}" \
    MOCK_FAIL_STREAM="${fail_stream}" \
    MOCK_FAIL_DELAY_SECONDS="${fail_delay_seconds}" \
    CLUSTER_PROFILE_DIR="${profile_dir}" \
    SHARED_DIR="${shared_dir}" \
    ARTIFACT_DIR="${artifact_dir}" \
    OCM_LOGIN_ENV="staging" \
    USER_COUNT="${user_count}" \
    "$@" \
    bash ${bash_flags} "${COMMAND_SCRIPT}" > "${case_dir}/output.log" 2>&1 || status=$?
  printf '%s' "${status}" > "${case_dir}/exit-status"
  return 0
}

new_case() {
  local name="$1"
  local case_dir="${TEST_ROOT}/${name}"
  rm -rf "${case_dir}"
  mkdir -p "${case_dir}"
  printf '%s' "${case_dir}"
}

known_error_response() {
  local operation_id="${1-}"
  if [[ -z "${operation_id}" ]]; then
    jq -nc --arg code "${KNOWN_CODE}" --arg reason "${KNOWN_REASON}" \
      '{kind:"Error",id:"409",href:"/api/clusters_mgmt/v1/errors/409",code:$code,reason:$reason}'
    return 0
  fi
  jq -nc --arg code "${KNOWN_CODE}" --arg reason "${KNOWN_REASON}" --arg operation_id "${operation_id}" \
    '{kind:"Error",id:"409",href:"/api/clusters_mgmt/v1/errors/409",code:$code,reason:$reason,operation_id:$operation_id,timestamp:"2026-01-01T00:00:00Z"}'
}

# --- tests ------------------------------------------------------------------

test_success_path_is_unchanged() {
  local case_dir
  case_dir=$(new_case success)
  RUN_USER_COUNT=4 run_script success "${case_dir}"

  assert_status "$(cat "${case_dir}/exit-status")" 0 "success path"
  assert_post_count "${case_dir}" 4
  assert_file_absent "${case_dir}/artifacts/${ARTIFACT_NAME}"
  # The step still prints the create responses it always printed.
  assert_contains "${case_dir}/output.log" '"kind":"HTPasswdUser"'
  # User order and one payload per user are preserved.
  local usernames
  usernames=$(jq -r '.username' "${case_dir}/state/post-bodies" | tr '\n' ',')
  [[ "${usernames}" == "testuser-1,testuser-2,testuser-3,testuser-4," ]] ||
    fail "expected the original user order, got '${usernames}'"
  # The handoff must carry exactly the credentials that were sent, in order.
  local expected_users actual_runtime_env
  expected_users=$(jq -r '.username + ":" + .password' "${case_dir}/state/post-bodies" | tr '\n' ',')
  actual_runtime_env=$(cat "${case_dir}/shared/runtime_env")
  [[ "${actual_runtime_env}" == "export USERS=${expected_users}" ]] ||
    fail "the runtime_env handoff does not match the credentials that were sent"
  [[ "$(wc -l < "${case_dir}/shared/runtime_env")" == "1" ]] ||
    fail "expected runtime_env to be a single line"
  # No extra API calls beyond the one login, the two lookups and the posts.
  [[ "$(wc -l < "${case_dir}/state/login-arguments")" == "1" ]] ||
    fail "expected exactly one ocm login"
  [[ "$(wc -l < "${case_dir}/state/get-paths")" == "2" ]] ||
    fail "expected exactly two ocm get requests"
}

test_known_conflict_is_classified() {
  local case_dir
  case_dir=$(new_case known_conflict)
  RUN_USER_COUNT=5 RUN_FAIL_ON_REQUEST=3 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script known_conflict "${case_dir}"

  local artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_status "$(cat "${case_dir}/exit-status")" 1 "known conflict"
  assert_json "${artifact}" '.classification' 'idp_update_in_progress'
  assert_json "${artifact}" '.error_code' "${KNOWN_CODE}"
  assert_json "${artifact}" '.error_reason' "${KNOWN_REASON}"
  assert_json "${artifact}" '.operation_id' "${SAMPLE_OPERATION_ID}"
  assert_json "${artifact}" '.failed_request_ordinal' '3'
  assert_json "${artifact}" '.succeeded_request_count' '2'
  assert_json "${artifact}" '.requested_user_count' '5'
  assert_json "${artifact}" '.exit_status' '1'
  assert_json "${artifact}" '.schema_version' '1'
  assert_json "${artifact}" '.failed_request_seconds | type' 'number'
  assert_json "${artifact}" '.failed_request_seconds >= 0' 'true'
  assert_json "${artifact}" '.seconds_since_previous_success | type' 'number'
  assert_json "${artifact}" '.seconds_since_previous_success >= 0' 'true'
  # The error body still reaches the step log exactly as it did before.
  assert_contains "${case_dir}/output.log" "${KNOWN_REASON}"
  # The failure stops the step, so the success handoff is not written.
  assert_file_absent "${case_dir}/shared/runtime_env"
}

# ocm prints a >=400 body to stderr; older builds printed it to stdout. Both
# are classified from whichever single stream carried the error.
test_known_conflict_on_stdout_is_classified() {
  local case_dir
  case_dir=$(new_case known_conflict_stdout)
  RUN_USER_COUNT=3 RUN_FAIL_ON_REQUEST=2 RUN_FAIL_STREAM=stdout \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script known_conflict_stdout "${case_dir}"

  local artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_json "${artifact}" '.classification' 'idp_update_in_progress'
  assert_json "${artifact}" '.operation_id' "${SAMPLE_OPERATION_ID}"
  assert_json "${artifact}" '.failed_request_ordinal' '2'
}

test_first_request_failure_has_no_previous_success_gap() {
  local case_dir
  case_dir=$(new_case first_request)
  RUN_USER_COUNT=2 RUN_FAIL_ON_REQUEST=1 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script first_request "${case_dir}"

  local artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_status "$(cat "${case_dir}/exit-status")" 1 "first request failure"
  assert_json "${artifact}" '.failed_request_ordinal' '1'
  assert_json "${artifact}" '.succeeded_request_count' '0'
  assert_json "${artifact}" '.seconds_since_previous_success' 'null'
}

# The recorded duration must be the real elapsed time of the failed request.
# The gap to the preceding success is measured from a different pair of
# timestamps and the runner may pause for any length of time between the two
# requests, so the two intervals have no guaranteed ordering. Each is therefore
# pinned on its own rather than against the other. Only the duration can be
# pinned to a real value: the mock lengthens the request it serves, while the
# gap spans the step's own loop body, which an offline run cannot lengthen
# without depending on which commands that loop body happens to call. The gap
# is held to its type and its sign here, and to null on the first request by
# test_first_request_failure_has_no_previous_success_gap.
test_failed_request_duration_is_measured() {
  local case_dir artifact
  case_dir=$(new_case request-duration)
  RUN_USER_COUNT=3 RUN_FAIL_ON_REQUEST=2 RUN_FAIL_DELAY_SECONDS=2 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script request_duration "${case_dir}"

  artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_json "${artifact}" '.classification' 'idp_update_in_progress'
  assert_json "${artifact}" '.failed_request_seconds | type' 'number'
  assert_json "${artifact}" '.failed_request_seconds >= 1' 'true'
  assert_json "${artifact}" '.seconds_since_previous_success | type' 'number'
  assert_json "${artifact}" '.seconds_since_previous_success >= 0' 'true'
}

# USER_COUNT comes from the job configuration. A value that is not a plain
# integer must not be handed to jq as raw JSON, or it would take the whole
# artifact down with it.
test_non_numeric_user_count_is_not_trusted() {
  local case_dir artifact
  case_dir=$(new_case hostile-user-count)
  RUN_USER_COUNT="2 3" RUN_FAIL_ON_REQUEST=1 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script hostile_user_count "${case_dir}"

  artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_status "$(cat "${case_dir}/exit-status")" 1 "non-numeric user count"
  assert_json "${artifact}" '.requested_user_count' 'null'
  assert_json "${artifact}" '.classification' 'idp_update_in_progress'
  assert_json "${artifact}" '.failed_request_ordinal' '1'
}

# USER_COUNT is expanded unquoted into seq, so "2 3" is read as a stride rather
# than a count: seq emits 1 and 3, and the loop variable is no longer the number
# of requests that were sent. The counters in the artifact must describe the
# requests, not the loop variable.
test_counters_follow_requests_not_the_loop_index() {
  local case_dir artifact usernames
  case_dir=$(new_case seq-stride)
  RUN_USER_COUNT="2 3" RUN_FAIL_ON_REQUEST=2 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script seq_stride "${case_dir}"

  artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_status "$(cat "${case_dir}/exit-status")" 1 "seq stride user count"
  # Guard the fixture itself: the stride really has to skip testuser-2, or the
  # case would be an ordinary two-user run and would prove nothing.
  assert_post_count "${case_dir}" 2
  usernames=$(jq -r '.username' "${case_dir}/state/post-bodies" | tr '\n' ',')
  [[ "${usernames}" == "testuser-1,testuser-3," ]] ||
    fail "expected the stride to send testuser-1 and testuser-3, got '${usernames}'"
  # Two requests were attempted and one of them succeeded, whatever the loop
  # variable happened to be when the second one failed.
  assert_json "${artifact}" '.failed_request_ordinal' '2'
  assert_json "${artifact}" '.succeeded_request_count' '1'
  assert_json "${artifact}" '.requested_user_count' 'null'
  assert_json "${artifact}" '.classification' 'idp_update_in_progress'
}

# The step comments that @tsv escaping stops a hostile reason from forging the
# operation id field; without it the identifier below would be retained.
test_field_forgery_is_rejected() {
  local case_name reason case_dir artifact
  local forged="deadbeef-dead-4ead-8ead-deadbeefdead"
  for case_name in tab newline backslash; do
    case "${case_name}" in
      tab) reason="${KNOWN_REASON}"$'\t'"${forged}" ;;
      newline) reason="${KNOWN_REASON}"$'\n'"${forged}" ;;
      backslash) reason="${KNOWN_REASON}"'\t'"${forged}" ;;
    esac
    case_dir=$(new_case "forgery-${case_name}")
    RUN_USER_COUNT=2 RUN_FAIL_ON_REQUEST=1 \
      RUN_FAILURE_RESPONSE="$(jq -nc --arg code "${KNOWN_CODE}" --arg reason "${reason}" \
        '{kind:"Error",id:"409",code:$code,reason:$reason}')" \
      run_script "forgery_${case_name}" "${case_dir}"

    artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
    assert_json "${artifact}" '.classification' 'unknown'
    assert_json "${artifact}" '.error_reason' 'unknown'
    assert_json "${artifact}" '.operation_id // "absent"' 'absent'
    assert_tree_lacks "${case_dir}/artifacts" "${forged}"
  done
}

# The artifact name the step writes must stay in step with the name its
# registry documentation promises.
test_ref_documentation_matches_the_artifact_name() {
  assert_contains "${REF_FILE}" "${ARTIFACT_NAME}"
  assert_contains "${COMMAND_SCRIPT}" "FAILURE_ARTIFACT_NAME=\"${ARTIFACT_NAME}\""
}

# test_unrecognized_output_is_unknown <case name> <response>
test_unrecognized_output_is_unknown() {
  local case_name="$1" response="$2"
  local case_dir
  case_dir=$(new_case "${case_name}")
  RUN_USER_COUNT=3 RUN_FAIL_ON_REQUEST=2 RUN_FAILURE_RESPONSE="${response}" \
    run_script "${case_name}" "${case_dir}"

  local artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_status "$(cat "${case_dir}/exit-status")" 1 "${case_name}"
  assert_json "${artifact}" '.classification' 'unknown'
  assert_json "${artifact}" '.error_code' 'unknown'
  assert_json "${artifact}" '.error_reason' 'unknown'
  assert_json "${artifact}" '.operation_id // "absent"' 'absent'
  assert_json "${artifact}" '.failed_request_ordinal' '2'
}

test_operation_id_requires_a_uuid() {
  local operation_id case_dir artifact
  local index=0
  # Includes a short and a long variant of every group, so a loosened length
  # bound anywhere in the pattern is caught.
  for operation_id in "not-a-uuid" "1a2b3c4d5e6f7g8" \
    "123e456-e89b-42d3-a456-426614174000" "123e45678-e89b-42d3-a456-426614174000" \
    "123e4567-e89-42d3-a456-426614174000" "123e4567-e89bc-42d3-a456-426614174000" \
    "123e4567-e89b-42d-a456-426614174000" "123e4567-e89b-42d34-a456-426614174000" \
    "123e4567-e89b-42d3-a45-426614174000" "123e4567-e89b-42d3-a4567-426614174000" \
    "123e4567-e89b-42d3-a456-42661417400" "123e4567-e89b-42d3-a456-4266141740000" \
    "123e4567-e89b-42d3-a456-426614174000-extra" "123e4567e89b42d3a456426614174000" \
    "123e4567-e89b-42d3-a456-42661417400g" " 123e4567-e89b-42d3-a456-426614174000"; do
    index=$((index + 1))
    case_dir=$(new_case "operation-id-${index}")
    RUN_USER_COUNT=2 RUN_FAIL_ON_REQUEST=1 \
      RUN_FAILURE_RESPONSE="$(known_error_response "${operation_id}")" \
      run_script operation_id "${case_dir}"
    artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
    # The error itself is still recognized; only the identifier is dropped.
    assert_json "${artifact}" '.classification' 'idp_update_in_progress'
    assert_json "${artifact}" '.operation_id // "absent"' 'absent'
    assert_not_contains "${artifact}" "${operation_id}"
  done

  # A matched error without an operation id simply omits the field.
  case_dir=$(new_case operation-id-missing)
  RUN_USER_COUNT=2 RUN_FAIL_ON_REQUEST=1 RUN_FAILURE_RESPONSE="$(known_error_response)" \
    run_script operation_id_missing "${case_dir}"
  artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_json "${artifact}" '.classification' 'idp_update_in_progress'
  assert_json "${artifact}" '.operation_id // "absent"' 'absent'
}

test_original_exit_status_is_preserved() {
  local status case_dir
  for status in 2 7 42; do
    case_dir=$(new_case "status-${status}")
    RUN_USER_COUNT=3 RUN_FAIL_ON_REQUEST=2 RUN_FAIL_STATUS="${status}" \
      RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
      run_script "status_${status}" "${case_dir}"

    assert_status "$(cat "${case_dir}/exit-status")" "${status}" "exit status passthrough"
    assert_json "${case_dir}/artifacts/${ARTIFACT_NAME}" '.exit_status' "${status}"
  done
}

test_artifact_write_failure_does_not_mask_the_failure() {
  local case_dir
  case_dir=$(new_case artifact-missing-dir)
  RUN_SKIP_ARTIFACT_DIR=true RUN_USER_COUNT=3 RUN_FAIL_ON_REQUEST=2 RUN_FAIL_STATUS=9 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script artifact_missing_dir "${case_dir}"
  assert_status "$(cat "${case_dir}/exit-status")" 9 "missing artifact directory"
  assert_contains "${case_dir}/output.log" "could not write the htpasswd failure diagnostics"
  assert_file_absent "${case_dir}/shared/runtime_env"

  # A path that is not a directory fails the write for an unprivileged and a
  # privileged test runner alike.
  case_dir=$(new_case artifact-not-a-dir)
  printf 'not a directory\n' > "${case_dir}/not-a-dir"
  RUN_USER_COUNT=3 RUN_FAIL_ON_REQUEST=2 RUN_FAIL_STATUS=9 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script artifact_not_a_dir "${case_dir}" ARTIFACT_DIR="${case_dir}/not-a-dir"
  assert_status "$(cat "${case_dir}/exit-status")" 9 "artifact path is not a directory"
  assert_contains "${case_dir}/output.log" "could not write the htpasswd failure diagnostics"
  assert_contains "${case_dir}/not-a-dir" "not a directory"

  case_dir=$(new_case artifact-unset-dir)
  RUN_USER_COUNT=3 RUN_FAIL_ON_REQUEST=2 RUN_FAIL_STATUS=9 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script artifact_unset_dir "${case_dir}" ARTIFACT_DIR=""
  assert_status "$(cat "${case_dir}/exit-status")" 9 "unset artifact directory"
  assert_contains "${case_dir}/output.log" "ARTIFACT_DIR is unset"
}

test_failure_does_not_resend_requests() {
  local case_dir
  case_dir=$(new_case no-duplicate-sends)
  RUN_USER_COUNT=6 RUN_FAIL_ON_REQUEST=4 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script no_duplicate_sends "${case_dir}"

  # Four requests in total: three successes and the one that failed. The step
  # neither retries the failed request nor continues with the remaining users.
  assert_post_count "${case_dir}" 4
  [[ "$(wc -l < "${case_dir}/state/post-bodies")" == "4" ]] ||
    fail "expected exactly 4 request bodies to have been sent"
  local usernames
  usernames=$(jq -r '.username' "${case_dir}/state/post-bodies" | tr '\n' ',')
  [[ "${usernames}" == "testuser-1,testuser-2,testuser-3,testuser-4," ]] ||
    fail "expected one request per user in order, got '${usernames}'"
  assert_json "${case_dir}/artifacts/${ARTIFACT_NAME}" '.failed_request_ordinal' '4'
}

test_credentials_never_reach_the_artifact() {
  local case_dir artifact password
  case_dir=$(new_case credential-suppression)
  RUN_USER_COUNT=3 RUN_FAIL_ON_REQUEST=3 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script credential_suppression "${case_dir}"

  artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_json "${artifact}" '.classification' 'idp_update_in_progress'
  # Every generated password that the step actually sent must be absent from
  # the retained artifacts, as must the login token.
  while read -r password; do
    [[ -n "${password}" ]] || continue
    assert_tree_lacks "${case_dir}/artifacts" "${password}"
  done < <(jq -r '.password' "${case_dir}/state/post-bodies")
  assert_tree_lacks "${case_dir}/artifacts" "HTPasswd_"
  assert_tree_lacks "${case_dir}/artifacts" "${PLACEHOLDER_OCM_TOKEN}"
  # Nothing new prints a password or the login token to the step log either.
  assert_not_contains "${case_dir}/output.log" "HTPasswd_"
  assert_not_contains "${case_dir}/output.log" "${PLACEHOLDER_OCM_TOKEN}"
  # Nothing but the allowlisted keys is retained.
  local keys
  keys=$(jq -r 'keys_unsorted | sort | join(",")' "${artifact}")
  [[ "${keys}" == "classification,error_code,error_reason,exit_status,failed_request_ordinal,failed_request_seconds,operation_id,requested_user_count,schema_version,seconds_since_previous_success,step,succeeded_request_count" ]] ||
    fail "unexpected artifact keys: ${keys}"
}

test_hostile_response_content_is_not_copied() {
  local case_dir artifact
  case_dir=$(new_case hostile-response)
  RUN_USER_COUNT=2 RUN_FAIL_ON_REQUEST=1 \
    RUN_FAILURE_RESPONSE="$(jq -nc --arg code "${KNOWN_CODE}" \
      '{kind:"Error",id:"409",code:$code,reason:"Another IDP update in progress. Please try again later ATTACKER_MARKER password=SECRET_MARKER",operation_id:"123e4567-e89b-42d3-a456-426614174000"}')" \
    run_script hostile_response "${case_dir}"

  artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  # The reason does not match the allowlist exactly, so nothing from it is kept
  # and the operation id is dropped along with it.
  assert_json "${artifact}" '.classification' 'unknown'
  assert_json "${artifact}" '.error_reason' 'unknown'
  assert_json "${artifact}" '.operation_id // "absent"' 'absent'
  assert_tree_lacks "${case_dir}/artifacts" "ATTACKER_MARKER"
  assert_tree_lacks "${case_dir}/artifacts" "SECRET_MARKER"
}

test_oversized_response_is_bounded() {
  local case_dir artifact filler
  # Comfortably above the 65536 byte parse bound and below the single argument
  # length limit, so the body can be built on the command line.
  filler=$(head -c 100000 /dev/zero | tr '\0' 'A')
  case_dir=$(new_case oversized-response)
  RUN_USER_COUNT=2 RUN_FAIL_ON_REQUEST=1 \
    RUN_FAILURE_RESPONSE="$(jq -nc --arg code "${KNOWN_CODE}" --arg reason "${KNOWN_REASON}" --arg filler "${filler}" \
      '{kind:"Error",id:"409",code:$code,reason:$reason,filler:$filler,operation_id:"123e4567-e89b-42d3-a456-426614174000"}')" \
    run_script oversized_response "${case_dir}"

  artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_status "$(cat "${case_dir}/exit-status")" 1 "oversized response"
  # Guard the fixture itself: the oversized body must really have been served.
  [[ "$(wc -c < "${case_dir}/state/failure-response")" -gt 65536 ]] ||
    fail "the oversized response fixture was not built"
  assert_contains "${case_dir}/output.log" "AAAAAAAAAAAAAAAAAAAA"
  # Truncation makes the body unparseable, which is reported as unknown rather
  # than guessed at.
  assert_json "${artifact}" '.classification' 'unknown'
  assert_tree_lacks "${case_dir}/artifacts" "AAAAAAAAAAAAAAAAAAAA"
}

test_ambiguous_provenance_drops_the_operation_id() {
  local case_dir artifact
  case_dir=$(new_case ambiguous-provenance)
  RUN_USER_COUNT=2 RUN_FAIL_ON_REQUEST=1 \
    RUN_FAILURE_RESPONSE="$(printf '%s\n%s\n' \
      "$(known_error_response "${SAMPLE_OPERATION_ID}")" \
      '{"kind":"Error","code":"CLUSTERS-MGMT-500","reason":"other","operation_id":"00000000-0000-4000-8000-000000000000"}')" \
    run_script ambiguous_provenance "${case_dir}"

  artifact="${case_dir}/artifacts/${ARTIFACT_NAME}"
  assert_json "${artifact}" '.classification' 'unknown'
  assert_json "${artifact}" '.operation_id // "absent"' 'absent'
  assert_tree_lacks "${case_dir}/artifacts" "${SAMPLE_OPERATION_ID}"
}

test_xtrace_does_not_trace_the_failure_path() {
  local case_dir
  case_dir=$(new_case xtrace)
  RUN_BASH_FLAGS="-x" RUN_USER_COUNT=3 RUN_FAIL_ON_REQUEST=2 RUN_FAIL_STATUS=5 \
    RUN_FAILURE_RESPONSE="$(known_error_response "${SAMPLE_OPERATION_ID}")" \
    run_script xtrace "${case_dir}"

  assert_status "$(cat "${case_dir}/exit-status")" 5 "xtrace run"
  # The diagnostics ran with tracing off, so none of its internals were traced.
  assert_not_contains "${case_dir}/output.log" "+ jq -n"
  assert_not_contains "${case_dir}/output.log" "+ classify_response"
  assert_not_contains "${case_dir}/output.log" "+ printf '%s\\t%s\\t%s\\n'"
  # Tracing is restored once the diagnostics are done.
  assert_contains "${case_dir}/output.log" "+ exit 5"
  # The artifact is still produced and still free of credentials.
  assert_json "${case_dir}/artifacts/${ARTIFACT_NAME}" '.classification' 'idp_update_in_progress'
  assert_tree_lacks "${case_dir}/artifacts" "HTPasswd_"
}

test_ref_documentation_matches_the_artifact_name
test_success_path_is_unchanged
test_known_conflict_is_classified
test_known_conflict_on_stdout_is_classified
test_first_request_failure_has_no_previous_success_gap
test_failed_request_duration_is_measured
test_non_numeric_user_count_is_not_trusted
test_counters_follow_requests_not_the_loop_index
test_field_forgery_is_rejected
test_unrecognized_output_is_unknown unknown_code \
  '{"kind":"Error","id":"500","code":"CLUSTERS-MGMT-500","reason":"Internal server error","operation_id":"123e4567-e89b-42d3-a456-426614174000"}'
test_unrecognized_output_is_unknown unknown_reason \
  '{"kind":"Error","id":"409","code":"CLUSTERS-MGMT-409","reason":"Something else entirely","operation_id":"123e4567-e89b-42d3-a456-426614174000"}'
test_unrecognized_output_is_unknown unknown_kind \
  '{"kind":"HTPasswdUser","code":"CLUSTERS-MGMT-409","reason":"Another IDP update in progress. Please try again later"}'
test_unrecognized_output_is_unknown unknown_not_json 'connection reset by peer'
test_unrecognized_output_is_unknown unknown_empty ''
test_unrecognized_output_is_unknown unknown_json_array \
  '[{"kind":"Error","code":"CLUSTERS-MGMT-409","reason":"Another IDP update in progress. Please try again later"}]'
test_unrecognized_output_is_unknown unknown_non_string_code \
  '{"kind":"Error","code":409,"reason":"Another IDP update in progress. Please try again later"}'
test_operation_id_requires_a_uuid
test_original_exit_status_is_preserved
test_artifact_write_failure_does_not_mask_the_failure
test_failure_does_not_resend_requests
test_credentials_never_reach_the_artifact
test_hostile_response_content_is_not_copied
test_oversized_response_is_bounded
test_ambiguous_provenance_drops_the_operation_id
test_xtrace_does_not_trace_the_failure_path

echo "PASS: osd-ccs htpasswd multi-user failure diagnostics tests"
