#!/bin/bash

# Offline tests for the ServiceAccount token diagnostics of
# ci-operator/step-registry/rosa/operator/e2e/rosa-operator-e2e-commands.sh.
#
# Nothing here talks to a cluster. A mock `oc` on PATH answers the read-only
# calls the step makes, and each case asserts on the artifact the step writes.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/operator/e2e/rosa-operator-e2e-commands.sh"
REF_FILE="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/operator/e2e/rosa-operator-e2e-ref.yaml"
TEST_ROOT=$(mktemp -d)
CASE_NAME="none"

cleanup() {
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

fail() {
  echo "FAIL [${CASE_NAME}]: $*" >&2
  exit 1
}

pass() {
  echo "ok - ${CASE_NAME}"
}

assert_file_absent() {
  local file="$1"
  [[ ! -e "${file}" ]] || fail "expected no ${file}, got: $(cat "${file}")"
}

assert_file_present() {
  local file="$1"
  [[ -f "${file}" ]] || fail "expected ${file} to exist"
}

# Assert one key=value record. Reading the exact line keeps a test from passing
# on a substring of some other record.
assert_kv() {
  local file="$1" key="$2" expected="$3" actual
  assert_file_present "${file}"
  actual=$(grep -E "^${key}=" "${file}" || true)
  [[ -n "${actual}" ]] || fail "no record for ${key} in: $(cat "${file}")"
  [[ "${actual}" == "${key}=${expected}" ]] || fail "expected ${key}=${expected}, got ${actual}"
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  # `grep -Fq` on a file that is not there exits nonzero, which would make this
  # assertion pass without reading anything. Require the file, so "the step
  # never asked the cluster for X" cannot quietly become "there was no log".
  assert_file_present "${file}"
  if grep -Fq -- "${unexpected}" "${file}"; then
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

# Every record that describes the selected workload, or is derived from one
# that does. An answer whose identity could not be confirmed must leave all of
# them unobserved: reporting any one of them would put another object's facts,
# or an inferred default, under the selected workload's name.
assert_no_workload_facts_recorded() {
  local file="$1" key
  for key in \
    service_account \
    service_account_found \
    workload_automount_service_account_token \
    service_account_automount_service_account_token \
    effective_automount_service_account_token \
    workload_template_projected_service_account_token_sources \
    desired_replicas \
    status_replicas \
    ready_replicas \
    available_replicas \
    unavailable_replicas \
    pods_observed \
    pods_truncated \
    pods_ready \
    pods_not_ready \
    pods_ready_unknown \
    pods_with_projected_service_account_token \
    pods_without_projected_service_account_token \
    pods_automount_service_account_token_true \
    pods_automount_service_account_token_false \
    pods_automount_service_account_token_unset \
    pod_projected_service_account_token_expiration_seconds; do
    assert_kv "${file}" "${key}" unknown
  done
  # And the reads those fields would have selected are never made. The
  # ServiceAccount read is the one an unconfirmed identity used to reach, by
  # way of the account name it carried; the pod read has always been gated on
  # a confirmed workload, so that line is a standing guard rather than a
  # check on the behaviour this helper was written for.
  assert_not_contains "${MOCK_DIR}/argv.log" "get serviceaccount"
  assert_not_contains "${MOCK_DIR}/argv.log" "get pods"
}

# The whole point of the artifact is that it is bounded: a reader, and a
# security review, must be able to rely on every record being a closed
# vocabulary term or a small integer. Assert that against the vocabulary
# itself, so a value read out of cluster state cannot pass as one.
#
# The only exception is workload_name, which is the name the step was
# configured with in the public ci-operator config, not a cluster read.
SA_TOKEN_VOCABULARY='unknown|unset|true|false|none|mixed|default|named|collected|incomplete|unavailable|ok|deployment|cli_unavailable|workload_not_selected|workload_not_found|workload_read_failed|namespace_unavailable|[0-9]{1,10}'
assert_bounded_records() {
  local file="$1" line
  assert_file_present "${file}"
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    [[ "${line}" != \#* ]] || continue
    if [[ "${line}" == workload_name=* ]]; then
      [[ "${line}" =~ ^workload_name=[a-z0-9.-]{1,253}$ ]] \
        || fail "workload_name is not an object name: ${line}"
      continue
    fi
    [[ "${line}" =~ ^[a-z_]+=(${SA_TOKEN_VOCABULARY})$ ]] \
      || fail "record is not a closed-vocabulary key=value pair: ${line}"
  done < "${file}"
}

# Guard the key set so a later edit cannot quietly add a field that was never
# reviewed for what it may disclose.
assert_exact_keys() {
  local file="$1" actual expected
  assert_file_present "${file}"
  actual=$(grep -oE '^[a-z_]+=' "${file}" | tr -d '=' | sort | tr '\n' ' ')
  expected=$(printf '%s\n' \
    available_replicas \
    desired_replicas \
    effective_automount_service_account_token \
    pod_projected_service_account_token_expiration_seconds \
    pods_automount_service_account_token_false \
    pods_automount_service_account_token_true \
    pods_automount_service_account_token_unset \
    pods_not_ready \
    pods_observed \
    pods_ready \
    pods_ready_unknown \
    pods_truncated \
    pods_with_projected_service_account_token \
    pods_without_projected_service_account_token \
    ready_replicas \
    reason \
    schema \
    service_account \
    service_account_automount_service_account_token \
    service_account_found \
    status \
    status_replicas \
    unavailable_replicas \
    workload_automount_service_account_token \
    workload_found \
    workload_kind \
    workload_name \
    workload_template_projected_service_account_token_sources \
    | sort | tr '\n' ' ')
  [[ "${actual}" == "${expected}" ]] || fail "unexpected key set: ${actual}"
}

# A mock `oc` that answers only the read-only calls the step makes. Each answer
# comes from a file in MOCK_DIR, and the suffix picks which of the three
# answers the step has to tell apart:
#
#   <key>           the read succeeds and returns this content
#   (no file)       the read succeeds and the field is unset
#   <key>.absent    the object does not exist
#   <key>.fail      the read is refused
#   <key>.timeout   the read does not complete
#   <key>.unmarked  the read answers, but drops the literal text it was asked
#                   for, as a CLI that prefixed a warning to stdout would
#   old_cli         the CLI is too old to know --ignore-not-found
#
# The absent, refused and timed-out cases are deliberately distinct, because
# the whole point of the diagnostics is that only the first of them is a
# negative result.
install_mock_oc() {
  local bin_dir="$1"
  mkdir -p "${bin_dir}"
  cat > "${bin_dir}/oc" <<'EOF'
#!/bin/bash
set -o nounset
argv=("$@")
args="$*"
mock="${MOCK_DIR}"

# Every invocation is logged so the tests can assert what the step did and did
# not ask the cluster for.
printf '%s\n' "${args}" >> "${mock}/argv.log"

# True when the request asked for NotFound to be treated as success. The mock
# honours the flag the way `kubectl get` does rather than assuming it: a named
# GET of an absent object succeeds with no output when the flag is set, and
# fails when it is not.
wants_ignore_not_found() {
  local arg
  for arg in "${argv[@]}"; do
    [[ "${arg}" != "--ignore-not-found" ]] || return 0
  done
  return 1
}

# A CLI that predates --ignore-not-found rejects the flag outright rather than
# ignoring it, which is what makes the step's degradation safe: no answer at
# all, rather than a wrong one.
if [[ -f "${mock}/old_cli" ]] && wants_ignore_not_found; then
  echo "mock: unknown flag: --ignore-not-found" >&2
  exit 1
fi

# Echo the literal text the printer would copy to the output verbatim, which
# is everything in the jsonpath ahead of its first "{". Deriving it from the
# request instead of hard-coding it keeps the tests honest about whatever
# marker the step chooses, and about it being literal text.
#
# Only the leading run is emulated. The "|" separators the workload read puts
# between its braces are literal text too, but the answers below spell those
# out themselves rather than deriving them.
literal_prefix() {
  local arg
  [[ ! -f "${mock}/$1.unmarked" ]] || return 0
  for arg in "${argv[@]}"; do
    case "${arg}" in
      jsonpath=*)
        arg="${arg#jsonpath=}"
        printf '%s' "${arg%%\{*}"
        return 0
        ;;
    esac
  done
}

# An object that is not there. The error text names one, to prove the step
# never passes any of it on.
respond_absent() {
  if wants_ignore_not_found; then
    exit 0
  fi
  echo "mock: Error from server (NotFound): $1 \"secret-object-name-xyz\" not found" >&2
  exit 1
}

respond() {
  local key="$1"
  if [[ -f "${mock}/${key}.fail" ]]; then
    echo "mock: error reading ${key}: pods \"secret-pod-name-xyz\" is forbidden" >&2
    exit 1
  fi
  if [[ -f "${mock}/${key}.timeout" ]]; then
    echo "mock: error reading ${key}: Client.Timeout exceeded while awaiting headers" >&2
    exit 1
  fi
  if [[ -f "${mock}/${key}.absent" ]]; then
    respond_absent "${key}"
  fi
  literal_prefix "${key}"
  if [[ -f "${mock}/${key}" ]]; then
    cat "${mock}/${key}"
  fi
  exit 0
}

field() {
  if [[ -f "${mock}/$1" ]]; then
    cat "${mock}/$1"
  fi
}

case "${args}" in
  whoami*)
    echo "mock-user"
    exit 0
    ;;
  "get namespace "*)
    respond namespace
    ;;
  "get pods "*)
    respond pods
    ;;
  "get serviceaccount "*)
    respond sa_automount
    ;;
  "get events "*)
    exit 0
    ;;
  "get deployment "*)
    if [[ -f "${mock}/deployment.fail" ]]; then
      echo "mock: Error from server (Forbidden): deployments.apps \"secret-object-name-xyz\" is forbidden" >&2
      exit 1
    fi
    if [[ -f "${mock}/deployment.timeout" ]]; then
      echo "mock: Get \"https://secret.cluster.example.com/apis/apps/v1\": Client.Timeout exceeded while awaiting headers" >&2
      exit 1
    fi
    if [[ -f "${mock}/deployment.absent" ]]; then
      respond_absent deployments.apps
    fi
    case "${args}" in
      *go-template*)
        respond selector
        ;;
      *jsonpath*)
        # The step reads the whole workload in a single call, behind whatever
        # literal text its jsonpath puts in front of the fields.
        literal_prefix deployment
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s' \
          "$(field deployment_name)" \
          "$(field deployment_sa)" \
          "$(field deployment_automount)" \
          "$(field deployment_spec_replicas)" \
          "$(field deployment_status_replicas)" \
          "$(field deployment_ready_replicas)" \
          "$(field deployment_available_replicas)" \
          "$(field deployment_unavailable_replicas)" \
          "$(field deployment_token_sources)"
        exit 0
        ;;
      *) exit 0 ;;
    esac
    ;;
  *)
    exit 0
    ;;
esac
EOF
  chmod 0755 "${bin_dir}/oc"
}

# A deployment that is wired the way a healthy one is: the template leaves
# automount at its default, the ServiceAccount exists, and every pod has the
# token volume the admission plugin projected.
write_healthy_mock() {
  local mock="$1"
  mkdir -p "${mock}"
  echo -n "ocm-agent" > "${mock}/deployment_name"
  echo -n "ocm-agent" > "${mock}/deployment_sa"
  echo -n "1" > "${mock}/deployment_spec_replicas"
  echo -n "1" > "${mock}/deployment_status_replicas"
  echo -n "1" > "${mock}/deployment_ready_replicas"
  echo -n "1" > "${mock}/deployment_available_replicas"
  echo -n "app=ocm-agent," > "${mock}/selector"
  printf 'True||3607\n' > "${mock}/pods"
}

# Run one case: reset the once-per-step guard, point the helpers at a fresh
# artifact directory, and call the collector the way the exit trap does.
run_collect() {
  local rc="$1" signal="$2"
  SA_TOKEN_DIAGNOSTICS_DONE=false
  collect_sa_token_diagnostics "${rc}" "${signal}"
}

new_case() {
  CASE_NAME="$1"
  ARTIFACT_DIR="${TEST_ROOT}/artifacts/${CASE_NAME}"
  MOCK_DIR="${TEST_ROOT}/mocks/${CASE_NAME}"
  ARTIFACT="${ARTIFACT_DIR}/sa-token-diagnostics.txt"
  mkdir -p "${ARTIFACT_DIR}" "${MOCK_DIR}"
  export ARTIFACT_DIR MOCK_DIR
}

# ---------------------------------------------------------------------------
# Load the helpers out of the step script. Sourcing the whole script would run
# the step, so only the marked, side-effect-free block is taken.
# ---------------------------------------------------------------------------
HELPERS="${TEST_ROOT}/helpers.sh"
awk '
  /^# BEGIN: sa-token-diagnostics helpers$/ { flag = 1; next }
  /^# END: sa-token-diagnostics helpers$/   { flag = 0 }
  flag
' "${COMMAND_SCRIPT}" > "${HELPERS}"
[[ -s "${HELPERS}" ]] || fail "no sa-token-diagnostics helper block in ${COMMAND_SCRIPT}"
grep -q 'collect_sa_token_diagnostics()' "${HELPERS}" \
  || fail "helper block does not define collect_sa_token_diagnostics"

MOCK_BIN="${TEST_ROOT}/bin"
install_mock_oc "${MOCK_BIN}"
export PATH="${MOCK_BIN}:${PATH}"

export OPERATOR_NAME="ocm-agent-operator"
export OPERATOR_NAMESPACE="openshift-ocm-agent-operator"
export SA_TOKEN_DIAGNOSTICS_DEPLOYMENT="ocm-agent"
export COLLECT_SA_TOKEN_DIAGNOSTICS=""
ARTIFACT=""
ARTIFACT_DIR=""
MOCK_DIR=""

# shellcheck source=/dev/null
source "${HELPERS}"

# ---------------------------------------------------------------------------
# Default off: an operator that did not opt in gets nothing, even when it fails.
# ---------------------------------------------------------------------------
new_case "default-off"
write_healthy_mock "${MOCK_DIR}"
COLLECT_SA_TOKEN_DIAGNOSTICS=""
run_collect 1 ""
assert_file_absent "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# Failure only: an opted-in step that is on its way to success gets nothing.
# ---------------------------------------------------------------------------
new_case "success-writes-nothing"
write_healthy_mock "${MOCK_DIR}"
COLLECT_SA_TOKEN_DIAGNOSTICS="true"
run_collect 0 ""
assert_file_absent "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A termination is a failure: the outcome is already lost, so collect.
# ---------------------------------------------------------------------------
new_case "termination-collects"
write_healthy_mock "${MOCK_DIR}"
COLLECT_SA_TOKEN_DIAGNOSTICS="true"
run_collect 0 "terminated"
assert_kv "${ARTIFACT}" status collected
pass

# ---------------------------------------------------------------------------
# The healthy failure case: every fact observed, nothing unknown.
# ---------------------------------------------------------------------------
new_case "collected"
write_healthy_mock "${MOCK_DIR}"
run_collect 1 ""
assert_exact_keys "${ARTIFACT}"
assert_bounded_records "${ARTIFACT}"
assert_kv "${ARTIFACT}" schema 1
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" reason ok
assert_kv "${ARTIFACT}" workload_kind deployment
assert_kv "${ARTIFACT}" workload_name ocm-agent
assert_kv "${ARTIFACT}" workload_found true
assert_kv "${ARTIFACT}" service_account named
assert_kv "${ARTIFACT}" service_account_found true
assert_kv "${ARTIFACT}" workload_automount_service_account_token unset
assert_kv "${ARTIFACT}" service_account_automount_service_account_token unset
assert_kv "${ARTIFACT}" effective_automount_service_account_token true
assert_kv "${ARTIFACT}" workload_template_projected_service_account_token_sources 0
assert_kv "${ARTIFACT}" desired_replicas 1
assert_kv "${ARTIFACT}" status_replicas 1
assert_kv "${ARTIFACT}" ready_replicas 1
assert_kv "${ARTIFACT}" available_replicas 1
assert_kv "${ARTIFACT}" unavailable_replicas 0
assert_kv "${ARTIFACT}" pods_observed 1
assert_kv "${ARTIFACT}" pods_truncated false
assert_kv "${ARTIFACT}" pods_ready 1
assert_kv "${ARTIFACT}" pods_not_ready 0
assert_kv "${ARTIFACT}" pods_ready_unknown 0
assert_kv "${ARTIFACT}" pods_with_projected_service_account_token 1
assert_kv "${ARTIFACT}" pods_without_projected_service_account_token 0
assert_kv "${ARTIFACT}" pods_automount_service_account_token_unset 1
assert_kv "${ARTIFACT}" pod_projected_service_account_token_expiration_seconds 3607
# The snapshot must say so itself, so no reader mistakes it for a test of
# whether the token works.
grep -q "NOT an" "${ARTIFACT}" || fail "artifact does not disclaim being an authentication test"
# Read-only, and nothing but the calls this diagnostic is allowed to make.
while IFS= read -r logged; do
  [[ -n "${logged}" ]] || continue
  case "${logged}" in
    "get namespace "*|"get deployment "*|"get serviceaccount "*|"get pods "*) ;;
    *) fail "unexpected cluster call: ${logged}" ;;
  esac
done < "${MOCK_DIR}/argv.log"
# One read of the workload, not one read per field.
[[ $(grep -c '^get deployment .*jsonpath' "${MOCK_DIR}/argv.log") -eq 1 ]] \
  || fail "expected exactly one jsonpath read of the deployment"
pass

# ---------------------------------------------------------------------------
# The replica counters all arrive from one "|"-separated read, so their order
# is the only thing that puts each value under the right key. Give every one of
# them a different value: with the healthy fixture's 1/1/1/1 any two of them
# could be transposed and nothing would notice.
# ---------------------------------------------------------------------------
new_case "replica-counters-are-not-transposed"
write_healthy_mock "${MOCK_DIR}"
echo -n "5" > "${MOCK_DIR}/deployment_spec_replicas"
echo -n "4" > "${MOCK_DIR}/deployment_status_replicas"
echo -n "3" > "${MOCK_DIR}/deployment_ready_replicas"
echo -n "2" > "${MOCK_DIR}/deployment_available_replicas"
echo -n "1" > "${MOCK_DIR}/deployment_unavailable_replicas"
run_collect 1 ""
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" desired_replicas 5
assert_kv "${ARTIFACT}" status_replicas 4
assert_kv "${ARTIFACT}" ready_replicas 3
assert_kv "${ARTIFACT}" available_replicas 2
assert_kv "${ARTIFACT}" unavailable_replicas 1
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A pod that answers nothing -- no Ready condition, no automount setting, no
# projected token -- is a real pod, and the one a stuck workload produces. It
# must be counted, not dropped.
# ---------------------------------------------------------------------------
new_case "pods-with-no-fields-are-counted"
write_healthy_mock "${MOCK_DIR}"
printf '||\n||\nFalse||\n' > "${MOCK_DIR}/pods"
run_collect 1 ""
assert_kv "${ARTIFACT}" pods_observed 3
assert_kv "${ARTIFACT}" pods_ready 0
assert_kv "${ARTIFACT}" pods_not_ready 1
assert_kv "${ARTIFACT}" pods_ready_unknown 2
assert_kv "${ARTIFACT}" pods_without_projected_service_account_token 3
assert_kv "${ARTIFACT}" pods_automount_service_account_token_unset 3
pass

# ---------------------------------------------------------------------------
# Writing the artifact twice would double-report a timed-out job, where both
# the TERM and the EXIT trap fire.
# ---------------------------------------------------------------------------
new_case "collected-once"
write_healthy_mock "${MOCK_DIR}"
SA_TOKEN_DIAGNOSTICS_DONE=false
collect_sa_token_diagnostics 1 "terminated"
echo "sentinel" >> "${ARTIFACT}"
collect_sa_token_diagnostics 1 ""
grep -Fq "sentinel" "${ARTIFACT}" || fail "artifact was rewritten by the second trap"
pass

# ---------------------------------------------------------------------------
# No workload selected: say so, and read nothing.
# ---------------------------------------------------------------------------
new_case "workload-not-selected"
write_healthy_mock "${MOCK_DIR}"
SA_TOKEN_DIAGNOSTICS_DEPLOYMENT=""
run_collect 1 ""
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason workload_not_selected
assert_kv "${ARTIFACT}" workload_name unknown
assert_kv "${ARTIFACT}" workload_found unknown
assert_kv "${ARTIFACT}" pods_observed unknown
assert_bounded_records "${ARTIFACT}"
SA_TOKEN_DIAGNOSTICS_DEPLOYMENT="ocm-agent"
pass

# ---------------------------------------------------------------------------
# A name that is not a Kubernetes object name is never sent to the cluster.
# ---------------------------------------------------------------------------
new_case "workload-name-rejected"
write_healthy_mock "${MOCK_DIR}"
SA_TOKEN_DIAGNOSTICS_DEPLOYMENT="ocm agent; rm -rf /"
run_collect 1 ""
SA_TOKEN_DIAGNOSTICS_DEPLOYMENT="ocm-agent"
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason workload_not_selected
assert_kv "${ARTIFACT}" workload_name unknown
assert_not_contains "${ARTIFACT}" "rm -rf"
# The point of the validator is that the name never reaches the CLI at all,
# not merely that it stays out of the artifact.
assert_file_absent "${MOCK_DIR}/argv.log"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# "unknown" is the word the artifact uses for a fact it did not observe, and it
# is also a legal object name. A workload actually called that must be read and
# reported like any other, not refused as though its name had failed
# validation -- the sentinel belongs to the artifact's vocabulary, not to the
# set of names a cluster may use.
# ---------------------------------------------------------------------------
new_case "workload-named-unknown"
write_healthy_mock "${MOCK_DIR}"
echo -n "unknown" > "${MOCK_DIR}/deployment_name"
SA_TOKEN_DIAGNOSTICS_DEPLOYMENT="unknown"
run_collect 1 ""
SA_TOKEN_DIAGNOSTICS_DEPLOYMENT="ocm-agent"
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" reason ok
assert_kv "${ARTIFACT}" workload_name unknown
assert_kv "${ARTIFACT}" workload_found true
assert_kv "${ARTIFACT}" service_account named
assert_kv "${ARTIFACT}" ready_replicas 1
assert_kv "${ARTIFACT}" pods_observed 1
grep -Fq "get deployment unknown" "${MOCK_DIR}/argv.log" \
  || fail "the workload was never read"
assert_exact_keys "${ARTIFACT}"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# Namespace unreadable: unavailable, not a pile of false negatives.
# ---------------------------------------------------------------------------
new_case "namespace-unavailable"
write_healthy_mock "${MOCK_DIR}"
touch "${MOCK_DIR}/namespace.fail"
run_collect 1 ""
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason namespace_unavailable
assert_kv "${ARTIFACT}" workload_found unknown
assert_kv "${ARTIFACT}" service_account unknown
assert_kv "${ARTIFACT}" ready_replicas unknown
pass

# ---------------------------------------------------------------------------
# Workload missing: the one case where a negative is actually observed. The
# API server answered that the deployment is not there, so the artifact may
# say so.
# ---------------------------------------------------------------------------
new_case "workload-not-found"
write_healthy_mock "${MOCK_DIR}"
touch "${MOCK_DIR}/deployment.absent"
run_collect 1 ""
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason workload_not_found
assert_kv "${ARTIFACT}" workload_found false
assert_kv "${ARTIFACT}" workload_name ocm-agent
assert_kv "${ARTIFACT}" pods_observed unknown
assert_kv "${ARTIFACT}" service_account_found unknown
assert_exact_keys "${ARTIFACT}"
assert_bounded_records "${ARTIFACT}"
# The step asked for NotFound to be an answer rather than an error on the
# object read itself, which is what makes this absence a verified one instead
# of a guess. Anchored to the workload read: the flag being on some other call
# would not make this absence verified.
grep -qE '^get deployment .*--ignore-not-found' "${MOCK_DIR}/argv.log" \
  || fail "the workload read did not ask for not-found to be distinguishable"
# A workload that is not there has no ServiceAccount and no pods to read.
assert_not_contains "${MOCK_DIR}/argv.log" "get serviceaccount"
assert_not_contains "${MOCK_DIR}/argv.log" "get pods"
pass

# ---------------------------------------------------------------------------
# A forbidden workload read is NOT a missing workload. The step could not see
# the deployment; saying it is absent would point the reader of a failed job
# at a deployment that is very likely running.
# ---------------------------------------------------------------------------
new_case "workload-forbidden"
write_healthy_mock "${MOCK_DIR}"
touch "${MOCK_DIR}/deployment.fail"
run_collect 1 ""
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason workload_read_failed
assert_kv "${ARTIFACT}" workload_found unknown
assert_kv "${ARTIFACT}" workload_name ocm-agent
assert_kv "${ARTIFACT}" pods_observed unknown
assert_kv "${ARTIFACT}" desired_replicas unknown
assert_kv "${ARTIFACT}" effective_automount_service_account_token unknown
# None of the server's error text, including the object name it quotes, may
# reach the artifact.
assert_not_contains "${ARTIFACT}" "secret-object-name-xyz"
assert_not_contains "${ARTIFACT}" "is forbidden"
assert_bounded_records "${ARTIFACT}"
assert_exact_keys "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A timed-out workload read is an unknown for the same reason: no answer came
# back, so there is nothing to report but that.
# ---------------------------------------------------------------------------
new_case "workload-read-times-out"
write_healthy_mock "${MOCK_DIR}"
touch "${MOCK_DIR}/deployment.timeout"
run_collect 1 ""
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason workload_read_failed
assert_kv "${ARTIFACT}" workload_found unknown
assert_kv "${ARTIFACT}" workload_name ocm-agent
assert_kv "${ARTIFACT}" desired_replicas unknown
assert_kv "${ARTIFACT}" pods_observed unknown
assert_kv "${ARTIFACT}" effective_automount_service_account_token unknown
# The timeout message carries a cluster URL; none of it may be reproduced.
assert_not_contains "${ARTIFACT}" "secret.cluster.example.com"
assert_not_contains "${ARTIFACT}" "Client.Timeout"
assert_exact_keys "${ARTIFACT}"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A CLI too old to know --ignore-not-found rejects it outright. The step must
# degrade to an unknown, which is the safe direction: it never reports a
# healthy workload as missing just because it could not ask the question.
# ---------------------------------------------------------------------------
new_case "cli-too-old-for-ignore-not-found"
write_healthy_mock "${MOCK_DIR}"
touch "${MOCK_DIR}/old_cli"
run_collect 1 ""
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason workload_read_failed
assert_kv "${ARTIFACT}" workload_found unknown
assert_not_contains "${ARTIFACT}" "unknown flag"
assert_exact_keys "${ARTIFACT}"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A forbidden ServiceAccount read is an unknown, not a missing account, and it
# must not collapse the effective value into a confident answer.
# ---------------------------------------------------------------------------
new_case "serviceaccount-forbidden"
write_healthy_mock "${MOCK_DIR}"
touch "${MOCK_DIR}/sa_automount.fail"
run_collect 1 ""
assert_kv "${ARTIFACT}" status incomplete
assert_kv "${ARTIFACT}" reason ok
assert_kv "${ARTIFACT}" service_account_found unknown
assert_kv "${ARTIFACT}" service_account_automount_service_account_token unknown
assert_kv "${ARTIFACT}" effective_automount_service_account_token unknown
# The mock's error text names a pod; none of it may reach the artifact.
assert_not_contains "${ARTIFACT}" "secret-pod-name-xyz"
assert_not_contains "${ARTIFACT}" "mock: error"
assert_not_contains "${ARTIFACT}" "is forbidden"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A ServiceAccount that is verifiably not there is a negative the artifact may
# report. Its automount value still is not: there is no object to hold one, so
# it stays unknown and the artifact says it is incomplete.
# ---------------------------------------------------------------------------
new_case "serviceaccount-not-found"
write_healthy_mock "${MOCK_DIR}"
touch "${MOCK_DIR}/sa_automount.absent"
run_collect 1 ""
assert_kv "${ARTIFACT}" status incomplete
assert_kv "${ARTIFACT}" reason ok
assert_kv "${ARTIFACT}" workload_found true
assert_kv "${ARTIFACT}" service_account named
assert_kv "${ARTIFACT}" service_account_found false
assert_kv "${ARTIFACT}" service_account_automount_service_account_token unknown
assert_kv "${ARTIFACT}" effective_automount_service_account_token unknown
assert_not_contains "${ARTIFACT}" "secret-object-name-xyz"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# The regression this separation must not introduce: a ServiceAccount that
# EXISTS with automountServiceAccountToken unset reads back as an empty value,
# exactly like an object that is not there. Telling them apart on emptiness
# alone would report a healthy account as missing, so the read is required to
# answer with the literal marker its jsonpath asked for.
# ---------------------------------------------------------------------------
new_case "serviceaccount-present-with-unset-automount"
write_healthy_mock "${MOCK_DIR}"
# An existing object whose selected field is unset: the read returns the
# marker and nothing else, which is the shape an absent object would have
# had without it. Spelled out rather than left implicit in the healthy
# fixture, because this empty answer is the whole hazard.
: > "${MOCK_DIR}/sa_automount"
run_collect 1 ""
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" reason ok
assert_kv "${ARTIFACT}" service_account_found true
assert_kv "${ARTIFACT}" service_account_automount_service_account_token unset
assert_kv "${ARTIFACT}" effective_automount_service_account_token true
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# An answer that is not an answer to this request: a CLI that dropped the
# literal text the jsonpath asked for, as one prefixing a warning to stdout
# would. The step reports no answer rather than parsing what it got, so a
# ServiceAccount is never recorded as read on the strength of it.
# ---------------------------------------------------------------------------
new_case "serviceaccount-answer-without-marker"
write_healthy_mock "${MOCK_DIR}"
echo -n "true" > "${MOCK_DIR}/sa_automount"
touch "${MOCK_DIR}/sa_automount.unmarked"
run_collect 1 ""
assert_kv "${ARTIFACT}" status incomplete
assert_kv "${ARTIFACT}" reason ok
assert_kv "${ARTIFACT}" workload_found true
assert_kv "${ARTIFACT}" service_account_found unknown
assert_kv "${ARTIFACT}" service_account_automount_service_account_token unknown
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A workload that answers to no name is an unknown, not a missing workload and
# not a read one. This is the guard on the name the object answered with, which
# the marker does not cover: every field, including the name, reads back unset,
# so the answer is well-formed but cannot be confirmed to describe the workload
# that was asked for.
#
# An unverified identity must take its dependent facts down with it. Every
# other field of that answer describes whatever did answer, so recording any of
# them -- or making the reads they select -- would put another object's facts,
# or an inferred default, under this workload's heading.
# ---------------------------------------------------------------------------
new_case "workload-answering-to-no-name"
write_healthy_mock "${MOCK_DIR}"
for field in deployment_name deployment_sa deployment_spec_replicas \
  deployment_status_replicas deployment_ready_replicas \
  deployment_available_replicas; do
  rm -f "${MOCK_DIR}/${field}"
done
run_collect 1 ""
# The object answered to no name at all, which is not the name that was asked
# for, so the workload record is an unknown rather than a missing workload.
assert_kv "${ARTIFACT}" reason ok
assert_kv "${ARTIFACT}" workload_found unknown
assert_kv "${ARTIFACT}" status incomplete
# An absent serviceAccountName is the namespace default only for a workload
# that was confirmed to be the selected one. Here it is one more unread field,
# as is everything else that answer carried.
assert_no_workload_facts_recorded "${ARTIFACT}"
assert_exact_keys "${ARTIFACT}"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# The other half of the same guard, and the one that would be read as fact: an
# answer that names a DIFFERENT workload. Every field beside the name is
# populated and plausible, so recording any of it would describe the wrong
# deployment under the selected one's name -- and would send the reader of a
# failed job to the wrong workload with full confidence.
# ---------------------------------------------------------------------------
new_case "workload-answering-to-another-name"
write_healthy_mock "${MOCK_DIR}"
echo -n "ocm-agent-canary" > "${MOCK_DIR}/deployment_name"
echo -n "false" > "${MOCK_DIR}/deployment_automount"
echo -n "3" > "${MOCK_DIR}/deployment_ready_replicas"
echo -n "3600" > "${MOCK_DIR}/deployment_token_sources"
run_collect 1 ""
assert_kv "${ARTIFACT}" reason ok
assert_kv "${ARTIFACT}" status incomplete
assert_kv "${ARTIFACT}" workload_found unknown
# The name recorded stays the one the step was configured with, never the one
# the cluster answered with.
assert_kv "${ARTIFACT}" workload_name ocm-agent
# Not one fact of the object that did answer is reported, even though every
# one of them came back populated and plausible.
assert_no_workload_facts_recorded "${ARTIFACT}"
# The name the cluster answered with is a cluster read, and never written out.
assert_not_contains "${ARTIFACT}" "ocm-agent-canary"
assert_exact_keys "${ARTIFACT}"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# automountServiceAccountToken: the pod template wins over the ServiceAccount.
# ---------------------------------------------------------------------------
new_case "automount-disabled-on-template"
write_healthy_mock "${MOCK_DIR}"
echo -n "false" > "${MOCK_DIR}/deployment_automount"
echo -n "true" > "${MOCK_DIR}/sa_automount"
printf 'False|false|\n' > "${MOCK_DIR}/pods"
run_collect 1 ""
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" workload_automount_service_account_token false
assert_kv "${ARTIFACT}" service_account_automount_service_account_token true
assert_kv "${ARTIFACT}" effective_automount_service_account_token false
assert_kv "${ARTIFACT}" pods_ready 0
assert_kv "${ARTIFACT}" pods_not_ready 1
assert_kv "${ARTIFACT}" pods_automount_service_account_token_false 1
assert_kv "${ARTIFACT}" pods_with_projected_service_account_token 0
assert_kv "${ARTIFACT}" pods_without_projected_service_account_token 1
assert_kv "${ARTIFACT}" pod_projected_service_account_token_expiration_seconds none
pass

# ---------------------------------------------------------------------------
# A ServiceAccount that disables automount while the template is silent.
# ---------------------------------------------------------------------------
new_case "automount-disabled-on-serviceaccount"
write_healthy_mock "${MOCK_DIR}"
echo -n "false" > "${MOCK_DIR}/sa_automount"
run_collect 1 ""
assert_kv "${ARTIFACT}" workload_automount_service_account_token unset
assert_kv "${ARTIFACT}" service_account_automount_service_account_token false
assert_kv "${ARTIFACT}" effective_automount_service_account_token false
pass

# ---------------------------------------------------------------------------
# A pod with no Ready condition yet is an unknown of its own.
# ---------------------------------------------------------------------------
new_case "pod-readiness-unknown"
write_healthy_mock "${MOCK_DIR}"
printf '||3607\n' > "${MOCK_DIR}/pods"
run_collect 1 ""
assert_kv "${ARTIFACT}" pods_observed 1
assert_kv "${ARTIFACT}" pods_ready 0
assert_kv "${ARTIFACT}" pods_not_ready 0
assert_kv "${ARTIFACT}" pods_ready_unknown 1
pass

# ---------------------------------------------------------------------------
# Rolling pods with different token lifetimes are ambiguous, not averaged.
# ---------------------------------------------------------------------------
new_case "mixed-token-expirations"
write_healthy_mock "${MOCK_DIR}"
printf 'True||3607\nTrue|true|86400\n' > "${MOCK_DIR}/pods"
run_collect 1 ""
assert_kv "${ARTIFACT}" pods_observed 2
assert_kv "${ARTIFACT}" pods_ready 2
assert_kv "${ARTIFACT}" pods_automount_service_account_token_true 1
assert_kv "${ARTIFACT}" pods_automount_service_account_token_unset 1
assert_kv "${ARTIFACT}" pod_projected_service_account_token_expiration_seconds mixed
pass

# ---------------------------------------------------------------------------
# More pods than the walk allows: bounded output, and say it was bounded.
# ---------------------------------------------------------------------------
new_case "pods-truncated"
write_healthy_mock "${MOCK_DIR}"
: > "${MOCK_DIR}/pods"
for _i in $(seq 1 25); do
  printf 'True||3607\n' >> "${MOCK_DIR}/pods"
done
run_collect 1 ""
assert_kv "${ARTIFACT}" status incomplete
assert_kv "${ARTIFACT}" pods_truncated true
assert_kv "${ARTIFACT}" pods_observed 20
assert_kv "${ARTIFACT}" pods_ready 20
pass

# ---------------------------------------------------------------------------
# A selector the step cannot turn into a plain equality selector is refused
# rather than sent to the API server, and the pod records say unknown.
# ---------------------------------------------------------------------------
new_case "selector-refused"
write_healthy_mock "${MOCK_DIR}"
printf 'app=ocm-agent,bad label={"x"},' > "${MOCK_DIR}/selector"
run_collect 1 ""
assert_kv "${ARTIFACT}" status incomplete
assert_kv "${ARTIFACT}" workload_found true
assert_kv "${ARTIFACT}" pods_observed unknown
assert_kv "${ARTIFACT}" pods_ready unknown
assert_kv "${ARTIFACT}" pod_projected_service_account_token_expiration_seconds unknown
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A workload with no selector at all: same refusal, no empty selector sent.
# ---------------------------------------------------------------------------
new_case "selector-empty"
write_healthy_mock "${MOCK_DIR}"
: > "${MOCK_DIR}/selector"
run_collect 1 ""
assert_kv "${ARTIFACT}" status incomplete
assert_kv "${ARTIFACT}" pods_observed unknown
pass

# ---------------------------------------------------------------------------
# An empty serviceAccountName means the namespace default account.
# ---------------------------------------------------------------------------
new_case "default-service-account"
write_healthy_mock "${MOCK_DIR}"
rm -f "${MOCK_DIR}/deployment_sa"
run_collect 1 ""
assert_kv "${ARTIFACT}" service_account default
assert_kv "${ARTIFACT}" status collected
pass

# ---------------------------------------------------------------------------
# A ServiceAccount name is an RFC 1123 subdomain, so dots are legal and must
# not be mistaken for an unreadable value. The name itself stays out of the
# artifact either way.
# ---------------------------------------------------------------------------
new_case "dotted-service-account-name"
write_healthy_mock "${MOCK_DIR}"
echo -n "ocm.agent.sa" > "${MOCK_DIR}/deployment_sa"
run_collect 1 ""
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" service_account named
assert_kv "${ARTIFACT}" service_account_found true
assert_not_contains "${ARTIFACT}" "ocm.agent.sa"
grep -Fq "get serviceaccount ocm.agent.sa" "${MOCK_DIR}/argv.log" \
  || fail "the dotted ServiceAccount was never read"
pass

# ---------------------------------------------------------------------------
# A name the step cannot validate is never handed to the cluster, and the
# records it would have filled stay unknown rather than claiming an answer.
# ---------------------------------------------------------------------------
new_case "service-account-name-rejected"
write_healthy_mock "${MOCK_DIR}"
echo -n -- "--as=system:admin" > "${MOCK_DIR}/deployment_sa"
run_collect 1 ""
assert_kv "${ARTIFACT}" status incomplete
assert_kv "${ARTIFACT}" service_account unknown
assert_kv "${ARTIFACT}" service_account_found unknown
assert_kv "${ARTIFACT}" effective_automount_service_account_token unknown
assert_not_contains "${MOCK_DIR}/argv.log" "--as="
pass

# ---------------------------------------------------------------------------
# "unknown" is the word the artifact uses for an unobserved fact, and it is
# also a legal object name. A ServiceAccount called that must still be read.
# ---------------------------------------------------------------------------
new_case "service-account-named-unknown"
write_healthy_mock "${MOCK_DIR}"
echo -n "unknown" > "${MOCK_DIR}/deployment_sa"
run_collect 1 ""
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" service_account named
assert_kv "${ARTIFACT}" service_account_found true
grep -Fq "get serviceaccount unknown" "${MOCK_DIR}/argv.log" \
  || fail "the ServiceAccount was never read"
pass

# ---------------------------------------------------------------------------
# expirationSeconds is not a six-digit field: a 30-day token is legal, and
# discarding it would throw away the signal the artifact exists to carry.
# ---------------------------------------------------------------------------
new_case "long-token-expiration"
write_healthy_mock "${MOCK_DIR}"
echo -n "2592000" > "${MOCK_DIR}/deployment_token_sources"
printf 'True||2592000\n' > "${MOCK_DIR}/pods"
run_collect 1 ""
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" workload_template_projected_service_account_token_sources 1
assert_kv "${ARTIFACT}" pod_projected_service_account_token_expiration_seconds 2592000
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A namespace that is not an object name could be read by oc as a flag --
# including an impersonation flag. It must be refused before any call.
# ---------------------------------------------------------------------------
new_case "namespace-name-rejected"
write_healthy_mock "${MOCK_DIR}"
OPERATOR_NAMESPACE="--as=system:admin"
run_collect 1 ""
OPERATOR_NAMESPACE="openshift-ocm-agent-operator"
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason namespace_unavailable
assert_file_absent "${MOCK_DIR}/argv.log"
pass

# ---------------------------------------------------------------------------
# A value that is not an object name is still refused after that check stopped
# keying on the word "unknown": a trailing hyphen is neither empty nor
# flag-like, and must not reach the cluster as a namespace.
# ---------------------------------------------------------------------------
new_case "namespace-name-rejected-without-sentinel"
write_healthy_mock "${MOCK_DIR}"
OPERATOR_NAMESPACE="openshift-"
run_collect 1 ""
OPERATOR_NAMESPACE="openshift-ocm-agent-operator"
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason namespace_unavailable
assert_file_absent "${MOCK_DIR}/argv.log"
assert_exact_keys "${ARTIFACT}"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# The namespace half of the sentinel confusion: a namespace legitimately named
# "unknown" is a name, not a refusal, and the diagnostics must run in it.
# ---------------------------------------------------------------------------
new_case "namespace-named-unknown"
write_healthy_mock "${MOCK_DIR}"
OPERATOR_NAMESPACE="unknown"
run_collect 1 ""
OPERATOR_NAMESPACE="openshift-ocm-agent-operator"
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" reason ok
assert_kv "${ARTIFACT}" workload_found true
assert_kv "${ARTIFACT}" service_account_found true
grep -Fq "get namespace unknown" "${MOCK_DIR}/argv.log" \
  || fail "the namespace was never checked"
grep -Fq "get deployment ocm-agent -n unknown" "${MOCK_DIR}/argv.log" \
  || fail "the workload was never read in the namespace"
assert_exact_keys "${ARTIFACT}"
assert_bounded_records "${ARTIFACT}"
pass

# ---------------------------------------------------------------------------
# A selector with matchExpressions would select a superset of the workload's
# pods if it were narrowed to its matchLabels, so it is refused instead.
# ---------------------------------------------------------------------------
new_case "selector-has-matchexpressions"
write_healthy_mock "${MOCK_DIR}"
printf '!app=ocm-agent,' > "${MOCK_DIR}/selector"
run_collect 1 ""
assert_kv "${ARTIFACT}" status incomplete
assert_kv "${ARTIFACT}" pods_observed unknown
assert_not_contains "${MOCK_DIR}/argv.log" "get pods"
pass

# ---------------------------------------------------------------------------
# A template that declares its own projected token volume is counted.
# ---------------------------------------------------------------------------
new_case "template-projected-token"
write_healthy_mock "${MOCK_DIR}"
echo -n "3600 600" > "${MOCK_DIR}/deployment_token_sources"
run_collect 1 ""
assert_kv "${ARTIFACT}" workload_template_projected_service_account_token_sources 2
pass

# ---------------------------------------------------------------------------
# No cluster CLI at all: unavailable, and no reads attempted.
# ---------------------------------------------------------------------------
new_case "cli-unavailable"
write_healthy_mock "${MOCK_DIR}"
(
  # shellcheck disable=SC2123 # deliberately hides oc and kubectl from the lookup
  PATH="/nonexistent"
  # shellcheck disable=SC2034 # read by the sourced helpers as the once-per-step guard
  SA_TOKEN_DIAGNOSTICS_DONE=false
  collect_sa_token_diagnostics 1 ""
)
assert_kv "${ARTIFACT}" status unavailable
assert_kv "${ARTIFACT}" reason cli_unavailable
pass

# ---------------------------------------------------------------------------
# End to end through the real script: the exit trap must reach the collector on
# the failure path, and must not reach it on a run that did not opt in. The
# e2e binary is absent from this environment, so the step takes its failure
# path exactly as it would when the suite fails.
# ---------------------------------------------------------------------------
run_step() {
  local case_dir="$1"
  local shared_dir="${case_dir}/shared"
  mkdir -p "${shared_dir}" "${case_dir}/profile"
  : > "${shared_dir}/kubeconfig"
  (
    export SHARED_DIR="${shared_dir}"
    export CLUSTER_PROFILE_DIR="${case_dir}/profile"
    export KUBECONFIG="${shared_dir}/kubeconfig"
    bash "${COMMAND_SCRIPT}" >"${case_dir}/step.log" 2>&1
  )
}

new_case "step-failure-collects"
write_healthy_mock "${MOCK_DIR}"
COLLECT_SA_TOKEN_DIAGNOSTICS="true"
STEP_RC=0
run_step "${TEST_ROOT}/step-failure" || STEP_RC=$?
# The step's own failure status, not one the trap invented.
[[ "${STEP_RC}" == "1" ]] || fail "expected the step to exit 1, got ${STEP_RC}"
assert_kv "${ARTIFACT}" status collected
assert_kv "${ARTIFACT}" workload_name ocm-agent
assert_bounded_records "${ARTIFACT}"
pass

new_case "step-failure-not-opted-in"
write_healthy_mock "${MOCK_DIR}"
COLLECT_SA_TOKEN_DIAGNOSTICS=""
STEP_RC=0
run_step "${TEST_ROOT}/step-failure-off" || STEP_RC=$?
[[ "${STEP_RC}" == "1" ]] || fail "expected the step to exit 1, got ${STEP_RC}"
assert_file_absent "${ARTIFACT}"
# The trap did run: the other collector wrote its artifact. Without this the
# case would pass even if the traps were never installed.
assert_file_present "${ARTIFACT_DIR}/operator-namespace-events.txt"
pass

# ---------------------------------------------------------------------------
# The exit trap was restructured from one inline command into handle_exit, so
# assert the thing that restructuring puts at risk: that the step's own exit
# status survives, and that the background port-forward child is still reaped.
# A failing command in an errexit EXIT trap does overwrite the status, so this
# is a real regression guard, not a tautology.
# ---------------------------------------------------------------------------
TRAP_HARNESS="${TEST_ROOT}/trap-harness.sh"
{
  echo "set -o nounset"
  echo "set -o errexit"
  echo "set -o pipefail"
  echo 'collect_operator_logs() { :; }'
  echo 'collect_sa_token_diagnostics() { :; }'
  awk '/^handle_exit\(\) \{/, /^\}/' "${COMMAND_SCRIPT}"
  grep -E "^trap '" "${COMMAND_SCRIPT}"
  echo 'sleep 120 &'
  echo 'CHILD_PID=$!'
  echo 'echo "${CHILD_PID}" > "${CHILD_PID_FILE}"'
  echo 'exit "${WANT_RC}"'
} > "${TRAP_HARNESS}"
grep -q "handle_exit" "${TRAP_HARNESS}" || fail "could not extract handle_exit from ${COMMAND_SCRIPT}"
[[ $(grep -c "^trap '" "${TRAP_HARNESS}") -eq 2 ]] || fail "expected the EXIT and TERM traps"

for want_rc in 0 1 7; do
  CASE_NAME="exit-status-preserved-${want_rc}"
  CHILD_PID_FILE="${TEST_ROOT}/child-${want_rc}.pid"
  STEP_RC=0
  CHILD_PID_FILE="${CHILD_PID_FILE}" WANT_RC="${want_rc}" bash "${TRAP_HARNESS}" || STEP_RC=$?
  [[ "${STEP_RC}" == "${want_rc}" ]] || fail "the exit trap changed the status to ${STEP_RC}"
  CHILD_PID=$(cat "${CHILD_PID_FILE}")
  if kill -0 "${CHILD_PID}" 2>/dev/null; then
    kill "${CHILD_PID}" 2>/dev/null || true
    fail "the background child was left running"
  fi
  pass
done

# ---------------------------------------------------------------------------
# Partially successful signalling: `jobs -p` names a child that has already
# exited alongside one that is still running, so the signal reaches the live
# child but the command still reports failure. The trap must wait regardless,
# or the diagnostic reads start while that child is shutting down, which is the
# ordering the trap exists to guarantee.
#
# What this pins down is that the wait does not depend on the signal's exit
# status, rather than how any one `kill` reports that status. Bash's builtin
# reports success whenever any signal was sent, so a chained `kill ... && wait`
# survives under it; util-linux `kill(1)` returns 64 for the same partial
# failure, and under that one the chained form would skip the wait. Holding the
# handler to the ordering keeps the test from depending on which it gets.
#
# The scenario is deterministic rather than raced. The harness shadows `jobs`
# so the captured set is exactly one already-reaped PID and one live child, and
# shadows `kill` so it really signals each live PID and then reports the
# failure of the reaped one. The live child takes a bounded, observable moment
# to shut down, and the diagnostics stub records whether that had already
# finished when it ran.
# ---------------------------------------------------------------------------
PARTIAL_KILL_CHILD="${TEST_ROOT}/partial-kill-child.sh"
cat > "${PARTIAL_KILL_CHILD}" <<'EOF'
#!/bin/bash
# Stands in for the port-forward child: it does not die the instant it is
# signalled. The sleep it waits on runs in the background so the TERM trap is
# handled when the signal arrives, rather than after a foreground sleep returns.
set -o nounset

shutdown() {
  # Recorded before any shutdown work, so that "was signalled" and "has
  # finished shutting down" stay separately observable. Only the case loop
  # reads this, to tell a real regression from a case that never got set up.
  printf 'shutting-down\n' > "${CHILD_SIGNALLED_FILE}"
  kill "${INNER_PID}" 2>/dev/null || true
  sleep 1
  printf 'exited\n' > "${CHILD_EXITED_FILE}"
  exit 0
}

# Bounded well above what the case needs, but short enough that the inner sleep
# cannot outlive the suite by much if the child dies before trapping TERM.
sleep 30 &
INNER_PID=$!
trap shutdown TERM
# A TERM can only be handled now, so let the parent proceed solely from here.
printf 'ready\n' > "${CHILD_READY_FILE}"
wait "${INNER_PID}" || true
EOF
chmod 0755 "${PARTIAL_KILL_CHILD}"

PARTIAL_KILL_HARNESS="${TEST_ROOT}/partial-kill-harness.sh"
{
  cat <<'EOF'
set -o nounset
set -o errexit
set -o pipefail

DEAD_PID=""
LIVE_PID=""

collect_operator_logs() { :; }

# Record the ordering under test: had the signalled child already finished
# shutting down by the time the diagnostics ran? "after" is causal rather than
# timed -- the child writes its marker before exiting, and `wait` returns only
# once it has. Whether the child was signalled at all is deliberately not
# decided here, because signal delivery is asynchronous and this runs promptly
# after the signal; the case loop settles that afterwards, where it cannot race.
collect_sa_token_diagnostics() {
  if [[ -e "${CHILD_EXITED_FILE}" ]]; then
    printf 'after\n' > "${ORDER_FILE}"
  else
    printf 'before\n' > "${ORDER_FILE}"
  fi
}

# Shadow the builtin so the captured set is the scenario under test: a PID
# whose process is already gone, followed by the live child.
jobs() {
  local pid
  for pid in "${DEAD_PID}" "${LIVE_PID}"; do
    [[ -n "${pid}" ]] && printf '%s\n' "${pid}"
  done
  return 0
}

# Partial signal success: every live PID is really signalled, and the command
# then reports the reaped PID's failure. `builtin kill` is what does the work,
# so the live child is terminated exactly as the unshadowed trap would.
kill() {
  local arg rc=0
  local -a opts=() pids=()
  # Leading options are kept as options and applied to each PID, so a later
  # `kill -0 "${pid}"` here reports rather than signals for real.
  for arg in "$@"; do
    if [[ ${#pids[@]} -eq 0 && "${arg}" == -* ]]; then
      opts+=("${arg}")
    else
      pids+=("${arg}")
    fi
  done
  for arg in "${pids[@]}"; do
    builtin kill "${opts[@]}" "${arg}" 2>/dev/null || rc=1
  done
  return "${rc}"
}
EOF
  awk '/^handle_exit\(\) \{/, /^\}/' "${COMMAND_SCRIPT}"
  grep -E "^trap '" "${COMMAND_SCRIPT}"
  cat <<'EOF'
# A child that is already gone by the time the trap runs: started, waited for
# and therefore reaped, the way a port-forward that exited on its own is.
true &
DEAD_PID=$!
wait "${DEAD_PID}"
# `builtin`, because the shadow above would read -0 as a PID and signal for real.
builtin kill -0 "${DEAD_PID}" 2>/dev/null && exit 98

bash "${CHILD_SCRIPT}" &
LIVE_PID=$!
printf '%s\n' "${LIVE_PID}" > "${CHILD_PID_FILE}"
for ((i = 0; i < 100; i++)); do
  [[ -e "${CHILD_READY_FILE}" ]] && break
  sleep 0.1
done
[[ -e "${CHILD_READY_FILE}" ]] || exit 97
exit "${WANT_RC}"
EOF
} > "${PARTIAL_KILL_HARNESS}"
CASE_NAME="partial-kill-setup"
grep -q "handle_exit" "${PARTIAL_KILL_HARNESS}" \
  || fail "could not extract handle_exit from ${COMMAND_SCRIPT}"
# Without the traps the harness would install no handler at all, and every
# assertion below would be diagnosing that one step away from its cause.
[[ $(grep -c "^trap '" "${PARTIAL_KILL_HARNESS}") -eq 2 ]] \
  || fail "expected the EXIT and TERM traps"

for want_rc in 0 7; do
  CASE_NAME="partial-kill-waits-before-diagnostics-${want_rc}"
  CHILD_PID_FILE="${TEST_ROOT}/partial-child-${want_rc}.pid"
  CHILD_READY_FILE="${TEST_ROOT}/partial-ready-${want_rc}"
  CHILD_SIGNALLED_FILE="${TEST_ROOT}/partial-signalled-${want_rc}"
  CHILD_EXITED_FILE="${TEST_ROOT}/partial-exited-${want_rc}"
  ORDER_FILE="${TEST_ROOT}/partial-order-${want_rc}"
  HARNESS_LOG="${TEST_ROOT}/partial-harness-${want_rc}.log"
  STEP_RC=0
  CHILD_SCRIPT="${PARTIAL_KILL_CHILD}" \
    CHILD_PID_FILE="${CHILD_PID_FILE}" \
    CHILD_READY_FILE="${CHILD_READY_FILE}" \
    CHILD_SIGNALLED_FILE="${CHILD_SIGNALLED_FILE}" \
    CHILD_EXITED_FILE="${CHILD_EXITED_FILE}" \
    ORDER_FILE="${ORDER_FILE}" \
    WANT_RC="${want_rc}" \
    bash "${PARTIAL_KILL_HARNESS}" > "${HARNESS_LOG}" 2>&1 || STEP_RC=$?
  [[ "${STEP_RC}" != "98" ]] || fail "the reaped PID was still live, so the case was not set up"
  [[ "${STEP_RC}" != "97" ]] || fail "the child never became ready, so the case was not set up"
  # The partially failed kill must not reach the step's status.
  [[ "${STEP_RC}" == "${want_rc}" ]] || fail "the exit trap changed the status to ${STEP_RC}"
  [[ -f "${ORDER_FILE}" ]] || fail "the diagnostics never ran: $(cat "${HARNESS_LOG}")"
  ORDER=$(cat "${ORDER_FILE}")
  if [[ "${ORDER}" != "after" ]]; then
    # Separate the regression from a case that never got off the ground. The
    # child records the signal before it starts shutting down, so once it has
    # had a bounded moment to run, an absent marker means the signal never
    # reached it and the ordering was never exercised at all.
    for ((i = 0; i < 100; i++)); do
      [[ -e "${CHILD_SIGNALLED_FILE}" ]] && break
      sleep 0.1
    done
    [[ -e "${CHILD_SIGNALLED_FILE}" ]] \
      || fail "the child was never signalled, so the case did not exercise the wait"
    fail "diagnostics ran ${ORDER} the signalled child finished shutting down"
  fi
  CHILD_PID=$(cat "${CHILD_PID_FILE}")
  if kill -0 "${CHILD_PID}" 2>/dev/null; then
    kill "${CHILD_PID}" 2>/dev/null || true
    fail "the signalled child was left running"
  fi
  pass
done

# ---------------------------------------------------------------------------
# The two environment variables the consumer sets must be declared by the ref,
# or ci-operator rejects the config that sets them.
# ---------------------------------------------------------------------------
CASE_NAME="ref-declares-env"
grep -q "name: COLLECT_SA_TOKEN_DIAGNOSTICS" "${REF_FILE}" \
  || fail "ref does not declare COLLECT_SA_TOKEN_DIAGNOSTICS"
grep -q "name: SA_TOKEN_DIAGNOSTICS_DEPLOYMENT" "${REF_FILE}" \
  || fail "ref does not declare SA_TOKEN_DIAGNOSTICS_DEPLOYMENT"
pass

echo "All rosa-operator-e2e ServiceAccount token diagnostics tests passed."
