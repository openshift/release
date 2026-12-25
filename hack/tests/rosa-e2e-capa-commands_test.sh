#!/bin/bash

# Behavioral tests for the rosa-e2e-capa step's runtime clone diagnostics.
#
# Every external command the step runs is mocked and the step runs with a PATH
# that contains nothing but those mocks and a small set of real coreutils, so
# the tests never touch the network, a cluster, DNS or any credential.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/e2e/capa/rosa-e2e-capa-commands.sh"
ORIGINAL_PATH="${PATH}"
BASH_BIN=$(command -v bash)
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT

# Real tools the step itself needs; everything else on PATH is a mock.
REAL_TOOLS=(awk tr mkdir mktemp head od rm tee timeout sleep)
# The step's own probe deadline, which the tests must not have to configure.
PROBE_TIMEOUT_SECONDS=5
# No case may take longer than this; an unbounded probe must fail, not hang CI.
CASE_TIMEOUT_SECONDS=60

# Set by run_script for the assertions that follow it.
CASE_STATUS=0
CASE_LOG=""
CASE_DIAGNOSTICS=""
CASE_STATE_DIR=""
CASE_ARTIFACT_DIR=""

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

count_lines() {
  local file="$1"
  [[ -f "${file}" ]] || { printf '0'; return 0; }
  grep -c '' "${file}" || true
}

assert_status() {
  local expected="$1" description="$2"
  [[ "${CASE_STATUS}" == "${expected}" ]] ||
    fail "${description}: expected exit status ${expected}, got ${CASE_STATUS}"
}

assert_contains() {
  local file="$1" expected="$2"
  [[ -f "${file}" ]] || fail "expected file ${file} to exist"
  if ! grep -Fq -- "${expected}" "${file}"; then
    sed -n '1,80p' "${file}" >&2
    fail "expected '${expected}' in ${file}"
  fi
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  [[ -f "${file}" ]] || fail "expected file ${file} to exist"
  if grep -Fq -- "${unexpected}" "${file}"; then
    sed -n '1,80p' "${file}" >&2
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_no_diagnostics_file() {
  local description="$1"
  [[ ! -e "${CASE_DIAGNOSTICS}" ]] ||
    fail "${description}: did not expect a diagnostics artifact at ${CASE_DIAGNOSTICS}"
}

# Asserts the exact lookups the step performed, newline separated, so a probe
# of the wrong database or an extra probe is caught rather than just counted.
assert_probe_calls() {
  local expected="$1" actual=""
  local file="${CASE_STATE_DIR}/getent-calls"
  [[ ! -f "${file}" ]] || actual=$(cat "${file}")
  [[ "${actual}" == "${expected}" ]] ||
    fail "expected lookups '${expected}', got '${actual}'"
}

assert_clone_attempts() {
  local expected="$1" actual=0
  local file="${CASE_STATE_DIR}/git-calls"
  [[ ! -f "${file}" ]] || actual=$(grep -c '^clone ' "${file}" || true)
  [[ "${actual}" == "${expected}" ]] ||
    fail "expected ${expected} clone attempts, got ${actual}"
}

# The artifact is published publicly, so hold it to a strict shape: comments, or
# a known key set whose values are single sanitized tokens. Anything else - an
# address, a resolver line, a URL, a credential, raw command output - fails here.
assert_artifact_shape() {
  local line lines
  local allowed='^(schema_version|clone_exit_code|dns_probe_target|dns_probe_timeout_seconds|dns_probe_lookup|dns_probe_lookup_ipv4)=[A-Za-z0-9._-]+$'
  [[ -f "${CASE_DIAGNOSTICS}" ]] || fail "expected a diagnostics artifact at ${CASE_DIAGNOSTICS}"
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    [[ "${line}" != '#'* ]] || continue
    [[ "${line}" =~ ${allowed} ]] || fail "unexpected diagnostics line: ${line}"
  done < "${CASE_DIAGNOSTICS}"
  lines=$(count_lines "${CASE_DIAGNOSTICS}")
  [[ "${lines}" -le 14 ]] || fail "diagnostics artifact should stay small, got ${lines} lines"
}

write_mock() {
  local path="$1"
  cat > "${path}"
  chmod 0755 "${path}"
}

omits_tool() {
  local tool="$1" omitted
  for omitted in ${RUN_OMIT_TOOLS}; do
    [[ "${omitted}" != "${tool}" ]] || return 0
  done
  return 1
}

make_mocks() {
  local mock_dir="$1" tool real
  mkdir -p "${mock_dir}"

  for tool in "${REAL_TOOLS[@]}"; do
    ! omits_tool "${tool}" || continue
    real=$(PATH="${ORIGINAL_PATH}" command -v "${tool}") ||
      fail "required tool '${tool}' is not available"
    ln -sf "${real}" "${mock_dir}/${tool}"
  done

  # Credentials are read from absolute secret mount paths; serve a sentinel for
  # those reads only and defer to the real tool for anything else.
  omits_tool cat || write_mock "${mock_dir}/cat" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == /var/run/rosa-* ]]; then
  printf '%s\n' 'MOCK_CREDENTIAL_SENTINEL'
  exit 0
fi
exec "$(PATH="${ORIGINAL_PATH}" command -v cat)" "$@"
EOF

  omits_tool grep || write_mock "${mock_dir}/grep" <<'EOF'
#!/bin/bash
if [[ "${2:-}" == /var/run/rosa-* ]]; then
  printf '%s = MOCK_CREDENTIAL_SENTINEL\n' "${1}"
  exit 0
fi
exec "$(PATH="${ORIGINAL_PATH}" command -v grep)" "$@"
EOF

  # A failing clone prints an address, a search domain and a sentinel on stderr:
  # none of it may reach the artifact.
  omits_tool git || write_mock "${mock_dir}/git" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/git-calls"
if [[ "${1:-}" != "clone" ]]; then
  exit 0
fi
if [[ "${MOCK_CLONE_EXIT}" != "0" ]]; then
  echo "fatal: unable to access GIT_STDERR_SENTINEL: could not resolve host" >&2
  echo "fatal: resolver 192.0.2.13, search mock.internal.invalid" >&2
  exit "${MOCK_CLONE_EXIT}"
fi
mkdir -p "${@: -1}"
exit 0
EOF

  omits_tool python3 || write_mock "${mock_dir}/python3" <<'EOF'
#!/bin/bash
printf 'mock python invoked\n'
exit 0
EOF

  omits_tool jq || write_mock "${mock_dir}/jq" <<'EOF'
#!/bin/bash
printf 'jq-1.7.1\n'
exit 0
EOF

  omits_tool helm || write_mock "${mock_dir}/helm" <<'EOF'
#!/bin/bash
printf 'v3.17.3+mock\n'
exit 0
EOF

  # Prints an address on success so the tests can prove probe output is
  # discarded rather than copied into the artifact.
  omits_tool getent || write_mock "${mock_dir}/getent" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/getent-calls"
case "${MOCK_DNS_SCENARIO}" in
  resolved)
    printf '192.0.2.34 STREAM github.com\n'
    exit 0
    ;;
  hang)
    sleep 120
    ;;
  hang_first)
    [[ "${1}" != "ahosts" ]] || sleep 120
    exit 2
    ;;
  killed)
    kill -KILL $$
    ;;
  bad_database)
    exit 1
    ;;
  tool_error)
    exit 127
    ;;
esac
exit 2
EOF
}

# Runs the step script in a hermetic environment. Scenario inputs come from the
# RUN_* variables, which reset_run_env seeds before each case.
run_script() {
  local case_name="$1"
  local case_dir="${TEST_ROOT}/${case_name}"
  local mock_dir="${case_dir}/bin"
  local artifact_dir="${case_dir}/artifacts"
  local status=0
  local -a trace_args=()

  [[ "${RUN_TRACE}" != "true" ]] || trace_args=(-x)

  rm -rf "${case_dir}"
  mkdir -p "${mock_dir}" "${case_dir}/state" "${case_dir}/tmp" "${artifact_dir}" "${case_dir}/shared"
  make_mocks "${mock_dir}"

  CASE_STATE_DIR="${case_dir}/state"
  CASE_LOG="${case_dir}/output.log"
  CASE_DIAGNOSTICS="${artifact_dir}/clone-dns-diagnostics.txt"

  # A directory where the artifact file belongs makes the write fail for any
  # user, including root.
  [[ "${RUN_BLOCK_ARTIFACT_WRITE}" != "true" ]] || mkdir -p "${CASE_DIAGNOSTICS}"
  [[ "${RUN_ARTIFACT_DIR_STATE}" != "empty" ]] || artifact_dir=""
  [[ "${RUN_ARTIFACT_DIR_STATE}" != "missing" ]] || artifact_dir="${case_dir}/absent-artifacts"
  # Record the directory the step actually receives, after the scenario tweaks.
  CASE_ARTIFACT_DIR="${artifact_dir}"

  timeout "${CASE_TIMEOUT_SECONDS}" env -i \
    PATH="${mock_dir}" \
    HOME="${case_dir}" \
    TMPDIR="${case_dir}/tmp" \
    ORIGINAL_PATH="${ORIGINAL_PATH}" \
    MOCK_STATE_DIR="${CASE_STATE_DIR}" \
    MOCK_CLONE_EXIT="${RUN_CLONE_EXIT}" \
    MOCK_DNS_SCENARIO="${RUN_DNS_SCENARIO}" \
    MOCK_ENVIRONMENT_SENTINEL=MOCK_ENV_SENTINEL \
    ARTIFACT_DIR="${artifact_dir}" \
    SHARED_DIR="${case_dir}/shared" \
    ROSA_HCP_E2E_REPO="${RUN_REPO}" \
    ROSA_HCP_E2E_BRANCH=main \
    DEPLOYMENT_MODE=standalone \
    TEST_SUITE=--list \
    OPENSHIFT_VERSION="" \
    CHANNEL_GROUP="" \
    "${BASH_BIN}" ${trace_args[@]+"${trace_args[@]}"} "${COMMAND_SCRIPT}" \
    < /dev/null > "${CASE_LOG}" 2>&1 || status=$?

  [[ "${status}" != "124" ]] ||
    fail "${case_name}: the step did not finish within ${CASE_TIMEOUT_SECONDS}s"
  CASE_STATUS="${status}"
}

reset_run_env() {
  RUN_CLONE_EXIT=0
  RUN_DNS_SCENARIO=resolved
  RUN_OMIT_TOOLS=""
  RUN_BLOCK_ARTIFACT_WRITE=false
  RUN_ARTIFACT_DIR_STATE=present
  RUN_TRACE=false
  RUN_REPO="https://github.com/stolostron/rosa-hcp-e2e-test"
}

test_successful_clone_writes_no_artifact_and_runs_no_probe() {
  reset_run_env
  run_script success

  assert_status 0 "successful clone"
  assert_contains "${CASE_LOG}" "Tests complete."
  assert_not_contains "${CASE_LOG}" "clone-dns-diagnostics.txt"
  assert_no_diagnostics_file "successful clone"
  assert_probe_calls ""
  assert_clone_attempts 1
}

test_clone_failure_preserves_exit_code() {
  local clone_exit="$1"
  reset_run_env
  RUN_CLONE_EXIT="${clone_exit}"
  RUN_DNS_SCENARIO=unresolved
  run_script "clone_failure_${clone_exit}"

  assert_status "${clone_exit}" "failed clone with exit ${clone_exit}"
  # The clone is attempted exactly once and nothing downstream of it runs.
  assert_clone_attempts 1
  assert_not_contains "${CASE_LOG}" "Installing Python requirements"
  assert_not_contains "${CASE_LOG}" "Running rosa-hcp-e2e tests"
  # The log points at the artifact so a reader of the build log can find it.
  assert_contains "${CASE_LOG}" "Wrote clone-dns-diagnostics.txt"

  assert_contains "${CASE_DIAGNOSTICS}" "clone_exit_code=${clone_exit}"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_target=github.com"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_timeout_seconds=${PROBE_TIMEOUT_SECONDS}"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup=unresolved"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup_ipv4=unresolved"
  # The artifact must say the lookups are a later snapshot, not a cause.
  assert_contains "${CASE_DIAGNOSTICS}" "not proof of the"
  assert_probe_calls "ahosts github.com
ahostsv4 github.com"
  assert_artifact_shape
}

test_successful_probe_reports_resolved_without_addresses() {
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_DNS_SCENARIO=resolved
  run_script probe_resolved

  assert_status 128 "failed clone with resolvable host"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup=resolved"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup_ipv4=resolved"
  assert_not_contains "${CASE_DIAGNOSTICS}" "192.0.2.34"
  assert_artifact_shape
}

test_hanging_lookup_times_out_without_blocking_the_other_probe() {
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_DNS_SCENARIO=hang_first
  run_script probe_timeout

  assert_status 128 "failed clone with a hanging resolver"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup=timeout"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup_ipv4=unresolved"
  assert_artifact_shape
}

test_killed_lookup_is_reported_as_timeout() {
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_DNS_SCENARIO=killed
  run_script probe_killed

  assert_status 128 "failed clone with a killed lookup"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup=timeout"
  assert_artifact_shape
}

test_unusable_lookup_is_reported_as_unavailable() {
  local case_name="$1" scenario="$2"
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_DNS_SCENARIO="${scenario}"
  run_script "${case_name}"

  assert_status 128 "failed clone with an unusable lookup (${scenario})"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup=unavailable"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup_ipv4=unavailable"
  assert_artifact_shape
}

test_missing_probe_tool_is_reported_as_unavailable() {
  local tool="$1"
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_OMIT_TOOLS="${tool}"
  run_script "probe_without_${tool}"

  assert_status 128 "failed clone without ${tool}"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup=unavailable"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup_ipv4=unavailable"
  assert_probe_calls ""
  assert_artifact_shape
}

test_unwritable_artifact_path_preserves_exit_code() {
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_DNS_SCENARIO=unresolved
  RUN_BLOCK_ARTIFACT_WRITE=true
  run_script artifact_write_failure

  assert_status 128 "failed clone with an unwritable artifact path"
  [[ -d "${CASE_DIAGNOSTICS}" ]] || fail "expected the blocked artifact path to stay a directory"
  # The failed write must stay silent rather than print the path to the log.
  assert_not_contains "${CASE_LOG}" "clone-dns-diagnostics.txt"
}

test_unusable_artifact_dir_preserves_exit_code() {
  local case_name="$1" state="$2"
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_ARTIFACT_DIR_STATE="${state}"
  run_script "${case_name}"

  assert_status 128 "failed clone with ${state} artifact directory"
  assert_probe_calls ""
}

test_other_clone_target_is_neither_probed_nor_named() {
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_REPO="https://mirror.internal.invalid/org/rosa-hcp-e2e-test"
  run_script other_target

  assert_status 128 "failed clone against another host"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_target=not-applicable"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup=skipped"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup_ipv4=skipped"
  assert_not_contains "${CASE_DIAGNOSTICS}" "internal.invalid"
  assert_probe_calls ""
  assert_artifact_shape
}

test_github_url_variant_is_recognized() {
  local case_name="$1" repo="$2"
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_DNS_SCENARIO=unresolved
  RUN_REPO="${repo}"
  run_script "${case_name}"

  assert_status 128 "failed clone from ${case_name}"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_target=github.com"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup=unresolved"
  assert_not_contains "${CASE_DIAGNOSTICS}" "stolostron"
  assert_not_contains "${CASE_DIAGNOSTICS}" "MOCK_URL_PASSWORD"
  assert_artifact_shape
}

test_xtrace_changes_neither_the_artifact_nor_the_exit_code() {
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_DNS_SCENARIO=unresolved
  RUN_TRACE=true
  run_script xtrace

  assert_status 128 "failed clone under xtrace"
  # Tracing really was on, and the step still shields the credential reads.
  assert_contains "${CASE_LOG}" "+ "
  assert_not_contains "${CASE_LOG}" "MOCK_CREDENTIAL_SENTINEL"
  # Trace output goes to the log, never into the artifact.
  assert_not_contains "${CASE_DIAGNOSTICS}" "+ "
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_lookup=unresolved"
  assert_artifact_shape
}

# The step already echoes and clones the configured URL before these
# diagnostics exist, so under xtrace those pre-existing checkout lines carry it.
# The new failure-only diagnostics must add nothing on top of them: no trace of
# the raw URL and no trace of the artifact directory anywhere.
test_xtrace_diagnostics_trace_no_raw_repo_or_artifact_dir() {
  local filtered
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_DNS_SCENARIO=unresolved
  RUN_TRACE=true
  RUN_REPO="https://ci-user:MOCK_URL_PASSWORD@github.com/stolostron/rosa-hcp-e2e-test"
  run_script xtrace_sensitive_url

  assert_status 128 "failed clone under xtrace with a sensitive URL"
  assert_contains "${CASE_DIAGNOSTICS}" "dns_probe_target=github.com"

  # Baseline: the pre-existing checkout really does emit the URL, so the filter
  # below removes something rather than passing vacuously.
  assert_contains "${CASE_LOG}" "Cloning https://ci-user:MOCK_URL_PASSWORD@github.com"

  # Everything except those pre-existing checkout lines.
  filtered="${CASE_STATE_DIR}/filtered.log"
  grep -v -e '^Cloning ' -e "^+ echo 'Cloning " -e '^+ git clone ' "${CASE_LOG}" \
    > "${filtered}" || true
  assert_contains "${filtered}" "+ "
  assert_not_contains "${filtered}" "MOCK_URL_PASSWORD"
  assert_not_contains "${filtered}" "ci-user"
  assert_not_contains "${filtered}" "stolostron"

  # The artifact directory is never traced, not even by the pre-existing lines.
  assert_not_contains "${CASE_LOG}" "${CASE_ARTIFACT_DIR}"
}

test_artifact_leaks_no_sensitive_data() {
  reset_run_env
  RUN_CLONE_EXIT=128
  RUN_DNS_SCENARIO=unresolved
  run_script no_leak

  assert_status 128 "failed clone leak check"
  # Credentials, raw Git output, addresses, resolver and search-domain data,
  # environment values and the clone URL must all be absent.
  assert_not_contains "${CASE_DIAGNOSTICS}" "MOCK_CREDENTIAL_SENTINEL"
  assert_not_contains "${CASE_DIAGNOSTICS}" "GIT_STDERR_SENTINEL"
  assert_not_contains "${CASE_DIAGNOSTICS}" "MOCK_ENV_SENTINEL"
  assert_not_contains "${CASE_DIAGNOSTICS}" "192.0.2.13"
  assert_not_contains "${CASE_DIAGNOSTICS}" "mock.internal.invalid"
  assert_not_contains "${CASE_DIAGNOSTICS}" "nameserver"
  assert_not_contains "${CASE_DIAGNOSTICS}" "search "
  assert_not_contains "${CASE_DIAGNOSTICS}" "https://"
  assert_not_contains "${CASE_DIAGNOSTICS}" "/var/run/"
  assert_artifact_shape
}

test_successful_clone_writes_no_artifact_and_runs_no_probe
test_clone_failure_preserves_exit_code 128
test_clone_failure_preserves_exit_code 1
test_successful_probe_reports_resolved_without_addresses
test_hanging_lookup_times_out_without_blocking_the_other_probe
test_killed_lookup_is_reported_as_timeout
test_unusable_lookup_is_reported_as_unavailable probe_bad_database bad_database
test_unusable_lookup_is_reported_as_unavailable probe_tool_error tool_error
test_missing_probe_tool_is_reported_as_unavailable getent
test_missing_probe_tool_is_reported_as_unavailable timeout
test_unwritable_artifact_path_preserves_exit_code
test_unusable_artifact_dir_preserves_exit_code artifact_dir_empty empty
test_unusable_artifact_dir_preserves_exit_code artifact_dir_missing missing
test_other_clone_target_is_neither_probed_nor_named
test_github_url_variant_is_recognized scp_style_url \
  "git@GitHub.com:stolostron/rosa-hcp-e2e-test.git"
test_github_url_variant_is_recognized userinfo_url \
  "https://ci-user:MOCK_URL_PASSWORD@github.com:443/stolostron/rosa-hcp-e2e-test"
test_xtrace_changes_neither_the_artifact_nor_the_exit_code
test_xtrace_diagnostics_trace_no_raw_repo_or_artifact_dir
test_artifact_leaks_no_sensitive_data

echo "PASS: rosa-e2e-capa runtime clone diagnostics tests"
