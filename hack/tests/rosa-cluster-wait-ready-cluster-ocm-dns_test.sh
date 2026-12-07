#!/bin/bash

# Offline behavioural tests for the OCM account-lookup DNS evidence added to the
# rosa-cluster-wait-ready-cluster step.
#
# Run it directly:
#
#   ./hack/tests/rosa-cluster-wait-ready-cluster-ocm-dns_test.sh
#
# It is not wired into hack/validate-registry-commands.sh, which runs in an image that
# has shellcheck but not jq, and these assertions read the artifact with jq. Keeping it
# out of that job is deliberate; that job still lints the step script itself.
#
# Every case runs the real command script with a mocked PATH, a fixture resolv.conf and
# a fixture profile directory. No probe reaches a real service: the resolver, route and
# OCM lookups are mocked, the one connection the step really opens goes to a closed
# loopback port, and every credential-shaped value is a fabricated sentinel that the
# assertions require to be absent from the published artifact.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STEP_DIR="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/cluster/wait-ready/cluster"
COMMAND_SCRIPT="${STEP_DIR}/rosa-cluster-wait-ready-cluster-commands.sh"
REF_FILE="${STEP_DIR}/rosa-cluster-wait-ready-cluster-ref.yaml"
TEST_ROOT=$(mktemp -d)
REAL_SLEEP=$(command -v sleep)
cleanup() {
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

# Fabricated values. None of them is a real token, host, address or identifier; they
# exist so the tests can prove that values of those shapes never reach the artifact.
# Every address used anywhere in this file is from an RFC 5737 documentation range or
# is loopback, so none of them can name a real host.
TOKEN_SENTINEL='OCM-OFFLINE-TOKEN-SENTINEL'
LOOKUP_HOST_SENTINEL='sentinel-lookup-host.invalid'
RESOLVER_IP_SENTINEL='203.0.113.7'
POD_IP_SENTINEL='198.51.100.23'
SEARCH_SENTINEL='sentinel-search.invalid'
CLUSTER_ID_SENTINEL='sentinel-cluster-id'
# The DNS-free connectivity control needs a real address. Loopback port 1 keeps the
# suite offline and refuses the connection without a listener of our own.
CONTROL_API_ADDRESS='127.0.0.1'
CONTROL_API_CLOSED_PORT='1'

# stderr the account lookup is made to emit. The matching case carries a resolver I/O
# timeout; both carry the sentinels that must not be published.
DNS_TIMEOUT_STDERR="Failed to create cluster client: Get \"https://${LOOKUP_HOST_SENTINEL}/api/accounts_mgmt/v1/current_account\": dial tcp: lookup ${LOOKUP_HOST_SENTINEL} on ${RESOLVER_IP_SENTINEL}:53: read udp ${POD_IP_SENTINEL}:40511->${RESOLVER_IP_SENTINEL}:53: i/o timeout"
NO_SUCH_HOST_STDERR="Failed to create cluster client: Get \"https://${LOOKUP_HOST_SENTINEL}/api/accounts_mgmt/v1/current_account\": dial tcp: lookup ${LOOKUP_HOST_SENTINEL} on ${RESOLVER_IP_SENTINEL}:53: no such host"
# Baseline for the trace comparison: the same sentinels, in the same places and the
# same number of times, as the matching fixture above. Only the closing phrase differs,
# so the two traced runs differ in nothing except whether the new path executes.
TRACE_BASELINE_STDERR="${DNS_TIMEOUT_STDERR% i/o timeout} no such host"

PASSED=0

# The suite shells out to these; say so plainly rather than failing somewhere obscure.
require_tools() {
  local name missing=""
  for name in jq timeout getent awk sed grep date mktemp; do
    command -v "${name}" > /dev/null 2>&1 || missing="${missing} ${name}"
  done
  [[ -z "${missing}" ]] || {
    echo "ERROR: this test needs these tools, which are not installed:${missing}" >&2
    exit 1
  }
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  PASSED=$(( PASSED + 1 ))
  echo "ok - $*"
}

assert_equals() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected '${expected}', got '${actual}'"
}

assert_file_exists() {
  [[ -f "$1" ]] || fail "expected file ${1} to exist"
}

assert_file_absent() {
  [[ ! -e "$1" ]] || fail "did not expect file ${1} to exist"
}

assert_contains() {
  local file="$1" expected="$2"
  grep -Fq -- "${expected}" "${file}" || fail "expected '${expected}' in ${file}"
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  if grep -Fq -- "${unexpected}" "${file}"; then
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_json() {
  local file="$1" filter="$2" expected="$3" actual
  actual=$(jq -r "${filter}" "${file}") || fail "could not evaluate '${filter}' on ${file}"
  [[ "${actual}" == "${expected}" ]] \
    || fail "${file}: '${filter}' expected '${expected}', got '${actual}'"
}

assert_probe() {
  local file="$1" target="$2" method="$3" expected="$4" actual
  actual=$(jq -r --arg t "${target}" --arg m "${method}" \
    '[.probes[] | select(.target == $t and .method == $m) | .outcome] | join(",")' "${file}")
  [[ "${actual}" == "${expected}" ]] \
    || fail "${file}: probe ${target}/${method} expected '${expected}', got '${actual}'"
}

# Every value published for a probe must come from the fixed vocabulary below, so a
# future edit cannot smuggle a captured string out through an outcome field.
ALLOWED_TARGETS='ocm-api in-cluster-dns configured-resolver in-cluster-api'
ALLOWED_METHODS='system-lookup resolver-udp resolver-tcp route-lookup tcp-connect-no-dns'
ALLOWED_OUTCOMES='resolved not-resolved lookup-timed-out lookup-failed route-present no-route route-timed-out route-failed connected connect-timed-out connect-failed skipped-no-tool skipped-no-resolver-address skipped-no-target skipped-budget-exhausted'

assert_vocabulary() {
  local file="$1" field list value
  for field in target method outcome; do
    case "${field}" in
    target)  list="${ALLOWED_TARGETS}" ;;
    method)  list="${ALLOWED_METHODS}" ;;
    outcome) list="${ALLOWED_OUTCOMES}" ;;
    esac
    while read -r value; do
      [[ -n "${value}" ]] || continue
      [[ " ${list} " == *" ${value} "* ]] \
        || fail "${file}: probe ${field} '${value}' is outside the allowed vocabulary"
    done < <(jq -r ".probes[].${field}" "${file}")
  done
}

assert_no_sentinels() {
  local file="$1" sentinel
  for sentinel in "${TOKEN_SENTINEL}" "${LOOKUP_HOST_SENTINEL}" "${RESOLVER_IP_SENTINEL}" \
    "${POD_IP_SENTINEL}" "${CONTROL_API_ADDRESS}" "${SEARCH_SENTINEL}" "${CLUSTER_ID_SENTINEL}" \
    'i/o timeout' 'no such host'; do
    assert_not_contains "${file}" "${sentinel}"
  done
}

# Index of the first line in the call log that starts with ${2}, or -1.
call_index() {
  local log="$1" prefix="$2" index=0 line
  while IFS= read -r line; do
    if [[ "${line}" == "${prefix}"* ]]; then
      echo "${index}"
      return 0
    fi
    index=$(( index + 1 ))
  done < "${log}"
  echo "-1"
}

# Occurrences of a fixed string in a file; zero when it is absent. Never echoes the
# string it counted.
count_occurrences() {
  local file="$1" value="$2"
  { grep -Fo -- "${value}" "${file}" || true; } | grep -c . || true
}

count_calls() {
  local log="$1" pattern="$2"
  grep -c -- "${pattern}" "${log}" || true
}

# A PATH holding only the mocks plus the real utilities the step needs, so that a tool
# the step must treat as absent really is absent.
make_tools_dir() {
  local tools_dir="$1" name real
  shift
  mkdir -p "${tools_dir}"
  for name in bash cat date grep sed awk gawk cut jq mktemp rm mv head tail tr wc env timeout chmod mkdir printf sort; do
    real=$(command -v "${name}" 2>/dev/null) || continue
    ln -sf "${real}" "${tools_dir}/${name}"
  done
  # Optional tools, linked only when the case wants them available for real.
  for name in "$@"; do
    real=$(command -v "${name}" 2>/dev/null) || continue
    ln -sf "${real}" "${tools_dir}/${name}"
  done
}

make_mocks() {
  local mock_dir="$1" with_dns_tools="$2"
  mkdir -p "${mock_dir}"

  cat > "${mock_dir}/rosa" <<'EOF'
#!/bin/bash
printf 'rosa %s %s\n' "${1:-}" "${2:-}" >> "${MOCK_STATE_DIR}/calls"
case "${1:-}" in
login)
  exit 0
  ;;
whoami)
  case "${MOCK_WHOAMI_MODE}" in
  ok)
    printf '{"AWS Account ID": "000000000000"}\n'
    exit 0
    ;;
  *)
    printf '%s\n' "${MOCK_WHOAMI_STDERR}" >&2
    exit "${MOCK_WHOAMI_EXIT}"
    ;;
  esac
  ;;
describe)
  cat "${MOCK_STATE_DIR}/cluster-describe.json"
  exit 0
  ;;
logs)
  printf 'mock install log\n'
  exit 0
  ;;
*)
  exit 0
  ;;
esac
EOF

  cat > "${mock_dir}/ocm" <<'EOF'
#!/bin/bash
printf 'ocm %s\n' "${1:-}" >> "${MOCK_STATE_DIR}/calls"
exit 1
EOF

  cat > "${mock_dir}/sleep" <<'EOF'
#!/bin/bash
printf 'sleep %s\n' "${1:-}" >> "${MOCK_STATE_DIR}/calls"
exit 0
EOF

  if [[ "${with_dns_tools}" == "true" ]]; then
    cat > "${mock_dir}/getent" <<EOF
#!/bin/bash
printf 'getent %s\n' "\${2:-}" >> "\${MOCK_STATE_DIR}/calls"
if [[ "\${MOCK_DNS_MODE}" == "slow" ]]; then
  ${REAL_SLEEP} 30
  exit 0
fi
case "\${2:-}" in
kubernetes.default.svc.cluster.local)
  printf '192.0.2.20 STREAM kubernetes.default.svc.cluster.local\n'
  exit 0
  ;;
*)
  exit 2
  ;;
esac
EOF

    cat > "${mock_dir}/dig" <<EOF
#!/bin/bash
host="\${*: -1}"
transport=udp
[[ "\$*" != *"+tcp"* ]] || transport=tcp
printf 'dig %s %s\n' "\${transport}" "\${host}" >> "\${MOCK_STATE_DIR}/calls"
if [[ "\${MOCK_DNS_MODE}" == "slow" ]]; then
  ${REAL_SLEEP} 30
  exit 0
fi
case "\${host}" in
kubernetes.default.svc.cluster.local)
  printf '192.0.2.20\n'
  exit 0
  ;;
*)
  if [[ "\${transport}" == "tcp" ]]; then
    printf '192.0.2.10\n'
    exit 0
  fi
  exit 9
  ;;
esac
EOF

    cat > "${mock_dir}/ip" <<'EOF'
#!/bin/bash
printf 'ip %s\n' "${1:-}" >> "${MOCK_STATE_DIR}/calls"
exit "${MOCK_IP_EXIT}"
EOF
  fi

  chmod +x "${mock_dir}"/*
}

write_resolv_conf() {
  local path="$1" mode="$2"
  case "${mode}" in
  absent)
    return 0
    ;;
  minimal)
    printf 'nameserver %s\n' "${RESOLVER_IP_SENTINEL}" > "${path}"
    ;;
  *)
    cat > "${path}" <<EOF
# fixture
search ${SEARCH_SENTINEL} svc.${SEARCH_SENTINEL} ${SEARCH_SENTINEL}
nameserver ${RESOLVER_IP_SENTINEL}
nameserver ${POD_IP_SENTINEL}
options ndots:5 timeout:2 attempts:3 edns0 trust-ad made-up-option
EOF
    ;;
  esac
}

# Run the real command script once. Case behaviour comes from the RUN_* variables so
# each test reads as a list of differences from the defaults.
run_case() {
  local case_name="$1"
  local case_dir="${TEST_ROOT}/${case_name}"
  local -a budget_env=()

  mkdir -p "${case_dir}"/{bin,tools,state,artifacts,shared,profile,tmp}
  make_mocks "${case_dir}/bin" "${RUN_DNS_TOOLS:-true}"
  make_tools_dir "${case_dir}/tools"
  write_resolv_conf "${case_dir}/resolv.conf" "${RUN_RESOLV:-full}"

  printf '%s' "${CLUSTER_ID_SENTINEL}" > "${case_dir}/shared/cluster-id"
  printf '%s' '{}' > "${case_dir}/shared/cluster-config"
  printf '%s' 'mock-aws-credentials' > "${case_dir}/profile/.awscred"
  printf '%s' "${TOKEN_SENTINEL}" > "${case_dir}/profile/ocm-token"
  cat > "${case_dir}/state/cluster-describe.json" <<EOF
{
  "state": "ready",
  "name": "${CLUSTER_ID_SENTINEL}",
  "infra_id": "${CLUSTER_ID_SENTINEL}-infra",
  "product": {"id": "rosa"},
  "dns": {"base_domain": "${SEARCH_SENTINEL}"},
  "api": {"url": "https://api.${CLUSTER_ID_SENTINEL}.${SEARCH_SENTINEL}:6443"},
  "console": {"url": "https://console.${CLUSTER_ID_SENTINEL}.${SEARCH_SENTINEL}"}
}
EOF

  [[ -z "${RUN_BUDGET:-}" ]] || budget_env=(OCM_ACCOUNT_DNS_BUDGET_SECONDS="${RUN_BUDGET}")

  RUN_STATUS=0
  RUN_DIR="${case_dir}"
  local -a trace_args=() trace_env=()
  # SHELLOPTS is exported as well as -x being passed, so the trace cases cover a child
  # shell that inherits tracing, not only the step's own shell.
  if [[ "${RUN_TRACE:-no}" == "yes" ]]; then
    trace_args=(-x)
    trace_env=(SHELLOPTS=xtrace)
  fi
  env -i \
    "${budget_env[@]}" \
    "${trace_env[@]}" \
    PATH="${case_dir}/bin:${case_dir}/tools" \
    HOME="${case_dir}" \
    TMPDIR="${case_dir}/tmp" \
    MOCK_STATE_DIR="${case_dir}/state" \
    MOCK_WHOAMI_MODE="${RUN_WHOAMI_MODE:-ok}" \
    MOCK_WHOAMI_EXIT="${RUN_WHOAMI_EXIT:-7}" \
    MOCK_WHOAMI_STDERR="${RUN_WHOAMI_STDERR:-}" \
    MOCK_DNS_MODE="${RUN_DNS_MODE:-mixed}" \
    MOCK_IP_EXIT="${RUN_IP_EXIT:-0}" \
    OCM_ACCOUNT_DNS_RESOLV_CONF="${case_dir}/resolv.conf" \
    KUBERNETES_SERVICE_HOST="${RUN_K8S_HOST-${CONTROL_API_ADDRESS}}" \
    KUBERNETES_SERVICE_PORT="${RUN_K8S_PORT-${CONTROL_API_CLOSED_PORT}}" \
    SHARED_DIR="${case_dir}/shared" \
    ARTIFACT_DIR="${case_dir}/artifacts" \
    CLUSTER_PROFILE_DIR="${case_dir}/profile" \
    LEASED_RESOURCE="us-east-1" \
    REGION="" \
    OCM_LOGIN_ENV="${RUN_OCM_ENV:-staging}" \
    HOSTED_CP="false" \
    CLUSTER_TIMEOUT="60" \
    bash "${trace_args[@]}" "${COMMAND_SCRIPT}" < /dev/null > "${case_dir}/output.log" 2>&1 || RUN_STATUS=$?
}

reset_case() {
  unset RUN_WHOAMI_MODE RUN_WHOAMI_EXIT RUN_WHOAMI_STDERR RUN_DNS_MODE RUN_DNS_TOOLS \
    RUN_RESOLV RUN_BUDGET RUN_K8S_HOST RUN_K8S_PORT RUN_IP_EXIT RUN_OCM_ENV RUN_TRACE
}

# A successful account lookup must be left completely alone: no evidence artifact, the
# readiness result still reached, and the step still exits zero.
test_success_is_untouched() {
  reset_case
  RUN_WHOAMI_MODE=ok
  run_case success

  assert_equals "${RUN_STATUS}" 0 "successful run exit status"
  assert_file_absent "${RUN_DIR}/artifacts/ocm-account-dns.json"
  assert_file_absent "${RUN_DIR}/artifacts/cluster-description.json"
  assert_file_exists "${RUN_DIR}/shared/api.url"
  assert_file_exists "${RUN_DIR}/shared/console.url"
  assert_file_exists "${RUN_DIR}/shared/infra_id"
  assert_contains "${RUN_DIR}/shared/cluster-type" 'rosa'
  assert_equals "$(count_calls "${RUN_DIR}/state/calls" 'rosa whoami')" 1 "account lookups"
  assert_not_contains "${RUN_DIR}/output.log" "${TOKEN_SENTINEL}"
  pass "a successful account lookup collects nothing and preserves the readiness result"
}

# The matching failure: one bounded collection, then the existing gather, then the
# original exit status.
test_matching_failure_collects_once() {
  reset_case
  RUN_WHOAMI_MODE=dns_timeout
  RUN_WHOAMI_EXIT=7
  RUN_WHOAMI_STDERR="${DNS_TIMEOUT_STDERR}"
  run_case matching

  local artifact="${RUN_DIR}/artifacts/ocm-account-dns.json"
  assert_equals "${RUN_STATUS}" 7 "failing run exit status"
  assert_file_exists "${artifact}"
  jq -e . "${artifact}" > /dev/null || fail "${artifact} is not valid JSON"

  assert_json "${artifact}" '.schema' 'rosa-cluster-wait-ready-cluster/ocm-account-dns/v1'
  assert_json "${artifact}" '.trigger' 'account-lookup-dns-io-timeout'
  assert_json "${artifact}" '.budget_seconds' '12'
  assert_json "${artifact}" '.budget_exhausted' 'false'
  assert_json "${artifact}" '.collected_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")' 'true'
  assert_json "${artifact}" '[.probes[] | select(.duration_ms | type != "number")] | length' '0'
  assert_json "${artifact}" '.probes | length' '7'
  assert_vocabulary "${artifact}"

  # resolv.conf is summarised, never copied.
  assert_json "${artifact}" '.resolv_conf.present' 'true'
  assert_json "${artifact}" '.resolv_conf.nameserver_count' '2'
  assert_json "${artifact}" '.resolv_conf.search_domain_count' '3'
  assert_json "${artifact}" '.resolv_conf.ndots' '5'
  assert_json "${artifact}" '.resolv_conf.timeout' '2'
  assert_json "${artifact}" '.resolv_conf.attempts' '3'
  assert_json "${artifact}" '.resolv_conf.edns0' 'true'
  assert_json "${artifact}" '.resolv_conf.trust_ad' 'true'
  assert_json "${artifact}" '.resolv_conf.rotate' 'false'
  assert_json "${artifact}" '.resolv_conf.other_option_count' '1'

  # The OCM target and the in-cluster control are each probed by system lookup and
  # explicitly against the configured resolver, with the two network controls beside
  # them.
  assert_probe "${artifact}" 'ocm-api' 'system-lookup' 'not-resolved'
  assert_probe "${artifact}" 'ocm-api' 'resolver-udp' 'lookup-failed'
  assert_probe "${artifact}" 'ocm-api' 'resolver-tcp' 'resolved'
  assert_probe "${artifact}" 'in-cluster-dns' 'system-lookup' 'resolved'
  assert_probe "${artifact}" 'in-cluster-dns' 'resolver-udp' 'resolved'
  assert_probe "${artifact}" 'configured-resolver' 'route-lookup' 'route-present'
  assert_probe "${artifact}" 'in-cluster-api' 'tcp-connect-no-dns' 'connect-failed'

  # The account lookup is still made exactly once.
  assert_equals "$(count_calls "${RUN_DIR}/state/calls" 'rosa whoami')" 1 "account lookups"
  pass "a DNS I/O timeout collects one bounded evidence artifact and keeps the exit status"
}

# A failure that is not a resolver I/O timeout must behave exactly as it did before.
test_nonmatching_failure_collects_nothing() {
  reset_case
  RUN_WHOAMI_MODE=no_such_host
  RUN_WHOAMI_EXIT=5
  RUN_WHOAMI_STDERR="${NO_SUCH_HOST_STDERR}"
  run_case nonmatching

  assert_equals "${RUN_STATUS}" 5 "failing run exit status"
  assert_file_absent "${RUN_DIR}/artifacts/ocm-account-dns.json"
  # The pre-existing crash gather still ran, and the lookup's stderr still reached the
  # step log.
  assert_file_exists "${RUN_DIR}/artifacts/cluster-description.json"
  assert_contains "${RUN_DIR}/output.log" 'no such host'
  assert_equals "$(count_calls "${RUN_DIR}/state/calls" 'rosa whoami')" 1 "account lookups"
  pass "a non-DNS account-lookup failure is unchanged"
}

# The evidence is collected before the pre-existing gather, and the gather still runs.
test_gather_order_and_status() {
  reset_case
  RUN_WHOAMI_MODE=dns_timeout
  RUN_WHOAMI_EXIT=3
  RUN_WHOAMI_STDERR="${DNS_TIMEOUT_STDERR}"
  run_case ordering

  local calls="${RUN_DIR}/state/calls"
  local first_probe describe_call logs_call
  first_probe=$(call_index "${calls}" 'getent ')
  describe_call=$(call_index "${calls}" 'rosa describe cluster')
  logs_call=$(call_index "${calls}" 'rosa logs install')

  assert_equals "${RUN_STATUS}" 3 "exit status is the account lookup's own status"
  [[ "${first_probe}" -ge 0 ]] || fail "no DNS probe was recorded"
  [[ "${describe_call}" -ge 0 ]] || fail "the pre-existing crash gather did not run"
  [[ "${logs_call}" -ge 0 ]] || fail "the pre-existing install-log gather did not run"
  [[ "${first_probe}" -lt "${describe_call}" ]] \
    || fail "evidence collection ran after the gather (probe ${first_probe}, gather ${describe_call})"
  assert_file_exists "${RUN_DIR}/artifacts/ocm-account-dns.json"
  assert_file_exists "${RUN_DIR}/artifacts/cluster-description.json"
  pass "evidence is collected before the existing gather and the original status is re-raised"
}

# Missing lookup tools are a skip, not an error, and the step still fails the same way.
test_absent_tools_soft_fail() {
  reset_case
  RUN_WHOAMI_MODE=dns_timeout
  RUN_WHOAMI_EXIT=7
  RUN_WHOAMI_STDERR="${DNS_TIMEOUT_STDERR}"
  RUN_DNS_TOOLS=false
  RUN_K8S_HOST=""
  run_case absent_tools

  local artifact="${RUN_DIR}/artifacts/ocm-account-dns.json"
  assert_equals "${RUN_STATUS}" 7 "failing run exit status"
  assert_file_exists "${artifact}"
  jq -e . "${artifact}" > /dev/null || fail "${artifact} is not valid JSON"
  assert_probe "${artifact}" 'ocm-api' 'system-lookup' 'skipped-no-tool'
  assert_probe "${artifact}" 'ocm-api' 'resolver-udp' 'skipped-no-tool'
  assert_probe "${artifact}" 'ocm-api' 'resolver-tcp' 'skipped-no-tool'
  assert_probe "${artifact}" 'in-cluster-dns' 'system-lookup' 'skipped-no-tool'
  assert_probe "${artifact}" 'in-cluster-dns' 'resolver-udp' 'skipped-no-tool'
  assert_probe "${artifact}" 'configured-resolver' 'route-lookup' 'skipped-no-tool'
  assert_probe "${artifact}" 'in-cluster-api' 'tcp-connect-no-dns' 'skipped-no-target'
  assert_vocabulary "${artifact}"
  pass "absent lookup tools and an absent control target are recorded as skips"
}

# Without a usable resolv.conf there is no resolver to query, and that too is a skip.
test_absent_resolv_conf_soft_fail() {
  reset_case
  RUN_WHOAMI_MODE=dns_timeout
  RUN_WHOAMI_EXIT=7
  RUN_WHOAMI_STDERR="${DNS_TIMEOUT_STDERR}"
  RUN_RESOLV=absent
  run_case absent_resolv_conf

  local artifact="${RUN_DIR}/artifacts/ocm-account-dns.json"
  assert_file_exists "${artifact}"
  assert_json "${artifact}" '.resolv_conf.present' 'false'
  assert_json "${artifact}" '.resolv_conf.nameserver_count' '0'
  assert_json "${artifact}" '.resolv_conf.ndots' 'null'
  assert_probe "${artifact}" 'ocm-api' 'resolver-udp' 'skipped-no-resolver-address'
  assert_probe "${artifact}" 'configured-resolver' 'route-lookup' 'skipped-no-resolver-address'
  # The system lookup does not need a resolver address and still runs.
  assert_probe "${artifact}" 'ocm-api' 'system-lookup' 'not-resolved'
  pass "an unreadable resolv.conf skips the resolver probes without failing"
}

# The collection is bounded: a probe that hangs is cut off, and the probes after it are
# skipped rather than allowed to overrun the shared budget.
test_collection_budget_is_bounded() {
  reset_case
  RUN_WHOAMI_MODE=dns_timeout
  RUN_WHOAMI_EXIT=7
  RUN_WHOAMI_STDERR="${DNS_TIMEOUT_STDERR}"
  RUN_DNS_MODE=slow
  RUN_BUDGET=2
  local started ended
  started=$(date +%s)
  run_case budget
  ended=$(date +%s)

  local artifact="${RUN_DIR}/artifacts/ocm-account-dns.json"
  assert_equals "${RUN_STATUS}" 7 "failing run exit status"
  assert_file_exists "${artifact}"
  assert_json "${artifact}" '.budget_seconds' '2'
  assert_json "${artifact}" '.budget_exhausted' 'true'
  assert_probe "${artifact}" 'ocm-api' 'system-lookup' 'lookup-timed-out'
  assert_json "${artifact}" '[.probes[] | select(.outcome == "skipped-budget-exhausted")] | length' '6'
  # The hanging probe was cut off well inside the budget, and the collection as a whole
  # never outlives it.
  assert_json "${artifact}" '[.probes[] | select(.duration_ms > 5000)] | length' '0'
  assert_json "${artifact}" '.elapsed_ms < 5000' 'true'
  (( ended - started < 30 )) || fail "the bounded collection took $(( ended - started ))s"
  pass "a hanging probe is cut off and the remaining budget is respected"
}

# Nothing read during the collection may reach the artifact.
test_artifact_is_free_of_identifying_values() {
  reset_case
  RUN_WHOAMI_MODE=dns_timeout
  RUN_WHOAMI_EXIT=7
  RUN_WHOAMI_STDERR="${DNS_TIMEOUT_STDERR}"
  run_case redaction

  local artifact="${RUN_DIR}/artifacts/ocm-account-dns.json"
  assert_file_exists "${artifact}"
  assert_no_sentinels "${artifact}"
  # The OCM API host the probes use is a target alias in the artifact, never a name.
  assert_not_contains "${artifact}" 'openshift.com'
  assert_not_contains "${artifact}" 'kubernetes.default'
  # The resolv.conf summary is counts, flags and known numeric options; no value read
  # out of the file is carried over as text.
  assert_json "${artifact}" '[.resolv_conf | to_entries[] | select(.value | type == "string")] | length' '0'
  # Numbers, labels and one timestamp only: no value in the file may look like an
  # address.
  if grep -Eq '[0-9]{1,3}(\.[0-9]{1,3}){3}' "${artifact}"; then
    fail "${artifact} contains something shaped like an IPv4 address"
  fi
  # The step log keeps the account lookup's own stderr, but never the step's token.
  assert_contains "${RUN_DIR}/output.log" 'i/o timeout'
  assert_not_contains "${RUN_DIR}/output.log" "${TOKEN_SENTINEL}"
  pass "the artifact carries no token, host name, address, search domain or raw output"
}

# The budget the tests shorten is not a step parameter, and a value that is not a
# positive number falls back to the 12 seconds CI always uses.
test_budget_is_fixed_in_ci() {
  assert_not_contains "${REF_FILE}" 'OCM_ACCOUNT_DNS_BUDGET_SECONDS'
  assert_not_contains "${REF_FILE}" 'OCM_ACCOUNT_DNS_RESOLV_CONF'

  reset_case
  RUN_WHOAMI_MODE=dns_timeout
  RUN_WHOAMI_EXIT=7
  RUN_WHOAMI_STDERR="${DNS_TIMEOUT_STDERR}"
  RUN_BUDGET='not-a-number'
  RUN_RESOLV=minimal
  run_case invalid_budget

  local artifact="${RUN_DIR}/artifacts/ocm-account-dns.json"
  assert_file_exists "${artifact}"
  assert_json "${artifact}" '.budget_seconds' '12'
  assert_json "${artifact}" '.budget_exhausted' 'false'
  assert_json "${artifact}" '.resolv_conf.nameserver_count' '1'
  assert_json "${artifact}" '.resolv_conf.search_domain_count' '0'
  assert_json "${artifact}" '.resolv_conf.ndots' 'null'
  pass "the budget is not a step parameter and an unusable value falls back to 12s"
}

# The OCM probe target comes from the mapping this step shares with its sibling steps,
# and it reaches the probes without ever reaching the artifact.
test_target_follows_the_ocm_env() {
  reset_case
  RUN_WHOAMI_MODE=dns_timeout
  RUN_WHOAMI_EXIT=7
  RUN_WHOAMI_STDERR="${DNS_TIMEOUT_STDERR}"
  RUN_OCM_ENV=production
  RUN_IP_EXIT=2
  run_case production_env

  local artifact="${RUN_DIR}/artifacts/ocm-account-dns.json"
  assert_file_exists "${artifact}"
  assert_contains "${RUN_DIR}/state/calls" 'getent api.openshift.com'
  assert_contains "${RUN_DIR}/state/calls" 'dig udp api.openshift.com'
  assert_contains "${RUN_DIR}/state/calls" 'dig tcp api.openshift.com'
  assert_not_contains "${RUN_DIR}/state/calls" 'api.stage.openshift.com'
  assert_not_contains "${artifact}" 'api.openshift.com'
  # An unroutable resolver is reported as such rather than as a failure of the step.
  assert_probe "${artifact}" 'configured-resolver' 'route-lookup' 'no-route'
  pass "the probe target follows OCM_LOGIN_ENV and stays out of the artifact"
}

# Trace regression.
#
# The step never enables tracing, but a caller can, and under "set -x" the shell echoes
# every command with its arguments expanded. The diagnostic path takes the configured
# resolver address, the OCM API host and the in-cluster API address as arguments, so
# without a guard it would disclose all three in the step log.
#
# The comparison below is between two runs of the real script under tracing that differ
# only in whether the new path executes: a resolver I/O timeout runs it, and a
# non-matching failure returns before any probe. The second run is the disclosure the
# step would produce without this path, measured from the script on disk, so it stays
# correct as the branch is rebased where a copy of an older revision would not. The
# probing run may add no sentinel class and no extra occurrence of any sentinel to it.
#
# Two classes are measured rather than required to be zero. The token, the host and the
# addresses in the lookup error reach the trace through the login and the standard
# error this step already emitted before this change; this test holds them equal and
# does not try to improve on pre-existing logging. The values the new path introduces
# are required to be absent outright.
test_tracing_adds_no_disclosure() {
  local -a classes=(
    "token:${TOKEN_SENTINEL}"
    "lookup-host:${LOOKUP_HOST_SENTINEL}"
    "resolver-address:${RESOLVER_IP_SENTINEL}"
    "pod-address:${POD_IP_SENTINEL}"
    "search-domain:${SEARCH_SENTINEL}"
    "cluster-id:${CLUSTER_ID_SENTINEL}"
    "in-cluster-api-address:${CONTROL_API_ADDRESS}"
  )
  local entry name value baseline_log collected_log baseline_count collected_count
  local baseline_dir collected_dir

  reset_case
  RUN_TRACE=yes
  RUN_WHOAMI_MODE=no_such_host
  RUN_WHOAMI_EXIT=7
  RUN_WHOAMI_STDERR="${TRACE_BASELINE_STDERR}"
  run_case trace_baseline
  assert_equals "${RUN_STATUS}" 7 "traced baseline exit status"
  baseline_dir="${RUN_DIR}"
  baseline_log="${RUN_DIR}/output.log"
  assert_file_absent "${baseline_dir}/artifacts/ocm-account-dns.json"

  reset_case
  RUN_TRACE=yes
  RUN_WHOAMI_MODE=dns_timeout
  RUN_WHOAMI_EXIT=7
  RUN_WHOAMI_STDERR="${DNS_TIMEOUT_STDERR}"
  run_case trace_collected
  assert_equals "${RUN_STATUS}" 7 "traced collecting exit status"
  collected_dir="${RUN_DIR}"
  collected_log="${RUN_DIR}/output.log"
  # The guard must not stop the collection from happening.
  assert_file_exists "${collected_dir}/artifacts/ocm-account-dns.json"
  assert_no_sentinels "${collected_dir}/artifacts/ocm-account-dns.json"
  # Tracing is restored for the pre-existing crash gather that runs after the guard.
  assert_file_exists "${collected_dir}/artifacts/cluster-description.json"

  # Report counts, never the values they counted.
  for entry in "${classes[@]}"; do
    name="${entry%%:*}"
    value="${entry#*:}"
    baseline_count=$(count_occurrences "${baseline_log}" "${value}")
    collected_count=$(count_occurrences "${collected_log}" "${value}")
    echo "     trace class ${name}: baseline=${baseline_count} with-collection=${collected_count}"
    (( collected_count <= baseline_count )) \
      || fail "tracing the collection added ${name} occurrences: ${baseline_count} -> ${collected_count}"
  done

  # The in-cluster API address and the OCM API host reach the step only through the new
  # path, so tracing it may not disclose them at all.
  collected_count=$(count_occurrences "${collected_log}" "${CONTROL_API_ADDRESS}")
  (( collected_count == 0 )) \
    || fail "the traced collection disclosed the in-cluster API address ${collected_count} time(s)"
  assert_not_contains "${collected_log}" 'api.stage.openshift.com'
  # The resolver address is in the lookup error either way, so require equality.
  baseline_count=$(count_occurrences "${baseline_log}" "${RESOLVER_IP_SENTINEL}")
  collected_count=$(count_occurrences "${collected_log}" "${RESOLVER_IP_SENTINEL}")
  (( collected_count == baseline_count )) \
    || fail "resolver-address occurrences changed: ${baseline_count} -> ${collected_count}"

  # The regression showed up as a jump in address-shaped trace lines; cap it at the
  # baseline.
  baseline_count=$(grep -Ec '[0-9]{1,3}(\.[0-9]{1,3}){3}' "${baseline_log}" || true)
  collected_count=$(grep -Ec '[0-9]{1,3}(\.[0-9]{1,3}){3}' "${collected_log}" || true)
  [[ -n "${baseline_count}" ]] || baseline_count=0
  [[ -n "${collected_count}" ]] || collected_count=0
  echo "     trace address-shaped lines: baseline=${baseline_count} with-collection=${collected_count}"
  (( collected_count <= baseline_count )) \
    || fail "tracing the collection added address-shaped lines: ${baseline_count} -> ${collected_count}"

  # Both runs were really traced, and the guard is scoped: the lookup being diagnosed
  # is still echoed, as it was before, and tracing is handed back afterwards so the
  # pre-existing crash gather is traced too.
  assert_contains "${baseline_log}" 'rosa whoami --output json'
  assert_contains "${collected_log}" 'rosa whoami --output json'
  assert_contains "${collected_log}" 'capture_diagnostics_on_crash'
  assert_contains "${collected_log}" 'rosa describe cluster'
  pass "tracing the collection adds no sentinel class and no extra occurrence"
}

# A traced run that never reaches the collection must be unaffected end to end.
test_tracing_is_restored_after_a_successful_lookup() {
  reset_case
  RUN_TRACE=yes
  RUN_WHOAMI_MODE=ok
  run_case trace_success

  assert_equals "${RUN_STATUS}" 0 "traced successful run exit status"
  assert_file_absent "${RUN_DIR}/artifacts/ocm-account-dns.json"
  # A command after the guarded region is still echoed, so tracing was handed back.
  assert_contains "${RUN_DIR}/output.log" 'AWS_ACCOUNT_ID_MASK='
  assert_contains "${RUN_DIR}/output.log" 'rosa describe cluster'
  assert_file_exists "${RUN_DIR}/shared/api.url"
  pass "tracing is handed back after a successful lookup"
}

require_tools

test_success_is_untouched
test_matching_failure_collects_once
test_nonmatching_failure_collects_nothing
test_gather_order_and_status
test_absent_tools_soft_fail
test_absent_resolv_conf_soft_fail
test_collection_budget_is_bounded
test_artifact_is_free_of_identifying_values
test_budget_is_fixed_in_ci
test_target_follows_the_ocm_env
test_tracing_adds_no_disclosure
test_tracing_is_restored_after_a_successful_lookup

echo "PASS: ${PASSED} rosa-cluster-wait-ready-cluster OCM account DNS evidence tests"
