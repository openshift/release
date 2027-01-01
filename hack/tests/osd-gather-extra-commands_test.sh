#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/osd/gather-extra/osd-gather-extra-commands.sh"
TEST_ROOT=$(mktemp -d)
cleanup() {
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

# Values the mocks hand to the command script that must never reach the outcome
# artifact: credentials from the assumed role, the log bucket, and the cluster
# identifiers that name the bucket prefix.
SECRET_ACCESS_KEY_SENTINEL=AWS_SECRET_ACCESS_KEY_SENTINEL
SESSION_TOKEN_SENTINEL=AWS_SESSION_TOKEN_SENTINEL
ACCESS_KEY_SENTINEL=AWS_ACCESS_KEY_ID_SENTINEL
BUCKET_SENTINEL=hive-logs-bucket-sentinel
CLUSTER_NAME_SENTINEL=cluster-name-sentinel
CLUSTER_ID_SENTINEL=cluster-id-sentinel
ACCOUNT_ID_SENTINEL=000000000000

# A cluster service version shaped like the one the jq filter in the command
# script selects on, so the fixture stays valid input for the real filter.
CSV_LIST_JSON='{"items":[{"metadata":{"name":"example-operator"},"spec":{"install":{"spec":{"deployments":[{"spec":{"template":{"spec":{"containers":[{"name":"example-operator-container"}]}}}}]}}}}]}'
CSV_FILTER_OUTPUT='example-operator: example-operator-container'

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local file="$1" expected="$2"
  [[ -f "${file}" ]] || fail "expected line '${expected}' but ${file} does not exist"
  if ! grep -Fqx -- "${expected}" "${file}"; then
    sed -n '1,40p' "${file}" >&2
    fail "expected line '${expected}' in ${file}"
  fi
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  [[ -f "${file}" ]] || fail "cannot check for '${unexpected}': ${file} does not exist"
  if grep -Fq -- "${unexpected}" "${file}"; then
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_status() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected status ${expected}, got ${actual}"
}

assert_line_count() {
  local file="$1" expected="$2"
  local actual
  actual=$(wc -l < "${file}")
  [[ "${actual// /}" == "${expected}" ]] || fail "expected ${expected} lines in ${file}, got ${actual// /}"
}

# The outcome artifact must stay a bounded set of "key=value" observations: no
# command output, no identifiers and no credentials.
assert_outcome_is_bounded_and_sanitized() {
  local scenario="$1" outcome="$2"
  [[ -f "${outcome}" ]] || fail "${scenario}: no outcome artifact was written"
  assert_line_count "${outcome}" 3
  local line
  while IFS= read -r line; do
    [[ "${line}" =~ ^(hive-logs|hive-log-files|operator-csv)=[a-z0-9-]+$ ]] \
      || fail "${scenario}: unexpected outcome line '${line}'"
  done < "${outcome}"
  local sentinel
  for sentinel in "${ACCESS_KEY_SENTINEL}" "${SECRET_ACCESS_KEY_SENTINEL}" \
    "${SESSION_TOKEN_SENTINEL}" "${BUCKET_SENTINEL}" "${CLUSTER_NAME_SENTINEL}" \
    "${CLUSTER_ID_SENTINEL}" "${ACCOUNT_ID_SENTINEL}" 's3://' 'arn:aws:iam:'; do
    assert_not_contains "${outcome}" "${sentinel}"
  done
}

make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  cat > "${mock_dir}/aws" <<EOF
#!/bin/bash
set -o nounset

if [[ "\${1:-}" == "sts" ]]; then
  printf '%s\t%s\t%s\n' '${ACCESS_KEY_SENTINEL}' '${SECRET_ACCESS_KEY_SENTINEL}' '${SESSION_TOKEN_SENTINEL}'
  exit 0
fi

# aws s3 cp --recursive <source> <destination>/
destination="\${!#}"
case "\${MOCK_HIVE_COPY}" in
  empty)
    exit 0
    ;;
  files)
    mkdir -p "\${destination}/hive"
    printf 'install log\n' > "\${destination}/hive/installer.log"
    printf 'provision log\n' > "\${destination}/hive/provision.log"
    exit 0
    ;;
  collides_with_outcome)
    mkdir -p "\${destination}/hive"
    printf 'provision log\n' > "\${destination}/hive/provision.log"
    printf 'downloaded content for ${BUCKET_SENTINEL}\n' > "\${destination}/gather-extra-outcome.txt"
    exit 0
    ;;
  removes_files)
    # Not something the real copy does: it stands in for anything that leaves
    # the directory holding fewer files than it did before.
    rm -f "\${destination}/seeded/earlier.log"
    exit 0
    ;;
  failed_partial)
    mkdir -p "\${destination}/hive"
    printf 'truncated install log\n' > "\${destination}/hive/installer.log"
    echo "fatal error: download interrupted for ${BUCKET_SENTINEL}" >&2
    exit "\${MOCK_HIVE_COPY_STATUS}"
    ;;
  failed)
    echo "fatal error: An error occurred (AccessDenied) when calling ListObjectsV2" >&2
    exit "\${MOCK_HIVE_COPY_STATUS}"
    ;;
esac
echo "unexpected MOCK_HIVE_COPY=\${MOCK_HIVE_COPY}" >&2
exit 99
EOF

  cat > "${mock_dir}/oc" <<EOF
#!/bin/bash
set -o nounset

printf 'oc\n' >> "\${MOCK_STATE_DIR}/oc-invocations"
case "\${MOCK_CSV}" in
  populated)
    printf '%s\n' '${CSV_LIST_JSON}'
    exit 0
    ;;
  none)
    printf '%s\n' '{"items":[]}'
    exit 0
    ;;
  forbidden)
    echo 'Error from server (Forbidden): clusterserviceversions.operators.coreos.com is forbidden' >&2
    exit "\${MOCK_CSV_STATUS}"
    ;;
esac
echo "unexpected MOCK_CSV=\${MOCK_CSV}" >&2
exit 99
EOF

  # Most cases do not need the real filter, so the mock reproduces only its
  # observable contract: one line per operator container, nothing for an empty
  # item list, and success on empty input. The real-jq cases below keep that
  # contract honest.
  cat > "${mock_dir}/jq" <<EOF
#!/bin/bash
set -o nounset

input=\$(cat)
if [[ "\${input}" == *'"example-operator"'* ]]; then
  printf '%s\n' '${CSV_FILTER_OUTPUT}'
fi
exit 0
EOF

  chmod +x "${mock_dir}"/*
}

run_script() {
  local scenario="$1" case_dir="$2"
  local mock_dir="${case_dir}/bin"
  mkdir -p "${mock_dir}" "${case_dir}/state" "${case_dir}/artifacts" \
    "${case_dir}/shared" "${case_dir}/profile" "${case_dir}/credentials"
  make_mocks "${mock_dir}"
  [[ "${RUN_REAL_JQ-false}" != true ]] || rm -f "${mock_dir}/jq"
  printf '%s' "${ACCOUNT_ID_SENTINEL}" > "${case_dir}/credentials/account_id"
  printf '%s' "${BUCKET_SENTINEL}" > "${case_dir}/credentials/bucket"
  printf '%s' "${CLUSTER_NAME_SENTINEL}" > "${case_dir}/shared/cluster-name"
  printf '%s' "${CLUSTER_ID_SENTINEL}" > "${case_dir}/shared/cluster-id"

  # The script reads the mounted credentials from an absolute path, so the test
  # runs it through a stand-in: a copy with that one path rewritten to the
  # fixture directory. Nothing else about the script changes.
  local script_body
  script_body=$(< "${COMMAND_SCRIPT}")
  printf '%s\n' "${script_body//\/var\/run\/hcm-job-logs-s3-bucket-storage/${case_dir}/credentials}" \
    > "${case_dir}/commands.sh"

  local status=0
  env \
    PATH="${mock_dir}:${PATH}" \
    ARTIFACT_DIR="${case_dir}/artifacts" \
    SHARED_DIR="${case_dir}/shared" \
    CLUSTER_PROFILE_DIR="${case_dir}/profile" \
    MOCK_STATE_DIR="${case_dir}/state" \
    MOCK_HIVE_COPY="${RUN_HIVE_COPY}" \
    MOCK_HIVE_COPY_STATUS="${RUN_HIVE_COPY_STATUS-1}" \
    MOCK_CSV="${RUN_CSV}" \
    MOCK_CSV_STATUS="${RUN_CSV_STATUS-1}" \
    bash "${case_dir}/commands.sh" < /dev/null > "${case_dir}/output.log" 2>&1 || status=$?
  printf '%s' "${status}" > "${case_dir}/status"
  # Whatever the step logged, the credentials the mocks supplied stay out of it.
  local sentinel
  for sentinel in "${ACCESS_KEY_SENTINEL}" "${SECRET_ACCESS_KEY_SENTINEL}" \
    "${SESSION_TOKEN_SENTINEL}"; do
    assert_not_contains "${case_dir}/output.log" "${sentinel}"
  done
}

# scenario, hive copy behavior, csv behavior, expected exit status,
# expected hive outcome, expected file count, expected csv outcome
test_outcome() {
  local scenario="$1" expected_status="$4"
  local expected_hive="$5" expected_files="$6" expected_csv="$7"
  local RUN_HIVE_COPY="$2" RUN_CSV="$3"
  local case_dir="${TEST_ROOT}/${scenario}"
  local outcome="${case_dir}/artifacts/gather-extra-outcome.txt"

  run_script "${scenario}" "${case_dir}"

  assert_status "$(cat "${case_dir}/status")" "${expected_status}" "${scenario}"
  assert_outcome_is_bounded_and_sanitized "${scenario}" "${outcome}"
  assert_contains "${outcome}" "hive-logs=${expected_hive}"
  assert_contains "${outcome}" "hive-log-files=${expected_files}"
  assert_contains "${outcome}" "operator-csv=${expected_csv}"
}

# The reported failure mode: the copy reported success, nothing arrived, and the
# operator list was then denied. Both halves have to be distinguishable.
test_empty_download_then_denied_csv() {
  test_outcome empty_download_denied_csv empty forbidden 1 downloaded-no-files 0 failed
  local artifacts="${TEST_ROOT}/empty_download_denied_csv/artifacts"
  [[ -f "${artifacts}/operator-shas.txt" ]] \
    || fail "empty_download_denied_csv: operator-shas.txt was not created"
  [[ ! -s "${artifacts}/operator-shas.txt" ]] \
    || fail "empty_download_denied_csv: operator-shas.txt should be empty"
}

test_collected_download_and_operator_list() {
  test_outcome collected_download files populated 0 collected 2 success
  local artifacts="${TEST_ROOT}/collected_download/artifacts"
  assert_contains "${artifacts}/operator-shas.txt" "${CSV_FILTER_OUTPUT}"
  [[ -f "${artifacts}/hive/installer.log" ]] \
    || fail "collected_download: the Hive logs were not copied"
}

# A download that failed after writing part of its output is still a failure,
# and the count stays an honest local observation of what landed.
test_failed_download_with_partial_files() {
  test_outcome failed_download_partial failed_partial populated 1 download-failed 1 not-reached
  local case_dir="${TEST_ROOT}/failed_download_partial"
  [[ ! -f "${case_dir}/state/oc-invocations" ]] \
    || fail "failed_download_partial: the operator list ran after the copy failed"
  [[ ! -e "${case_dir}/artifacts/operator-shas.txt" ]] \
    || fail "failed_download_partial: operator-shas.txt was created after the copy failed"
}

test_failed_download_without_files() {
  test_outcome failed_download failed populated 1 download-failed 0 not-reached
}

# The copy failing must still end the step with the status the copy returned.
test_failed_download_preserves_exit_status() {
  local scenario=failed_download_status_2
  local case_dir="${TEST_ROOT}/${scenario}"
  local RUN_HIVE_COPY=failed RUN_HIVE_COPY_STATUS=2 RUN_CSV=populated
  run_script "${scenario}" "${case_dir}"
  local outcome="${case_dir}/artifacts/gather-extra-outcome.txt"
  assert_status "$(cat "${case_dir}/status")" 2 "${scenario}"
  assert_outcome_is_bounded_and_sanitized "${scenario}" "${outcome}"
  assert_contains "${outcome}" "hive-logs=download-failed"
  assert_contains "${outcome}" "operator-csv=not-reached"
}

test_empty_operator_list_from_cluster_without_operators() {
  test_outcome empty_csv files none 0 collected 2 empty
}

# A denied operator list must not discard what the copy already established.
test_denied_csv_preserves_earlier_outcome() {
  local scenario=denied_csv_status_3
  local case_dir="${TEST_ROOT}/${scenario}"
  local RUN_HIVE_COPY=files RUN_CSV=forbidden RUN_CSV_STATUS=3
  run_script "${scenario}" "${case_dir}"
  local outcome="${case_dir}/artifacts/gather-extra-outcome.txt"
  assert_status "$(cat "${case_dir}/status")" 3 "${scenario}"
  assert_outcome_is_bounded_and_sanitized "${scenario}" "${outcome}"
  assert_contains "${outcome}" "hive-logs=collected"
  assert_contains "${outcome}" "hive-log-files=2"
  assert_contains "${outcome}" "operator-csv=failed"
}

seed_artifact_dir() {
  local case_dir="$1"
  mkdir -p "${case_dir}/artifacts/seeded"
  printf 'earlier artifact\n' > "${case_dir}/artifacts/seeded/earlier.log"
  printf 'another earlier artifact\n' > "${case_dir}/artifacts/seeded/earlier-too.log"
}

# The count describes what this copy added, so files another collector already
# put in the artifact directory must not be reported as Hive logs.
test_count_excludes_files_present_before_the_copy() {
  local scenario=seeded_artifacts_empty_download
  local case_dir="${TEST_ROOT}/${scenario}"
  seed_artifact_dir "${case_dir}"
  test_outcome "${scenario}" empty populated 0 downloaded-no-files 0 success

  scenario=seeded_artifacts_collected_download
  case_dir="${TEST_ROOT}/${scenario}"
  seed_artifact_dir "${case_dir}"
  test_outcome "${scenario}" files populated 0 collected 2 success
}

# A directory that shrank during the copy is reported as no files collected
# rather than as a negative count.
test_count_never_goes_negative() {
  local scenario=seeded_artifacts_removed_during_download
  local case_dir="${TEST_ROOT}/${scenario}"
  seed_artifact_dir "${case_dir}"
  test_outcome "${scenario}" removes_files populated 0 downloaded-no-files 0 success
}

# The copy lands in the same directory as the record, so an object carrying the
# record's own name must be replaced rather than appended to: the artifact stays
# the bounded vocabulary and never carries downloaded content.
test_downloaded_object_cannot_collide_with_the_record() {
  local scenario=outcome_name_collision
  local case_dir="${TEST_ROOT}/${scenario}"
  test_outcome "${scenario}" collides_with_outcome populated 0 collected 2 success
  local outcome="${case_dir}/artifacts/gather-extra-outcome.txt"
  assert_not_contains "${outcome}" 'downloaded content'
  assert_not_contains "${outcome}" "${BUCKET_SENTINEL}"
}

# Recording an observation is best effort: a record that cannot be written must
# not turn a step that otherwise succeeded into a failure. The artifact path is
# occupied by a directory so that the write fails for any user, including root.
test_unwritable_outcome_artifact_preserves_success() {
  local scenario=outcome_write_failure
  local case_dir="${TEST_ROOT}/${scenario}"
  local RUN_HIVE_COPY=files RUN_CSV=populated
  mkdir -p "${case_dir}/artifacts/gather-extra-outcome.txt"
  run_script "${scenario}" "${case_dir}"
  assert_status "$(cat "${case_dir}/status")" 0 "${scenario}"
  assert_contains "${case_dir}/artifacts/operator-shas.txt" "${CSV_FILTER_OUTPUT}"
  [[ -f "${case_dir}/artifacts/hive/installer.log" ]] \
    || fail "${scenario}: the Hive logs were not copied"
}

# When the operator list cannot be written either, the step ends with the status
# that redirection failure already produced before this change.
test_unwritable_artifacts_preserve_failure_status() {
  local scenario=all_writes_failure
  local case_dir="${TEST_ROOT}/${scenario}"
  local RUN_HIVE_COPY=files RUN_CSV=populated
  mkdir -p "${case_dir}/artifacts/gather-extra-outcome.txt" \
    "${case_dir}/artifacts/operator-shas.txt"
  run_script "${scenario}" "${case_dir}"
  assert_status "$(cat "${case_dir}/status")" 1 "${scenario}"
  [[ -f "${case_dir}/state/oc-invocations" ]] \
    || fail "${scenario}: the operator list was skipped"
}

# The cases above stand the filter in the command script up on a mock, so these
# two run the step with the real jq to keep the mock and its fixtures honest.
# Skipped when jq is not installed; the mocked cases cover the behavior anyway.
test_real_jq_filter_lists_operators() {
  local scenario=real_jq_populated
  local case_dir="${TEST_ROOT}/${scenario}"
  if ! command -v jq > /dev/null; then
    echo "SKIP: ${scenario} needs jq installed" >&2
    return 0
  fi
  local RUN_HIVE_COPY=files RUN_CSV=populated RUN_REAL_JQ=true
  run_script "${scenario}" "${case_dir}"
  local outcome="${case_dir}/artifacts/gather-extra-outcome.txt"
  assert_status "$(cat "${case_dir}/status")" 0 "${scenario}"
  assert_outcome_is_bounded_and_sanitized "${scenario}" "${outcome}"
  assert_contains "${outcome}" "operator-csv=success"
  assert_contains "${case_dir}/artifacts/operator-shas.txt" "${CSV_FILTER_OUTPUT}"
  assert_line_count "${case_dir}/artifacts/operator-shas.txt" 1
}

test_real_jq_filter_on_cluster_without_operators() {
  local scenario=real_jq_none
  local case_dir="${TEST_ROOT}/${scenario}"
  if ! command -v jq > /dev/null; then
    echo "SKIP: ${scenario} needs jq installed" >&2
    return 0
  fi
  local RUN_HIVE_COPY=files RUN_CSV=none RUN_REAL_JQ=true
  run_script "${scenario}" "${case_dir}"
  local outcome="${case_dir}/artifacts/gather-extra-outcome.txt"
  assert_status "$(cat "${case_dir}/status")" 0 "${scenario}"
  assert_contains "${outcome}" "operator-csv=empty"
  [[ ! -s "${case_dir}/artifacts/operator-shas.txt" ]] \
    || fail "${scenario}: expected an empty operator list"
}

test_empty_download_then_denied_csv
test_collected_download_and_operator_list
test_failed_download_with_partial_files
test_failed_download_without_files
test_failed_download_preserves_exit_status
test_empty_operator_list_from_cluster_without_operators
test_denied_csv_preserves_earlier_outcome
test_count_excludes_files_present_before_the_copy
test_count_never_goes_negative
test_downloaded_object_cannot_collide_with_the_record
test_unwritable_outcome_artifact_preserves_success
test_unwritable_artifacts_preserve_failure_status
test_real_jq_filter_lists_operators
test_real_jq_filter_on_cluster_without_operators

echo "PASS: osd gather-extra outcome artifact tests"
