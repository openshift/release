#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/github/downstream-sync/github-downstream-sync-commands.sh"
REF_FILE="${SCRIPT_DIR}/../../ci-operator/step-registry/github/downstream-sync/github-downstream-sync-ref.yaml"
TEST_ROOT=$(mktemp -d)
LOCALHOST_SERVER_PID=""
cleanup() {
  if [[ -n "${LOCALHOST_SERVER_PID}" ]]; then
    kill "${LOCALHOST_SERVER_PID}" 2>/dev/null || true
    wait "${LOCALHOST_SERVER_PID}" 2>/dev/null || true
  fi
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local file="$1" expected="$2"
  if ! grep -Fq -- "${expected}" "${file}"; then
    sed -n '1,240p' "${file}" >&2
    fail "expected '${expected}' in ${file}"
  fi
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  if grep -Fq -- "${unexpected}" "${file}"; then
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_matches() {
  local file="$1" expected="$2"
  if ! grep -Eq -- "${expected}" "${file}"; then
    sed -n '1,240p' "${file}" >&2
    fail "expected pattern '${expected}' in ${file}"
  fi
}

assert_count() {
  local file="$1" expected="$2"
  local actual=0
  if [[ -f "${file}" ]]; then
    actual=$(cat "${file}")
  fi
  [[ "${actual}" == "${expected}" ]] || fail "expected ${file} to contain ${expected}, got ${actual}"
}

assert_status() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected status ${expected}, got ${actual}"
}

assert_backoffs() {
  local file="$1"
  local actual=""
  [[ ! -f "${file}" ]] || actual=$(cat "${file}")
  [[ "${actual}" == $'2\n4' ]] || fail "expected exact retry backoffs 2 and 4 in ${file}, got '${actual}'"
}

make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  cat > "${mock_dir}/openssl" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "dgst" ]]; then
  cat >/dev/null
  printf 'SIGNATURE_SECRET'
elif [[ "$*" == *'-A'* ]]; then
  cat >/dev/null
  printf 'BASIC_HEADER_SECRET'
else
  cat >/dev/null
  printf 'BEARER_AUTH_ARGV_SENTINEL'
fi
EOF

  cat > "${mock_dir}/sleep" <<'EOF'
#!/bin/bash
printf '%s\n' "${1}" >> "${MOCK_STATE_DIR}/sleep-delays"
exit 0
EOF

  cat > "${mock_dir}/go" <<'EOF'
#!/bin/bash
exit 0
EOF

  cat > "${mock_dir}/jq" <<'EOF'
#!/bin/bash
input=$(cat)
args=("$@")
for ((i = 0; i + 2 < ${#args[@]}; i++)); do
  if [[ "${args[i]}" == "--arg" && "${args[i + 1]}" == "body" ]]; then
    printf '%s\n--\n' "${args[i + 2]}" >> "${MOCK_STATE_DIR}/jq-bodies"
  fi
done
case "$*" in
  *'.id'*)
    printf '%s\n' '1234'
    ;;
  *'.token'*)
    printf '%s\n' 'TOKEN_AUTH_ARGV_SENTINEL'
    ;;
  *'DownStream Merge'*)
    if [[ "${input}" == *'DownStream Merge'* ]]; then
      printf '42\td/s-merge-open\n'
    fi
    ;;
  *'.number'*)
    printf '%s\n' '77'
    ;;
  *'-nc'*)
    printf '%s\n' '{}'
    ;;
  *)
    ;;
esac
EOF

  cat > "${mock_dir}/timeout" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/timeout-arguments"
count=0
[[ ! -f "${MOCK_STATE_DIR}/timeout-count" ]] || count=$(cat "${MOCK_STATE_DIR}/timeout-count")
printf '%s' "$((count + 1))" > "${MOCK_STATE_DIR}/timeout-count"

case "${MOCK_SCENARIO}" in
  timeout_124_persistent|deadline_exhausted)
    exit 124
    ;;
  timeout_137_persistent)
    exit 137
    ;;
esac

while [[ "${1:-}" == --* || "${1:-}" == *s ]]; do
  shift
done
exec "$@"
EOF

  cat > "${mock_dir}/curl" <<'EOF'
#!/bin/bash
set -o nounset
set -o errexit

argv=$(tr '\0' '\n' < "/proc/$$/cmdline")
printf '%s\n--\n' "${argv}" >> "${MOCK_STATE_DIR}/curl-argv"
if grep -Eq 'AUTH_ARGV_SENTINEL|Authorization:' <<< "${argv}"; then
  printf 'curl authorization leaked into argv\n' >&2
  exit 97
fi
printf 'safe\n' >> "${MOCK_STATE_DIR}/curl-argv-inspections"

output_file=""
header_file=""
url=""
sent_header=false
while (( $# > 0 )); do
  case "$1" in
    --output)
      output_file="$2"
      shift 2
      ;;
    --dump-header)
      header_file="$2"
      shift 2
      ;;
    --header|-H)
      sent_header=true
      curl_header="$2"
      if [[ "${curl_header}" == @* ]]; then
        curl_header_file=${curl_header#@}
        printf '%s\n' "${curl_header_file}" >> "${MOCK_STATE_DIR}/curl-auth-header-paths"
        stat -c '%a' "${curl_header_file}" >> "${MOCK_STATE_DIR}/curl-auth-header-modes"
        cat "${curl_header_file}" >> "${MOCK_STATE_DIR}/curl-received-headers"
      else
        printf '%s\n' "${curl_header}" >> "${MOCK_STATE_DIR}/curl-received-headers"
      fi
      shift 2
      ;;
    --write-out|--connect-timeout|--max-time|-X|-d)
      shift 2
      ;;
    http*)
      url="$1"
      shift
      ;;
    *)
      shift
      ;;
  esac
done

case "${url}" in
  'https://raw.githubusercontent.com/openshift/release/refs/heads/main/ci-operator/config/openshift/ovn-kubernetes/openshift-ovn-kubernetes-main.yaml')
    operation=release-config
    body="${MOCK_CONFIG_YAML:-}"
    status=200
    printf '%s\n' "${argv}" > "${MOCK_STATE_DIR}/release-config-argv"
    if [[ "${sent_header}" == "true" ]]; then
      printf '%s\n' "${url}" >> "${MOCK_STATE_DIR}/release-config-headers"
    fi
    ;;
  */installation)
    operation=installation
    body='{"id":1234}'
    status=200
    ;;
  */access_tokens)
    operation=token
    body='{"token":"TOKEN_AUTH_ARGV_SENTINEL"}'
    status=201
    ;;
  *'/pulls?'*)
    operation=pulls
    if [[ "${MOCK_SCENARIO}" == "post_ambiguous" || "${MOCK_SCENARIO}" == "xtrace" || "${MOCK_SCENARIO}" == "auth_argv" || "${MOCK_SCENARIO}" == release_* ]]; then
      body='[]'
    else
      body='[{"number":42,"head":{"ref":"d/s-merge-open"},"title":"DownStream Merge [01-01-2026]"}]'
    fi
    status=200
    ;;
  */matching-refs/*)
    operation=refs
    body='[]'
    status=200
    ;;
  */pulls)
    operation=create-pr
    body='{"number":77}'
    status=201
    ;;
  */comments)
    operation=comment
    body='{"id":88}'
    status=201
    ;;
  *)
    operation=other
    body='{}'
    status=200
    ;;
esac

count_file="${MOCK_STATE_DIR}/curl-${operation}-count"
count=0
[[ ! -f "${count_file}" ]] || count=$(cat "${count_file}")
count=$((count + 1))
printf '%s' "${count}" > "${count_file}"
printf '%s\n' "${operation}" >> "${MOCK_STATE_DIR}/curl-operations"

headers="HTTP/2 ${status} mock\r\n"
case "${MOCK_SCENARIO}:${operation}" in
  release_config_404:release-config)
    body='404: Not Found'
    status=404
    ;;
  release_config_redirect:release-config)
    body=''
    status=301
    headers="HTTP/2 301 mock\r\nLocation: https://redirect.invalid/elsewhere.yaml\r\n"
    ;;
  release_config_transient:release-config)
    if (( count == 1 )); then
      body='service unavailable'
      status=503
    fi
    ;;
  release_config_503_persistent:release-config|release_config_budget_exhausted:release-config|release_config_preflight_clamp:release-config)
    body='service unavailable'
    status=503
    ;;
  release_config_curl_transient:release-config)
    if (( count == 1 )); then
      printf 'curl: (28) Operation timed out\n' >&2
      printf '000'
      exit 28
    fi
    ;;
  release_config_rate_limited:release-config)
    if (( count == 1 )); then
      body='rate limited'
      status=429
      headers="HTTP/2 429 mock\r\nRetry-After: 0\r\n"
    fi
    ;;
  release_config_empty:release-config)
    body=''
    ;;
  release_config_oversized:release-config)
    body=$(head -c 1048577 /dev/zero | tr '\0' 'a')
    ;;
  release_config_too_large:release-config)
    printf 'curl: (63) Maximum file size exceeded\n' >&2
    printf '000'
    exit 63
    ;;
  http_transient:installation)
    if (( count == 1 )); then
      body='{"message":"temporary outage"}'
      status=503
    fi
    ;;
  http_503_persistent:installation)
    body='{"message":"temporary outage"}'
    status=503
    ;;
  curl_28_persistent:installation)
    printf 'curl: (28) Operation timed out\n' >&2
    printf '000'
    exit 28
    ;;
  rate_limit_403:installation)
    if (( count == 1 )); then
      body='{"message":"API rate limit exceeded"}'
      status=403
      headers="HTTP/2 403 mock\r\nX-RateLimit-Remaining: 0\r\nRetry-After: 0\r\n"
    fi
    ;;
  rate_limit_403_retry_after_08:installation)
    body='{"message":"API rate limit exceeded"}'
    status=403
    headers="HTTP/2 403 mock\r\nX-RateLimit-Remaining: 0\r\nRetry-After: 08\r\n"
    ;;
  rate_limit_403_retry_after_0008:installation)
    body='{"message":"API rate limit exceeded"}'
    status=403
    headers="HTTP/2 403 mock\r\nX-RateLimit-Remaining: 0\r\nRetry-After: 0008\r\n"
    ;;
  rate_limit_403_retry_after_oversized:installation)
    body='{"message":"API rate limit exceeded"}'
    status=403
    headers="HTTP/2 403 mock\r\nX-RateLimit-Remaining: 0\r\nRetry-After: 99999999999999999999999999999999999999\r\n"
    ;;
  rate_limit_403_http_date:installation)
    if (( count == 1 )); then
      body='{"message":"API rate limit exceeded"}'
      status=403
      headers="HTTP/2 403 mock\r\nX-RateLimit-Remaining: 0\r\nRetry-After: Thu, 01 Jan 1970 00:00:00 GMT\r\n"
    fi
    ;;
  rate_limit_403_reset:installation)
    if (( count == 1 )); then
      body='{"message":"API rate limit exceeded"}'
      status=403
      headers="HTTP/2 403 mock\r\nX-RateLimit-Remaining: 0\r\nX-RateLimit-Reset: $(date +%s)\r\n"
    fi
    ;;
  http_403_permanent:installation)
    body='{"message":"Resource not accessible"}'
    status=403
    ;;
  http_permanent:installation)
    body='{"message":"Bad credentials"}'
    status=401
    ;;
  post_ambiguous:create-pr)
    printf 'committed create-pr mutation\n' >> "${MOCK_STATE_DIR}/mutations"
    printf 'curl: (52) Empty reply from server\n' >&2
    printf '000'
    exit 52
    ;;
  curl_18_token_response:token)
    body='{"token":"TRUNCATED_INSTALLATION_TOKEN_SENTINEL"}'
    [[ -z "${header_file}" ]] || printf 'HTTP/2 200 mock\r\n\r\n' > "${header_file}"
    printf '%s' "${body}" > "${output_file}"
    printf 'curl: (18) end of response with 12 bytes missing\n' >&2
    printf '200'
    exit 18
    ;;
esac

[[ -z "${header_file}" ]] || printf '%b\r\n' "${headers}" > "${header_file}"
printf '%s' "${body}" > "${output_file}"
printf '%s' "${status}"
EOF

  cat > "${mock_dir}/git" <<'EOF'
#!/bin/bash
set -o nounset
set -o errexit

printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/git-arguments"
while [[ "${1:-}" == "-c" ]]; do
  shift 2
done
subcommand="${1:-}"
if [[ "${subcommand}" == "clone" ]]; then
  count_file="${MOCK_STATE_DIR}/git-clone-count"
  count=0
  [[ ! -f "${count_file}" ]] || count=$(cat "${count_file}")
  count=$((count + 1))
  printf '%s' "${count}" > "${count_file}"

  case "${MOCK_SCENARIO}" in
    git_transient)
      if (( count == 1 )); then
        mkdir -p repo
        touch repo/partial-clone
        echo "fatal: unable to access public remote: Could not resolve host" >&2
        exit 128
      fi
      ;;
    git_transient_persistent)
      mkdir -p repo
      touch repo/partial-clone
      echo "fatal: unable to access public remote: Could not resolve host" >&2
      exit 128
      ;;
    git_permanent)
      echo "fatal: Authentication failed for 'https://x-access-token:INSTALLATION_TOKEN_SECRET@github.com/example/downstream'" >&2
      exit 128
      ;;
  esac

  if [[ -e repo/partial-clone ]]; then
    touch "${MOCK_STATE_DIR}/clone-cleanup-failed"
  fi
  mkdir -p repo/openshift/hack
  printf '#!/bin/bash\nexit 0\n' > repo/openshift/hack/update-tests-annotation.sh
  printf '#!/bin/bash\nexit 0\n' > repo/openshift/hack/validate-test-lists.sh
  chmod +x repo/openshift/hack/*.sh
  exit 0
fi

if [[ "${subcommand}" == "rev-list" ]]; then
  printf '2\n'
  exit 0
fi

if [[ "${subcommand}" == "push" ]]; then
  {
    printf 'count=%s\n' "${GIT_CONFIG_COUNT:-}"
    printf 'key=%s\n' "${GIT_CONFIG_KEY_0:-}"
    printf 'value=%s\n' "${GIT_CONFIG_VALUE_0:-}"
  } > "${MOCK_STATE_DIR}/git-push-auth-config"
  count=0
  [[ ! -f "${MOCK_STATE_DIR}/git-push-count" ]] || count=$(cat "${MOCK_STATE_DIR}/git-push-count")
  printf '%s' "$((count + 1))" > "${MOCK_STATE_DIR}/git-push-count"
fi

exit 0
EOF

  chmod +x "${mock_dir}"/*
}

run_script() {
  local scenario="$1" case_dir="$2" trace="${3:-false}"
  local mock_dir="${case_dir}/bin"
  local -a trace_args=()
  local -a budget_env=()
  mkdir -p "${case_dir}/state" "${case_dir}/tmp"
  make_mocks "${mock_dir}"
  printf '%s' 'PRIVATE_KEY_MATERIAL_SECRET' > "${case_dir}/private-key"
  [[ "${trace}" != "true" ]] || trace_args=(-x)
  if [[ "${scenario}" == "deadline_exhausted" ]]; then
    budget_env=(
      STEP_TIMEOUT_SECONDS=8
      WORKFLOW_SHUTDOWN_RESERVE_SECONDS=2
      WORKFLOW_FINALIZATION_RESERVE_SECONDS=3
      RETRY_INITIAL_DELAY_SECONDS=3
      GIT_COMMAND_TIMEOUT_SECONDS=1
      GIT_KILL_AFTER_SECONDS=0
    )
  elif [[ "${scenario}" == "release_config_budget_exhausted" ]]; then
    budget_env=(RELEASE_LOOKUP_BUDGET_SECONDS=2)
  elif [[ "${scenario}" == "release_config_preflight_clamp" ]]; then
    budget_env=(
      STEP_TIMEOUT_SECONDS=8
      WORKFLOW_SHUTDOWN_RESERVE_SECONDS=2
      WORKFLOW_FINALIZATION_RESERVE_SECONDS=3
    )
  elif [[ "${scenario}" == rate_limit_403_retry_after_* ]]; then
    budget_env=(
      STEP_TIMEOUT_SECONDS=10
      WORKFLOW_SHUTDOWN_RESERVE_SECONDS=2
      WORKFLOW_FINALIZATION_RESERVE_SECONDS=3
    )
  fi

  env \
    "${budget_env[@]}" \
    PATH="${mock_dir}:${PATH}" \
    TMPDIR="${case_dir}/tmp" \
    MOCK_SCENARIO="${scenario}" \
    MOCK_STATE_DIR="${case_dir}/state" \
    DEFAULT_BRANCH="${RUN_DEFAULT_BRANCH-main}" \
    UPSTREAM_BRANCH=main \
    UPSTREAM_REPO=example/upstream \
    DOWNSTREAM_REPO="${RUN_DOWNSTREAM_REPO-example/downstream}" \
    MIN_COMMITS=1 \
    RELEASE="${RUN_RELEASE-4.22}" \
    MOCK_CONFIG_YAML="${MOCK_CONFIG_YAML-}" \
    GITHUB_APP_ID=123 \
    GITHUB_APP_PRIVATE_KEY_FILE="${case_dir}/private-key" \
    bash "${trace_args[@]}" "${COMMAND_SCRIPT}" < /dev/null > "${case_dir}/output.log" 2>&1
}

assert_no_secrets() {
  local log="$1"
  assert_not_contains "${log}" 'TOKEN_AUTH_ARGV_SENTINEL'
  assert_not_contains "${log}" 'PRIVATE_KEY_MATERIAL_SECRET'
  assert_not_contains "${log}" 'BASIC_HEADER_SECRET'
  assert_not_contains "${log}" 'BEARER_AUTH_ARGV_SENTINEL'
  assert_not_contains "${log}" 'SIGNATURE_SECRET'
  assert_not_contains "${log}" 'x-access-token:'
  assert_not_contains "${log}" 'Authorization: Bearer'
  assert_not_contains "${log}" 'Authorization: token'
  assert_not_contains "${log}" 'Authorization: Basic'
}

assert_auth_files_removed() {
  local paths_file="$1" path found=false
  [[ -s "${paths_file}" ]] || fail "no curl authentication header files were observed"
  while IFS= read -r path; do
    found=true
    [[ ! -e "${path}" ]] || fail "curl authentication header file was not removed: ${path}"
  done < "${paths_file}"
  [[ "${found}" == "true" ]] || fail "no curl authentication header file paths were recorded"
}

test_default_deadline_bounds() {
  # shellcheck disable=SC2016 # Match literal parameter expansions in the command script.
  assert_contains "${COMMAND_SCRIPT}" 'STEP_TIMEOUT_SECONDS=${STEP_TIMEOUT_SECONDS:-900}'
  # shellcheck disable=SC2016 # Match literal parameter expansions in the command script.
  assert_contains "${COMMAND_SCRIPT}" 'WORKFLOW_SHUTDOWN_RESERVE_SECONDS=${WORKFLOW_SHUTDOWN_RESERVE_SECONDS:-60}'
  # shellcheck disable=SC2016 # Match literal parameter expansions in the command script.
  assert_contains "${COMMAND_SCRIPT}" 'WORKFLOW_FINALIZATION_RESERVE_SECONDS=${WORKFLOW_FINALIZATION_RESERVE_SECONDS:-240}'
  assert_contains "${REF_FILE}" 'timeout: 15m0s'
  # shellcheck disable=SC2016 # Match literal parameter expansions in the command script.
  assert_contains "${COMMAND_SCRIPT}" 'RELEASE_LOOKUP_BUDGET_SECONDS=${RELEASE_LOOKUP_BUDGET_SECONDS:-90}'
  # shellcheck disable=SC2016 # Match literal parameter expansions in the command script.
  assert_contains "${COMMAND_SCRIPT}" 'RELEASE_LOOKUP_MAX_TIME_SECONDS=${RELEASE_LOOKUP_MAX_TIME_SECONDS:-30}'
  # shellcheck disable=SC2016 # Match literal parameter expansions in the command script.
  assert_contains "${COMMAND_SCRIPT}" 'RELEASE_LOOKUP_MAX_BYTES=${RELEASE_LOOKUP_MAX_BYTES:-1048576}'
}

test_auth_headers_use_protected_non_argv_files() {
  local case_dir="${TEST_ROOT}/auth-argv"
  local mode
  mkdir -p "${case_dir}"
  run_script auth_argv "${case_dir}" || fail "non-argv authentication case failed"

  assert_contains "${case_dir}/output.log" "Merge succeeded; PR #77 created"
  assert_contains "${case_dir}/state/curl-received-headers" \
    "Authorization: Bearer BEARER_AUTH_ARGV_SENTINEL.BEARER_AUTH_ARGV_SENTINEL.BEARER_AUTH_ARGV_SENTINEL"
  assert_contains "${case_dir}/state/curl-received-headers" \
    "Authorization: token TOKEN_AUTH_ARGV_SENTINEL"
  assert_contains "${case_dir}/state/curl-received-headers" "Accept: application/vnd.github+json"
  assert_contains "${case_dir}/state/curl-received-headers" "Content-Type: application/json"
  assert_contains "${case_dir}/state/curl-argv-inspections" "safe"
  assert_not_contains "${case_dir}/state/curl-argv" "AUTH_ARGV_SENTINEL"
  assert_not_contains "${case_dir}/state/curl-argv" "Authorization:"
  while IFS= read -r mode; do
    [[ "${mode}" == "600" ]] || fail "curl authentication header file mode was ${mode}, expected 600"
  done < "${case_dir}/state/curl-auth-header-modes"
  assert_auth_files_removed "${case_dir}/state/curl-auth-header-paths"
  assert_no_secrets "${case_dir}/output.log"
}

test_hostile_curlrc_cannot_trace_authorization() {
  local case_dir="${TEST_ROOT}/hostile-curlrc"
  local port_file deadline output_file
  local sentinel='HOSTILE_CURLRC_AUTHORIZATION_SENTINEL'
  mkdir -p "${case_dir}/curl-home" "${case_dir}/tmp"
  printf 'trace-ascii=-\n' > "${case_dir}/curl-home/.curlrc"
  port_file="${case_dir}/server.port"

  # The step-registry ShellCheck image includes Perl and IO::Socket::INET, but
  # not the OpenSSL CLI. Bind port zero so the kernel selects an
  # unused localhost port, publish it, serve exactly one response, and log no
  # request headers (which intentionally include the sentinel credential).
  perl -MIO::Socket::INET -e '
    use strict;
    use warnings;
    my ($port_file) = @ARGV;
    my $server = IO::Socket::INET->new(
      LocalAddr => "127.0.0.1",
      LocalPort => 0,
      Listen => 1,
      Proto => "tcp",
      ReuseAddr => 1,
    ) or die "listen: $!\n";
    open my $port, ">", $port_file or die "open port file: $!\n";
    print {$port} $server->sockport;
    close $port or die "close port file: $!\n";
    my $client = $server->accept or die "accept: $!\n";
    while (my $line = <$client>) {
      last if $line eq "\r\n" || $line eq "\n";
    }
    my $body = "localhost-ok\n";
    print {$client} "HTTP/1.1 200 OK\r\n",
                    "Content-Length: ", length($body), "\r\n",
                    "Connection: close\r\n\r\n", $body;
    close $client or die "close client: $!\n";
    close $server or die "close server: $!\n";
  ' "${port_file}" >"${case_dir}/server.log" 2>&1 &
  LOCALHOST_SERVER_PID=$!

  for _ in {1..100}; do
    [[ -s "${port_file}" ]] && break
    kill -0 "${LOCALHOST_SERVER_PID}" 2>/dev/null || fail "localhost HTTP server exited before publishing its port"
    sleep 0.01
  done
  if [[ ! -s "${port_file}" ]]; then
    fail "localhost HTTP server did not publish its port"
  fi

  output_file="${case_dir}/output.log"
  deadline=$(( $(cut -d. -f1 /proc/uptime) + 30 ))
  if ! CURL_HOME="${case_dir}/curl-home" TMPDIR="${case_dir}/tmp" \
    bash -c '
      source <(awk '\''/^is_transient_git_error\(\)/ { exit } { print }'\'' "$1")
      github_api_request "hostile curlrc regression" "$2" Bearer "$3" "$4"
    ' _ "${COMMAND_SCRIPT}" "${deadline}" "${sentinel}" \
      "http://127.0.0.1:$(cat "${port_file}")/" >"${output_file}" 2>&1; then
    fail "production helper failed with hostile curlrc"
  fi
  wait "${LOCALHOST_SERVER_PID}" || fail "localhost HTTP server failed"
  LOCALHOST_SERVER_PID=""

  assert_contains "${output_file}" "localhost-ok"
  assert_not_contains "${output_file}" "${sentinel}"
  assert_not_contains "${output_file}" "Authorization:"
  assert_not_contains "${case_dir}/server.log" "${sentinel}"
  assert_not_contains "${case_dir}/server.log" "Authorization:"
  [[ -z "$(find "${case_dir}/tmp" -mindepth 1 -print -quit)" ]] || \
    fail "production helper left temporary files behind"
  rm -f "${case_dir}/curl-home/.curlrc" "${port_file}"
  rmdir "${case_dir}/curl-home" "${case_dir}/tmp"
}

test_sensitive_token_response_body_is_never_logged() {
  local case_dir="${TEST_ROOT}/sensitive-token-response"
  local rc
  mkdir -p "${case_dir}"
  set +e
  run_script curl_18_token_response "${case_dir}"
  rc=$?
  set -e

  assert_status "${rc}" 18 "truncated installation-token response"
  assert_count "${case_dir}/state/curl-token-count" 1
  assert_contains "${case_dir}/output.log" \
    "create installation token' failed with curl exit 18 (HTTP 200)"
  assert_contains "${case_dir}/output.log" \
    "GitHub response body suppressed because it may contain credentials"
  assert_contains "${case_dir}/output.log" "curl: (18) end of response"
  assert_not_contains "${case_dir}/output.log" "TRUNCATED_INSTALLATION_TOKEN_SENTINEL"
  assert_auth_files_removed "${case_dir}/state/curl-auth-header-paths"
  [[ -z "$(find "${case_dir}/tmp" -mindepth 1 -print -quit)" ]] || \
    fail "sensitive-response failure left temporary files behind"
}

test_http_transient_then_recovers() {
  local case_dir="${TEST_ROOT}/http-transient"
  mkdir -p "${case_dir}"
  run_script http_transient "${case_dir}" || fail "HTTP transient case did not recover"
  assert_count "${case_dir}/state/curl-installation-count" 2
  assert_contains "${case_dir}/output.log" "returned transient HTTP 503 (attempt 1/3); retrying in 2s"
  assert_contains "${case_dir}/output.log" "Found open downstream-merge PR(s): 42"
  assert_no_secrets "${case_dir}/output.log"
}

test_rate_limit_403_honors_retry_after() {
  local case_dir="${TEST_ROOT}/rate-limit-403"
  mkdir -p "${case_dir}"
  run_script rate_limit_403 "${case_dir}" || fail "rate-limited 403 did not recover"
  assert_count "${case_dir}/state/curl-installation-count" 2
  assert_contains "${case_dir}/output.log" "returned transient HTTP 403 (attempt 1/3); retrying in 0s"
  [[ "$(cat "${case_dir}/state/sleep-delays")" == "0" ]] || fail "Retry-After: 0 was not honored"
}

test_rate_limit_403_honors_reset() {
  local case_dir="${TEST_ROOT}/rate-limit-403-reset"
  mkdir -p "${case_dir}"
  run_script rate_limit_403_reset "${case_dir}" || fail "rate-limited 403 reset did not recover"
  assert_count "${case_dir}/state/curl-installation-count" 2
  assert_contains "${case_dir}/output.log" "returned transient HTTP 403 (attempt 1/3); retrying in 0s"
  [[ "$(cat "${case_dir}/state/sleep-delays")" == "0" ]] || fail "X-RateLimit-Reset was not honored"
}

test_rate_limit_403_honors_http_date() {
  local case_dir="${TEST_ROOT}/rate-limit-403-http-date"
  mkdir -p "${case_dir}"
  run_script rate_limit_403_http_date "${case_dir}" || fail "rate-limited 403 HTTP-date did not recover"
  assert_count "${case_dir}/state/curl-installation-count" 2
  assert_contains "${case_dir}/output.log" "returned transient HTTP 403 (attempt 1/3); retrying in 0s"
  [[ "$(cat "${case_dir}/state/sleep-delays")" == "0" ]] || fail "HTTP-date Retry-After was not honored"
}

test_rate_limit_retry_after_exceeding_deadline() {
  local scenario="$1" expected_delay="$2"
  local case_dir="${TEST_ROOT}/${scenario}"
  local rc
  mkdir -p "${case_dir}"
  set +e
  run_script "${scenario}" "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" 124 "${scenario}"
  assert_count "${case_dir}/state/curl-installation-count" 1
  [[ ! -e "${case_dir}/state/sleep-delays" ]] || fail "${scenario} invoked sleep"
  assert_contains "${case_dir}/output.log" "retrying in ${expected_delay}s"
  assert_contains "${case_dir}/output.log" "cannot honor a ${expected_delay}s retry delay"
  assert_matches "${case_dir}/output.log" 'with only [0-7]s left before the shared deadline'
  assert_not_contains "${case_dir}/output.log" "value too great for base"
  assert_not_contains "${case_dir}/output.log" "invalid octal number"
  assert_not_contains "${case_dir}/output.log" "arithmetic syntax error"
  assert_auth_files_removed "${case_dir}/state/curl-auth-header-paths"
}

test_plain_403_is_permanent() {
  local case_dir="${TEST_ROOT}/plain-403"
  local rc
  mkdir -p "${case_dir}"
  set +e
  run_script http_403_permanent "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" 22 "plain 403"
  assert_count "${case_dir}/state/curl-installation-count" 1
  assert_contains "${case_dir}/output.log" "failed with HTTP 403; not retrying"
  assert_not_contains "${case_dir}/output.log" "retrying in"
  assert_auth_files_removed "${case_dir}/state/curl-auth-header-paths"
}

test_persistent_http_503_exhausts() {
  local case_dir="${TEST_ROOT}/http-503-persistent"
  local rc
  mkdir -p "${case_dir}"
  set +e
  run_script http_503_persistent "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" 22 "persistent HTTP 503"
  assert_count "${case_dir}/state/curl-installation-count" 3
  assert_backoffs "${case_dir}/state/sleep-delays"
  assert_contains "${case_dir}/output.log" "failed after 3 attempts (last HTTP 503)"
  assert_auth_files_removed "${case_dir}/state/curl-auth-header-paths"
}

test_persistent_curl_transport_exhausts() {
  local case_dir="${TEST_ROOT}/curl-28-persistent"
  local rc
  mkdir -p "${case_dir}"
  set +e
  run_script curl_28_persistent "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" 28 "persistent curl transport failure"
  assert_count "${case_dir}/state/curl-installation-count" 3
  assert_backoffs "${case_dir}/state/sleep-delays"
  assert_contains "${case_dir}/output.log" "failed after 3 attempts (last curl exit 28)"
  assert_contains "${case_dir}/output.log" "Operation timed out"
  assert_auth_files_removed "${case_dir}/state/curl-auth-header-paths"
}

test_git_transient_then_recovers() {
  local case_dir="${TEST_ROOT}/git-transient"
  mkdir -p "${case_dir}"
  run_script git_transient "${case_dir}" || fail "Git transient case did not recover"
  assert_count "${case_dir}/state/git-clone-count" 2
  [[ ! -e "${case_dir}/state/clone-cleanup-failed" ]] || fail "partial clone was not cleaned before retry"
  assert_contains "${case_dir}/output.log" "Git operation 'clone downstream repository' had a transient failure (attempt 1/3); retrying in 2s"
  assert_no_secrets "${case_dir}/output.log"
}

test_persistent_git_transport_exhausts() {
  local case_dir="${TEST_ROOT}/git-persistent"
  local rc
  mkdir -p "${case_dir}"
  set +e
  run_script git_transient_persistent "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" 128 "persistent Git transport failure"
  assert_count "${case_dir}/state/git-clone-count" 3
  assert_backoffs "${case_dir}/state/sleep-delays"
  assert_contains "${case_dir}/output.log" "failed after 3 attempts (last exit 128)"
}

test_timeout_exit_exhausts() {
  local exit_code="$1"
  local case_dir="${TEST_ROOT}/timeout-${exit_code}"
  local rc
  mkdir -p "${case_dir}"
  set +e
  run_script "timeout_${exit_code}_persistent" "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" "${exit_code}" "persistent timeout ${exit_code}"
  assert_count "${case_dir}/state/timeout-count" 3
  assert_backoffs "${case_dir}/state/sleep-delays"
  assert_contains "${case_dir}/output.log" "failed after 3 attempts (last exit ${exit_code})"
  assert_contains "${case_dir}/state/timeout-arguments" "--kill-after=5s 120s"
  assert_not_contains "${case_dir}/state/timeout-arguments" "--foreground"
}

test_shared_deadline_stops_retries() {
  local case_dir="${TEST_ROOT}/deadline-exhausted"
  local rc
  mkdir -p "${case_dir}"
  set +e
  run_script deadline_exhausted "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" 124 "shared retry deadline"
  assert_count "${case_dir}/state/timeout-count" 1
  assert_contains "${case_dir}/output.log" "cannot honor a 3s retry delay"
}

test_permanent_failures_are_not_retried() {
  local scenario case_dir expected_status message
  for scenario in http_permanent git_permanent; do
    case_dir="${TEST_ROOT}/${scenario}"
    mkdir -p "${case_dir}"
    set +e
    run_script "${scenario}" "${case_dir}"
    expected_status=$?
    set -e
    if [[ "${scenario}" == "http_permanent" ]]; then
      assert_status "${expected_status}" 22 "permanent HTTP authentication failure"
      assert_count "${case_dir}/state/curl-installation-count" 1
      message="failed with HTTP 401; not retrying"
      assert_contains "${case_dir}/output.log" "Bad credentials"
    else
      assert_status "${expected_status}" 128 "permanent Git authentication failure"
      assert_count "${case_dir}/state/git-clone-count" 1
      message="failed with exit 128; not retrying"
      assert_contains "${case_dir}/output.log" "Authentication failed"
    fi
    assert_contains "${case_dir}/output.log" "${message}"
    assert_not_contains "${case_dir}/output.log" "retrying in"
    assert_no_secrets "${case_dir}/output.log"
  done
}

test_ambiguous_post_is_not_replayed() {
  local case_dir="${TEST_ROOT}/post-ambiguous"
  local rc
  mkdir -p "${case_dir}"
  set +e
  run_script post_ambiguous "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" 52 "ambiguous create-PR POST"
  assert_count "${case_dir}/state/curl-create-pr-count" 1
  [[ "$(wc -l < "${case_dir}/state/mutations")" == "1" ]] || fail "expected one committed mutation"
  assert_contains "${case_dir}/output.log" "POST requests are not retried because the result may be ambiguous"
  assert_not_contains "${case_dir}/output.log" "create downstream merge pull request' had a transient"
  assert_auth_files_removed "${case_dir}/state/curl-auth-header-paths"
}

test_xtrace_never_exposes_credentials() {
  local case_dir="${TEST_ROOT}/xtrace"
  mkdir -p "${case_dir}"
  run_script xtrace "${case_dir}" true || fail "xtrace full-path case failed"
  assert_contains "${case_dir}/output.log" "Merge succeeded; PR #77 created"
  assert_count "${case_dir}/state/git-push-count" 1
  assert_contains "${case_dir}/state/git-push-auth-config" "count=1"
  assert_contains "${case_dir}/state/git-push-auth-config" "key=http.extraHeader"
  assert_contains "${case_dir}/state/git-push-auth-config" "value=Authorization: Basic BASIC_HEADER_SECRET"
  assert_not_contains "${case_dir}/state/git-arguments" "http.extraHeader"
  assert_no_secrets "${case_dir}/state/git-arguments"
  assert_no_secrets "${case_dir}/state/timeout-arguments"
  assert_no_secrets "${case_dir}/output.log"
}

# Run a snippet with the command script's helper definitions loaded, the same
# prefix the hostile-curlrc regression sources. Extra arguments follow $1.
run_with_script_helpers() {
  local snippet="$1"
  shift
  bash -c '
    source <(awk '\''/^is_transient_git_error\(\)/ { exit } { print }'\'' "$1")
    shift
    eval "$1"
  ' _ "${COMMAND_SCRIPT}" "${snippet}" "$@"
}

# Wrap a promotion stanza in a determinized-style configuration. The test
# block scalar contains promotion-like text that must not be read as one.
config_with_promotion() {
  cat <<EOF
base_images:
  dev-scripts:
    name: test
    namespace: ocp-kni
    tag: dev-scripts
build_root:
  from_repository: true
images:
- dockerfile_path: Dockerfile
  to: ovn-kubernetes
${1}
releases:
  latest:
    integration:
      include_built_images: true
      name: "9.9"
      namespace: ocp
resources:
  '*':
    requests:
      cpu: 100m
tests:
- as: e2e
  commands: |-
    promotion:
      to:
      - name: "8.8"
        namespace: ocp

    echo done
  container:
    from: src
zz_generated_metadata:
  branch: main
  org: openshift
  repo: ovn-kubernetes
EOF
}

PROMOTION_5_2='promotion:
  to:
  - name: "5.2"
    namespace: ocp'
PROMOTION_FUTURE='promotion:
  to:
  - additional_images:
      ovn-kubernetes-rpms: rpms
    disabled: true
    excluded_images:
    - ovn-kubernetes-base
    name: "5.2"
    namespace: ocp
  - name: scos-6.0
    namespace: origin
  - name: "6.0"
    namespace: ocp'
PROMOTION_DISABLED='promotion:
  to:
  - disabled: true
    name: "5.2"
    namespace: ocp'
PROMOTION_AMBIGUOUS='promotion:
  to:
  - name: "5.2"
    namespace: ocp
  - name: "5.3"
    namespace: ocp'
PROMOTION_UNQUOTED='promotion:
  to:
  - name: 5.2
    namespace: ocp'
PROMOTION_FLOW='promotion:
  to: [{name: "5.2", namespace: ocp}]'

# A canonical promotion stanza, unrelated content, then a second top-level key
# given as $1. YAML reads a quoted or spaced promotion key as a duplicate whose
# 5.3 target replaces the canonical 5.2 one.
config_with_later_key() {
  cat <<EOF
build_root:
  from_repository: true
${PROMOTION_5_2}
resources:
  '*':
    requests:
      cpu: 100m
${1}
  to:
  - name: "5.3"
    namespace: ocp
zz_generated_metadata:
  branch: main
  org: openshift
  repo: ovn-kubernetes
EOF
}

test_release_selection_rules() {
  local tsv expected output rc
  # Each line is "<promotion target TSV, printf %b escapes>|<release or ERR:message>".
  while IFS='|' read -r tsv expected; do
    set +e
    # shellcheck disable=SC2016 # The snippet expands $2 inside the helper shell.
    output=$(run_with_script_helpers 'printf "%b" "$2" | select_ocp_promotion_release "the test configuration"' "${tsv}" 2>&1)
    rc=$?
    set -e
    if [[ "${expected}" == ERR:* ]]; then
      [[ ${rc} -ne 0 ]] || fail "promotion targets '${tsv}' selected '${output}', expected an error"
      [[ "${output}" == *"${expected#ERR:}"* ]] || fail "promotion targets '${tsv}' failed with '${output}', expected '${expected#ERR:}'"
    else
      [[ ${rc} -eq 0 && "${output}" == "${expected}" ]] || fail "promotion targets '${tsv}' gave '${output}' (status ${rc}), expected ${expected}"
    fi
  done <<'EOF'
ocp\t5.2\tfalse|5.2
ocp\t6.0\tfalse|6.0
ocp\t5.10\tfalse|5.10
origin\tscos-5.3\tfalse\nocp\t5.3\tfalse|5.3
ocp\t5.1\ttrue\nocp\t5.2\tfalse|5.2
ocp\t\ttrue\nocp\t5.2\tfalse|5.2
ocp\t5.2\tfalse\nocp\t5.2\tfalse\n|5.2
|ERR:the test configuration has no enabled ocp promotion target
origin\tscos-5.2\tfalse|ERR:has no enabled ocp promotion target
ocp\t5.2\ttrue|ERR:has no enabled ocp promotion target
ocp\t5.2\tfalse\nocp\t5.3\tfalse|ERR:has ambiguous ocp promotion targets: 5.2 5.3
ocp\t5.2.1\tfalse|ERR:ocp promotion target '5.2.1' in the test configuration is not an X.Y release
ocp\tlatest\tfalse|ERR:ocp promotion target 'latest' in the test configuration is not an X.Y release
ocp\t05.2\tfalse|ERR:ocp promotion target '05.2' in the test configuration is not an X.Y release
ocp\t\tfalse|ERR:ocp promotion target '' in the test configuration is not an X.Y release
ocp\t5.2|ERR:the test configuration has a malformed promotion target entry
ocp\t5.2\tfalse\textra|ERR:the test configuration has a malformed promotion target entry
EOF
}

test_promotion_parser_fixtures() {
  local case_dir="${TEST_ROOT}/promotion-parser"
  local fixture expected output rc
  mkdir -p "${case_dir}"
  config_with_promotion "${PROMOTION_5_2}" > "${case_dir}/current.yaml"
  config_with_promotion "${PROMOTION_FUTURE}" > "${case_dir}/future.yaml"
  config_with_promotion 'promotion:
  to:
  - name: "5.10"
    namespace: ocp' > "${case_dir}/two-digit-minor.yaml"
  config_with_promotion 'promotion:
  to:
  - name: "5.3"
    namespace: ocp
    tag_by_commit: true
  - name: "5.3"
    namespace: ocp' > "${case_dir}/same-release-twice.yaml"
  config_with_promotion 'promotion:
  to:
  - disabled: true
    name: ""
    namespace: ocp
  - name: '"'"'5.2'"'"'
    namespace: "ocp"' > "${case_dir}/disabled-empty-name.yaml"
  config_with_promotion '' > "${case_dir}/missing.yaml"
  config_with_promotion 'promotion: {}' > "${case_dir}/empty-promotion.yaml"
  config_with_promotion 'promotion:
  to:
  - name: claude-ai-helpers
    namespace: ci' > "${case_dir}/other-namespace.yaml"
  config_with_promotion "${PROMOTION_DISABLED}" > "${case_dir}/disabled.yaml"
  config_with_promotion "${PROMOTION_AMBIGUOUS}" > "${case_dir}/ambiguous.yaml"
  config_with_promotion "${PROMOTION_UNQUOTED}" > "${case_dir}/unquoted.yaml"
  config_with_promotion 'promotion:
  to:
  - name: latest
    namespace: ocp' > "${case_dir}/not-x-y.yaml"
  config_with_promotion "${PROMOTION_FLOW}" > "${case_dir}/flow-sequence.yaml"
  config_with_promotion 'promotion: {to: []}' > "${case_dir}/flow-mapping.yaml"
  config_with_promotion 'promotion:
  to:
  - disabled: "yes"
    name: "5.2"
    namespace: ocp' > "${case_dir}/bad-disabled.yaml"
  config_with_promotion 'promotion:
  to:
  - name: "5.2"
    name: "5.3"
    namespace: ocp' > "${case_dir}/repeated-name.yaml"
  config_with_promotion 'promotion:
   to:
  - name: "5.2"
    namespace: ocp' > "${case_dir}/odd-indentation.yaml"
  config_with_promotion "promotion:
  to:
  - name: \"5.2$(printf '\t')6.0\"
    namespace: ocp" > "${case_dir}/tab-in-name.yaml"
  config_with_promotion "${PROMOTION_5_2}
${PROMOTION_5_2}" > "${case_dir}/two-stanzas.yaml"
  config_with_promotion 'promotion:
 to:
 - name: "5.2"
   namespace: ocp' > "${case_dir}/one-space-indentation.yaml"
  printf '%s\n' 'build_root:' '  from_repository: true' "${PROMOTION_5_2}" > "${case_dir}/promotion-at-end.yaml"
  config_with_promotion "${PROMOTION_5_2}
# keep
  - name: \"5.3\"
    namespace: ocp" > "${case_dir}/comment-between-entries.yaml"
  config_with_promotion "${PROMOTION_5_2}
  -
    name: \"5.3\"
    namespace: ocp" > "${case_dir}/bare-dash.yaml"
  printf 'promotion:\n  to:\n  - name: "5\0.2"\n    namespace: ocp\n' > "${case_dir}/nul-in-name.yaml"
  # YAML reads this namespace as "ocp extra", so the target is not ocp.
  config_with_promotion 'promotion:
  to:
  - name: "5.3"
    namespace: ocp
      extra' > "${case_dir}/namespace-continuation.yaml"
  config_with_promotion "${PROMOTION_5_2}
$(printf '\t')x: y
  - name: \"5.3\"
    namespace: ocp" > "${case_dir}/tab-line.yaml"
  config_with_promotion "${PROMOTION_5_2}
---
  - name: \"5.3\"
    namespace: ocp" > "${case_dir}/document-marker.yaml"
  config_with_later_key '"promotion":' > "${case_dir}/duplicate-double-quoted.yaml"
  config_with_later_key '"promotion" :' > "${case_dir}/duplicate-double-quoted-space.yaml"
  config_with_later_key "'promotion':" > "${case_dir}/duplicate-single-quoted.yaml"
  config_with_later_key "'promotion' :" > "${case_dir}/duplicate-single-quoted-space.yaml"
  config_with_later_key 'promotion :' > "${case_dir}/duplicate-plain-space.yaml"
  config_with_later_key 'promotion_notes:' > "${case_dir}/unrelated-promotion-prefix.yaml"

  while IFS='|' read -r fixture expected; do
    set +e
    # shellcheck disable=SC2016 # The snippet expands $2 inside the helper shell.
    output=$(run_with_script_helpers '
      targets=$(promotion_targets_from_config_file "$2") || exit 1
      select_ocp_promotion_release "fixture" <<< "${targets}"
    ' "${case_dir}/${fixture}.yaml" 2>&1)
    rc=$?
    set -e
    if [[ "${expected}" == ERR:* ]]; then
      [[ ${rc} -ne 0 && "${output}" == *"${expected#ERR:}"* ]] || fail "fixture ${fixture} gave '${output}' (status ${rc}), expected '${expected#ERR:}'"
    else
      [[ ${rc} -eq 0 && "${output}" == "${expected}" ]] || fail "fixture ${fixture} gave '${output}' (status ${rc}), expected ${expected}"
    fi
  done <<'EOF'
current|5.2
future|6.0
two-digit-minor|5.10
same-release-twice|5.3
disabled-empty-name|5.2
missing|ERR:fixture has no enabled ocp promotion target
empty-promotion|ERR:fixture has no enabled ocp promotion target
other-namespace|ERR:fixture has no enabled ocp promotion target
disabled|ERR:fixture has no enabled ocp promotion target
ambiguous|ERR:fixture has ambiguous ocp promotion targets: 5.2 5.3
unquoted|ERR:ocp promotion target '<unquoted number 5.2>' in fixture is not an X.Y release
not-x-y|ERR:ocp promotion target 'latest' in fixture is not an X.Y release
flow-sequence|ERR:unsupported promotion layout: promotion.to is not a block sequence
flow-mapping|ERR:unsupported promotion layout: promotion is not a block mapping
bad-disabled|ERR:unsupported promotion layout: disabled must be true or false
repeated-name|ERR:unsupported promotion layout: repeated name in a promotion.to entry
odd-indentation|ERR:unsupported promotion layout: unexpected indentation
tab-in-name|ERR:unsupported promotion layout: unsupported name value
two-stanzas|ERR:unsupported promotion layout: more than one promotion stanza
one-space-indentation|ERR:unsupported promotion layout: unexpected indentation
promotion-at-end|5.2
comment-between-entries|ERR:unsupported promotion layout: comment in the promotion stanza
bare-dash|ERR:unsupported promotion layout: unexpected promotion line
nul-in-name|ERR:unsupported promotion layout: the configuration contains NUL bytes
namespace-continuation|ERR:unsupported promotion layout: unexpected continuation line in promotion.to
tab-line|ERR:unsupported promotion layout: unexpected line after the promotion stanza
document-marker|ERR:unsupported promotion layout: unexpected line after the promotion stanza
duplicate-double-quoted|ERR:unsupported promotion layout: unsupported promotion key spelling
duplicate-double-quoted-space|ERR:unsupported promotion layout: unsupported promotion key spelling
duplicate-single-quoted|ERR:unsupported promotion layout: unsupported promotion key spelling
duplicate-single-quoted-space|ERR:unsupported promotion layout: unsupported promotion key spelling
duplicate-plain-space|ERR:unsupported promotion layout: unsupported promotion key spelling
unrelated-promotion-prefix|5.2
EOF
}

test_release_derived_from_promotion_target() {
  local case_dir="${TEST_ROOT}/release-derived"
  local actual_argv expected_argv
  mkdir -p "${case_dir}"
  RUN_DOWNSTREAM_REPO=openshift/ovn-kubernetes RUN_RELEASE="" \
    MOCK_CONFIG_YAML="$(config_with_promotion "${PROMOTION_FUTURE}")" \
    run_script release_derived "${case_dir}" || fail "derived-release case failed"

  assert_contains "${case_dir}/output.log" "Using RELEASE 6.0 from the openshift/ovn-kubernetes@main ocp promotion target"
  assert_contains "${case_dir}/output.log" "Merge succeeded; PR #77 created"
  # Compare the whole curl command line so no redirect, protocol or
  # credential option can be added unnoticed. Temporary paths are normalized.
  actual_argv=$(awk '
    found { if (skip) { print "FILE"; skip = 0; next } print; if ($0 == "--dump-header" || $0 == "--output") skip = 1; next }
    /\/curl$/ { found = 1 }
  ' "${case_dir}/state/release-config-argv")
  expected_argv=$(printf '%s\n' --disable --silent --show-error --proto '=https' --max-redirs 0 \
    --connect-timeout 10 --max-time 30 --max-filesize 1048576 --dump-header FILE --output FILE \
    --write-out '%{http_code}' \
    "https://raw.githubusercontent.com/openshift/release/refs/heads/main/ci-operator/config/openshift/ovn-kubernetes/openshift-ovn-kubernetes-main.yaml")
  [[ "${actual_argv}" == "${expected_argv}" ]] || fail "unexpected release lookup curl arguments: ${actual_argv}"
  [[ ! -e "${case_dir}/state/release-config-headers" ]] || fail "the release lookup sent a header"
  [[ "$(head -n 1 "${case_dir}/state/curl-operations")" == "release-config" ]] || \
    fail "the release was not resolved before the first GitHub request"
  assert_count "${case_dir}/state/curl-release-config-count" 1
  assert_contains "${case_dir}/state/jq-bodies" "/payload 6.0 ci blocking"
  assert_contains "${case_dir}/state/jq-bodies" "/payload 6.0 nightly blocking"
  assert_contains "${case_dir}/state/jq-bodies" "/pipeline required"
  assert_not_contains "${case_dir}/state/jq-bodies" "/payload 4.22"
  assert_not_contains "${case_dir}/state/jq-bodies" "/payload 5.2"
  assert_no_secrets "${case_dir}/output.log"
}

test_release_config_transient_then_recovers() {
  local scenario="$1" expected_message="$2"
  local case_dir="${TEST_ROOT}/${scenario}"
  mkdir -p "${case_dir}"
  RUN_DOWNSTREAM_REPO=openshift/ovn-kubernetes RUN_RELEASE="" \
    MOCK_CONFIG_YAML="$(config_with_promotion "${PROMOTION_5_2}")" \
    run_script "${scenario}" "${case_dir}" || fail "${scenario}: release lookup did not recover"
  assert_count "${case_dir}/state/curl-release-config-count" 2
  assert_contains "${case_dir}/output.log" "${expected_message}"
  assert_contains "${case_dir}/state/jq-bodies" "/payload 5.2 ci blocking"
}

# Arguments: scenario, expected status, expected message, served configuration.
test_release_resolution_failure_stops_before_github() {
  local scenario="$1" expected_status="$2" expected_message="$3" config_yaml="${4:-}"
  local case_dir="${TEST_ROOT}/${scenario}"
  local rc
  mkdir -p "${case_dir}"
  set +e
  RUN_DOWNSTREAM_REPO=openshift/ovn-kubernetes RUN_RELEASE="" MOCK_CONFIG_YAML="${config_yaml}" \
    run_script "${scenario}" "${case_dir}"
  rc=$?
  set -e

  assert_status "${rc}" "${expected_status}" "${scenario}"
  assert_contains "${case_dir}/output.log" "${expected_message}"
  assert_contains "${case_dir}/output.log" "could not determine RELEASE; no GitHub changes were made"
  assert_not_contains "${case_dir}/output.log" "Generating JWT"
  [[ -s "${case_dir}/state/curl-operations" ]] || fail "${scenario} made no release lookup request"
  if grep -vqx 'release-config' "${case_dir}/state/curl-operations"; then
    fail "${scenario} made requests other than release lookup requests"
  fi
  [[ ! -e "${case_dir}/state/git-clone-count" ]] || fail "${scenario} cloned the downstream repository"
  [[ ! -e "${case_dir}/state/jq-bodies" ]] || fail "${scenario} built a GitHub request body"
}

test_release_lookup_only_for_ovn_main() {
  local repo="$1" branch="$2"
  local case_dir="${TEST_ROOT}/release-other-caller-${repo//\//-}-${branch}"
  local rc
  mkdir -p "${case_dir}"
  set +e
  RUN_DOWNSTREAM_REPO="${repo}" RUN_DEFAULT_BRANCH="${branch}" RUN_RELEASE="" \
    MOCK_CONFIG_YAML="$(config_with_promotion "${PROMOTION_5_2}")" run_script release_other_caller "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" 1 "empty RELEASE for ${repo}@${branch}"
  assert_contains "${case_dir}/output.log" \
    "RELEASE must be set for ${repo}@${branch}; it is only derived for openshift/ovn-kubernetes@main"
  assert_contains "${case_dir}/output.log" "no GitHub changes were made"
  assert_not_contains "${case_dir}/output.log" "RELEASE not set; reading"
  [[ ! -e "${case_dir}/state/curl-operations" ]] || fail "an empty RELEASE for ${repo}@${branch} made a request"
  [[ ! -e "${case_dir}/state/git-clone-count" ]] || fail "an empty RELEASE for ${repo}@${branch} cloned a repository"
}

# The lookup budget is capped at the shared preflight deadline: with a
# 3-second preflight window the second retry cannot be honored, whereas the
# uncapped 90-second budget would allow all three attempts.
test_release_lookup_capped_by_preflight_deadline() {
  local case_dir="${TEST_ROOT}/release-config-preflight-clamp"
  local rc
  mkdir -p "${case_dir}"
  set +e
  RUN_DOWNSTREAM_REPO=openshift/ovn-kubernetes RUN_RELEASE="" \
    run_script release_config_preflight_clamp "${case_dir}"
  rc=$?
  set -e
  assert_status "${rc}" 124 "release lookup capped by the preflight deadline"
  assert_contains "${case_dir}/output.log" "Release lookup request cannot honor a"
  assert_not_contains "${case_dir}/output.log" "failed after 3 attempts"
  assert_not_contains "${case_dir}/output.log" "Generating JWT"
}

test_explicit_release_is_unchanged() {
  local repo case_dir
  for repo in openshift/ovn-kubernetes example/downstream; do
    case_dir="${TEST_ROOT}/release-explicit-${repo//\//-}"
    mkdir -p "${case_dir}"
    RUN_DOWNSTREAM_REPO="${repo}" RUN_RELEASE=4.22 MOCK_CONFIG_YAML="$(config_with_promotion "${PROMOTION_FUTURE}")" \
      run_script release_explicit "${case_dir}" || fail "explicit-release case failed for ${repo}"
    assert_not_contains "${case_dir}/state/curl-operations" "release-config"
    assert_not_contains "${case_dir}/output.log" "RELEASE not set"
    assert_contains "${case_dir}/state/jq-bodies" "/payload 4.22 ci blocking"
    assert_contains "${case_dir}/state/jq-bodies" "/payload 4.22 nightly blocking"
    assert_not_contains "${case_dir}/state/jq-bodies" "/payload 6.0"
  done
}

test_default_deadline_bounds
test_auth_headers_use_protected_non_argv_files
test_hostile_curlrc_cannot_trace_authorization
test_sensitive_token_response_body_is_never_logged
test_http_transient_then_recovers
test_rate_limit_403_honors_retry_after
test_rate_limit_403_honors_reset
test_rate_limit_403_honors_http_date
test_rate_limit_retry_after_exceeding_deadline rate_limit_403_retry_after_08 8
test_rate_limit_retry_after_exceeding_deadline rate_limit_403_retry_after_0008 8
test_rate_limit_retry_after_exceeding_deadline rate_limit_403_retry_after_oversized 999999999999999999
test_plain_403_is_permanent
test_persistent_http_503_exhausts
test_persistent_curl_transport_exhausts
test_git_transient_then_recovers
test_persistent_git_transport_exhausts
test_timeout_exit_exhausts 124
test_timeout_exit_exhausts 137
test_shared_deadline_stops_retries
test_permanent_failures_are_not_retried
test_ambiguous_post_is_not_replayed
test_xtrace_never_exposes_credentials
test_release_selection_rules
test_promotion_parser_fixtures
test_release_derived_from_promotion_target
test_release_config_transient_then_recovers release_config_transient \
  "Release lookup request had a transient failure (attempt 1/3, curl exit 0, HTTP 503); retrying in 2s"
test_release_config_transient_then_recovers release_config_curl_transient \
  "Release lookup request had a transient failure (attempt 1/3, curl exit 28, HTTP 000); retrying in 2s"
test_release_config_transient_then_recovers release_config_rate_limited \
  "Release lookup request had a transient failure (attempt 1/3, curl exit 0, HTTP 429); retrying in 0s"
test_release_resolution_failure_stops_before_github release_missing 1 \
  "the openshift/ovn-kubernetes@main ci-operator configuration has no enabled ocp promotion target" \
  "$(config_with_promotion '')"
test_release_resolution_failure_stops_before_github release_disabled 1 \
  "the openshift/ovn-kubernetes@main ci-operator configuration has no enabled ocp promotion target" \
  "$(config_with_promotion "${PROMOTION_DISABLED}")"
test_release_resolution_failure_stops_before_github release_ambiguous 1 \
  "has ambiguous ocp promotion targets: 5.2 5.3" "$(config_with_promotion "${PROMOTION_AMBIGUOUS}")"
test_release_resolution_failure_stops_before_github release_malformed 1 \
  "ocp promotion target '<unquoted number 5.2>' in the openshift/ovn-kubernetes@main ci-operator configuration is not an X.Y release" \
  "$(config_with_promotion "${PROMOTION_UNQUOTED}")"
test_release_resolution_failure_stops_before_github release_quoted_duplicate 1 \
  "unsupported promotion layout: unsupported promotion key spelling" \
  "$(config_with_later_key '"promotion":')"
test_release_resolution_failure_stops_before_github release_unsupported_layout 1 \
  "the openshift/ovn-kubernetes@main ci-operator configuration could not be parsed" \
  "$(config_with_promotion "${PROMOTION_FLOW}")"
test_release_resolution_failure_stops_before_github release_config_404 22 \
  "Release lookup request failed (curl exit 0, HTTP 404); not retrying"
test_release_resolution_failure_stops_before_github release_config_redirect 22 \
  "Release lookup request failed (curl exit 0, HTTP 301); not retrying"
test_release_resolution_failure_stops_before_github release_config_503_persistent 22 \
  "Release lookup request failed after 3 attempts (last curl exit 0, HTTP 503)"
test_release_resolution_failure_stops_before_github release_config_budget_exhausted 124 \
  "Release lookup request cannot honor a 2s retry delay"
test_release_lookup_capped_by_preflight_deadline
test_release_resolution_failure_stops_before_github release_config_too_large 63 \
  "Release lookup request failed (curl exit 63, HTTP 000); not retrying"
test_release_resolution_failure_stops_before_github release_config_oversized 1 \
  "Release lookup response has 1048577 bytes; expected 1 to 1048576"
test_release_resolution_failure_stops_before_github release_config_empty 1 \
  "Release lookup response has 0 bytes; expected 1 to 1048576"
test_release_lookup_only_for_ovn_main example/downstream main
test_release_lookup_only_for_ovn_main openshift/ovn-kubernetes release-5.2
test_explicit_release_is_unchanged

echo "PASS: github downstream sync retry and release resolution tests"
