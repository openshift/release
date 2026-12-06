#!/bin/bash

# Offline behavioural tests for the ROSA cluster lease controller step.
#
# Every external command the step calls (oc, ocm, rosa, aws) is replaced by a
# stub on PATH, so the suite never touches a cloud account, OCM, or a cluster.
# The run budget is shrunk to a few seconds so the deadline paths are reached
# without waiting out the real 2h step timeout.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/cluster-lease/controller/rosa-cluster-lease-controller-commands.sh"
REF_FILE="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/cluster-lease/controller/rosa-cluster-lease-controller-ref.yaml"
TEST_ROOT=$(mktemp -d)
CLUSTER_NAME="rosa-lease-01"
CLUSTER_ID="cluster-id-1"
# Sentinel for text that OCM can return but that must never reach a publicly
# retained artifact or log line.
SENSITIVE="SENSITIVE_INSTALLER_DETAIL"

RUN_STEP_PID=""

cleanup() {
  if [[ -n "${RUN_STEP_PID}" ]]; then
    kill "${RUN_STEP_PID}" 2>/dev/null || true
    wait "${RUN_STEP_PID}" 2>/dev/null || true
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
  [[ -f "${file}" ]] || fail "expected file ${file} to exist"
  if ! grep -Fq -- "${expected}" "${file}"; then
    sed -n '1,240p' "${file}" >&2
    fail "expected '${expected}' in ${file}"
  fi
}

# A file the step never created cannot contain the unexpected text; scenarios
# rely on that for state files a clean run does not write at all.
assert_not_contains() {
  local file="$1" unexpected="$2"
  [[ -f "${file}" ]] || return 0
  if grep -Fq -- "${unexpected}" "${file}"; then
    sed -n '1,240p' "${file}" >&2
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_missing() {
  local file="$1"
  [[ ! -e "${file}" ]] || fail "did not expect ${file} to exist: $(cat "${file}")"
}

assert_line_count() {
  local file="$1" expected="$2" actual=0
  [[ ! -f "${file}" ]] || actual=$(grep -c '' "${file}")
  [[ "${actual}" == "${expected}" ]] || fail "expected ${expected} line(s) in ${file}, got ${actual}"
}

assert_status() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected status ${expected}, got ${actual}"
}

# Every record in the publicly retained artifact must be well-formed JSON, so
# a future field that interpolates unescaped text fails here too. Each physical
# line is parsed on its own and must hold exactly one object: whole-file
# "jq -e ." also accepts two records on one line, or one record split over
# several, neither of which a line-by-line consumer can read.
assert_valid_jsonl() {
  local file="$1" line records=0
  [[ -s "${file}" ]] || fail "expected ${file} to hold at least one record"
  while IFS= read -r line; do
    records=$((records + 1))
    if ! printf '%s\n' "${line}" \
      | jq -e -s 'length == 1 and (.[0] | type) == "object"' > /dev/null 2>&1; then
      sed -n '1,40p' "${file}" >&2
      fail "${file} line ${records} is not exactly one JSON object"
    fi
  done < "${file}"
  (( records > 0 )) || fail "expected ${file} to hold at least one record"
}

assert_no_sensitive_output() {
  local case_dir="$1" match
  if match=$(grep -rlF -- "${SENSITIVE}" "${case_dir}/artifacts" "${case_dir}/output.log" 2>/dev/null); then
    fail "sensitive OCM text leaked into: ${match}"
  fi
}

make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  cat > "${mock_dir}/oc" <<'EOF'
#!/bin/bash
state="${MOCK_STATE_DIR}"
args=()
for arg in "$@"; do
  case "${arg}" in
    --kubeconfig=*) ;;
    *) args+=("${arg}") ;;
  esac
done
if (( ${#args[@]} > 0 )); then
  set -- "${args[@]}"
else
  set --
fi
printf '%s\n' "$*" >> "${state}/oc-arguments"

case "${1:-}" in
  get)
    shift
    name=""
    selector=""
    while (( $# > 0 )); do
      case "$1" in
        configmap|configmaps) shift ;;
        -n|-o) shift 2 ;;
        -l) selector="$2"; shift 2 ;;
        *) name="$1"; shift ;;
      esac
    done
    if [[ -n "${name}" ]]; then
      if [[ "${name}" == "rosa-cluster-lease-config" ]]; then
        cat "${state}/desired-cm.json"
        exit 0
      fi
      if jq -e --arg n "${name}" '.items[] | select(.metadata.name == $n)' \
        "${state}/actual-cms.json" > /dev/null 2>&1; then
        jq --arg n "${name}" '.items[] | select(.metadata.name == $n)' "${state}/actual-cms.json"
        exit 0
      fi
      echo "Error from server (NotFound): configmaps \"${name}\" not found" >&2
      exit 1
    fi
    status=""
    case "${selector}" in
      *status=*) status="${selector##*status=}" ;;
    esac
    if [[ -n "${status}" ]]; then
      jq --arg s "${status}" \
        '{items: [.items[] | select(.metadata.labels["rosa-cluster-lease/status"] == $s)]}' \
        "${state}/actual-cms.json"
    else
      cat "${state}/actual-cms.json"
    fi
    ;;
  apply)
    cat >> "${state}/applied"
    printf -- '---\n' >> "${state}/applied"
    ;;
  replace)
    cat >> "${state}/replaced"
    printf -- '---\n' >> "${state}/replaced"
    ;;
  patch) printf '%s\n' "$*" >> "${state}/patched" ;;
  delete) printf '%s\n' "$*" >> "${state}/deleted" ;;
  auth) printf 'yes\n' ;;
  *) ;;
esac
exit 0
EOF

  cat > "${mock_dir}/ocm" <<'EOF'
#!/bin/bash
state="${MOCK_STATE_DIR}"
printf '%s\n' "$*" >> "${state}/ocm-arguments"
name=$(cat "${state}/cluster-name")
id=$(cat "${state}/cluster-id")
exists=$(cat "${state}/ocm-exists")
cluster_state=$(cat "${state}/ocm-state")

cluster_exists() {
  [[ -f "${state}/deleted-cluster" ]] && return 1
  [[ "${exists}" == "pre" ]] && return 0
  [[ -f "${state}/created-cluster" ]] && return 0
  return 1
}

cluster_json() {
  local extra='{}'
  [[ ! -f "${state}/ocm-status-extra.json" ]] || extra=$(cat "${state}/ocm-status-extra.json")
  # Opt-in: OCM knows the cluster but has not yet published its ID, so the
  # lookup straight after a create cannot register a lease entry for it.
  local with_id='{id: $id, href: ("/api/clusters_mgmt/v1/clusters/" + $id)}'
  [[ ! -f "${state}/hide-cluster-id" ]] || with_id='{}'
  jq -n --arg name "${name}" --arg id "${id}" --arg s "${cluster_state}" --argjson extra "${extra}" '{
    kind: "Cluster",
    name: $name,
    api: {url: "https://api.example.test:6443"},
    openshift_version: "4.22.1",
    status: ({state: $s} + $extra)
  } + '"${with_id}"
}

case "${1:-}" in
  login) exit 0 ;;
  get)
    case "${2:-}" in
      */credentials) printf '{}\n' ;;
      */versions) jq -n '{items: [{raw_id: "4.22.1"}]}' ;;
      /api/clusters_mgmt/v1/clusters)
        requested=""
        for arg in "$@"; do
          case "${arg}" in
            search=*) requested=$(printf '%s' "${arg}" | sed -n "s/.*name = '\([^']*\)'.*/\1/p") ;;
          esac
        done
        if [[ -n "${requested}" && "${requested}" != "${name}" ]]; then
          jq -n '{items: []}'
        elif cluster_exists; then
          jq -n --argjson c "$(cluster_json)" '{items: [$c]}'
        else
          jq -n '{items: []}'
        fi
        ;;
      /api/clusters_mgmt/v1/clusters/*)
        if cluster_exists; then
          cluster_json
        else
          jq -n '{kind: "Error", id: "404"}'
        fi
        ;;
      *) printf '{}\n' ;;
    esac
    ;;
  patch)
    cat > /dev/null
    printf '%s\n' "$*" >> "${state}/ocm-patched"
    ;;
  post)
    cat > /dev/null
    printf '%s\n' "$*" >> "${state}/ocm-posted"
    ;;
  delete)
    printf '%s\n' "$*" >> "${state}/ocm-deleted"
    touch "${state}/deleted-cluster"
    ;;
  *) ;;
esac
exit 0
EOF

  cat > "${mock_dir}/rosa" <<'EOF'
#!/bin/bash
state="${MOCK_STATE_DIR}"
printf '%s\n' "$*" >> "${state}/rosa-arguments"
case "${1:-} ${2:-}" in
  "list versions")
    # Opt-in: a version resolution slow enough to spend the budget that
    # admitted the create, before any mutation has happened.
    if [[ -s "${state}/rosa-list-versions-delay" ]]; then
      /bin/sleep "$(cat "${state}/rosa-list-versions-delay")"
    fi
    jq -n '[{enabled: true, raw_id: "4.22.1"}]'
    ;;
  "list upgrades") jq -n '[]' ;;
  "create cluster")
    printf '%s\n' "$*" >> "${state}/rosa-create-cluster"
    touch "${state}/created-cluster"
    # Opt-in: an install submission that itself outlasts the provisioning
    # deadline, so the first poll after it is already out of budget.
    if [[ -s "${state}/rosa-create-delay" ]]; then
      /bin/sleep "$(cat "${state}/rosa-create-delay")"
    fi
    ;;
  "describe cluster")
    jq -n '{aws: {sts: {operator_role_prefix: "rosa-lease", oidc_config: {id: "oidc-1"}}}}'
    ;;
  "delete cluster")
    printf '%s\n' "$*" >> "${state}/rosa-delete-cluster"
    touch "${state}/deleted-cluster"
    ;;
  "delete operator-roles") printf '%s\n' "$*" >> "${state}/rosa-delete-operator-roles" ;;
  "delete oidc-provider") printf '%s\n' "$*" >> "${state}/rosa-delete-oidc-provider" ;;
  *) ;;
esac
exit 0
EOF

  cat > "${mock_dir}/aws" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_STATE_DIR}/aws-arguments"
printf '123456789012\n'
exit 0
EOF

  # Only the weekday is stubbed, and only for a scenario that asks for one, so
  # a refresh-day comparison cannot straddle midnight between the value the
  # test picks and the one the step reads. Every other date usage, including
  # the RFC3339 stamps and the epoch arithmetic, is delegated untouched.
  cat > "${mock_dir}/date" <<'EOF'
#!/bin/bash
if [[ "$*" == "+%u" && -s "${MOCK_STATE_DIR}/weekday" ]]; then
  cat "${MOCK_STATE_DIR}/weekday"
  exit 0
fi
exec /bin/date "$@"
EOF

  # Cap any sleep the step asks for: a regression that reaches an unbudgeted
  # 60s wait should fail the suite quickly instead of hanging it.
  cat > "${mock_dir}/sleep" <<'EOF'
#!/bin/bash
delay="${1:-0}"
printf '%s\n' "${delay}" >> "${MOCK_STATE_DIR}/sleep-delays"
if (( ${delay%%.*} > 2 )); then
  delay=2
fi
exec /bin/sleep "${delay}"
EOF

  chmod +x "${mock_dir}"/*
}

# Build a case directory: stub binaries, the desired-clusters ConfigMap, the
# lease inventory the step will read, and the OCM cluster the stubs serve.
setup_case() {
  local case_dir="$1" actual_cms="$2" ocm_exists="$3" ocm_state="$4" status_extra="${5:-}"
  local state="${case_dir}/state"
  mkdir -p "${state}" "${case_dir}/artifacts" "${case_dir}/profile" "${case_dir}/tmp"
  make_mocks "${case_dir}/bin"
  printf 'token\n' > "${case_dir}/profile/ocm-token"
  printf 'lease-host-kubeconfig\n' > "${case_dir}/lease-kubeconfig"
  printf '%s' "${CLUSTER_NAME}" > "${state}/cluster-name"
  printf '%s' "${CLUSTER_ID}" > "${state}/cluster-id"
  printf '%s' "${ocm_exists}" > "${state}/ocm-exists"
  printf '%s' "${ocm_state}" > "${state}/ocm-state"
  [[ -z "${status_extra}" ]] || printf '%s' "${status_extra}" > "${state}/ocm-status-extra.json"
  printf '%s' "${actual_cms}" > "${state}/actual-cms.json"
}

desired_clusters_cm() {
  local desired_yaml="$1"
  jq -n --arg desired "${desired_yaml}" \
    '{apiVersion: "v1", kind: "ConfigMap", data: {"desired-clusters": $desired}}'
}

lease_configmap() {
  local name="$1" status="$2" error_at="${3:-}"
  jq -n --arg name "${name}" --arg status "${status}" --arg id "${CLUSTER_ID}" --arg error_at "${error_at}" '{
    apiVersion: "v1",
    kind: "ConfigMap",
    metadata: {
      name: $name,
      labels: {
        "rosa-cluster-lease/managed": "true",
        "rosa-cluster-lease/status": $status,
        "rosa-cluster-lease/type": "classic-sts",
        "rosa-cluster-lease/env": "staging",
        "rosa-cluster-lease/region": "us-east-1",
        "rosa-cluster-lease/version": "4.22"
      },
      annotations: {
        "rosa-cluster-lease/holder": "",
        "rosa-cluster-lease/registered-at": "2026-01-01T00:00:00Z",
        "rosa-cluster-lease/error-at": $error_at
      },
      creationTimestamp: "2026-01-01T00:00:00Z"
    },
    data: {
      "cluster-id": $id,
      "cluster-name": $name,
      "api-url": "https://api.example.test:6443",
      "region": "us-east-1",
      "version": "4.22.1",
      "ocm-env": "staging"
    }
  }'
}

inventory() {
  if (( $# == 0 )); then
    jq -n '{items: []}'
  else
    printf '%s\n' "$@" | jq -s '{items: .}'
  fi
}

# Build the stubbed invocation of the step in STEP_COMMAND. Extra environment
# assignments are passed as NAME=VALUE arguments.
step_command() {
  local case_dir="$1"
  shift
  STEP_COMMAND=(
    env
    "PATH=${case_dir}/bin:${PATH}"
    "TMPDIR=${case_dir}/tmp"
    "MOCK_STATE_DIR=${case_dir}/state"
    "CLUSTER_PROFILE_DIR=${case_dir}/profile"
    "ARTIFACT_DIR=${case_dir}/artifacts"
    "LEASE_HOST_KUBECONFIG=${case_dir}/lease-kubeconfig"
    LEASE_NAMESPACE=rosa-cluster-lease
    OCM_LOGIN_ENV=staging
    MAX_CLUSTER_AGE_HOURS=0
    DRY_RUN=false
    "$@"
    bash "${COMMAND_SCRIPT}"
  )
}

run_step() {
  local case_dir="$1"
  shift
  step_command "${case_dir}" "$@"
  "${STEP_COMMAND[@]}" > "${case_dir}/output.log" 2>&1
}

# Same, in the background. RUN_STEP_PID is the step's own process, so a signal
# sent to it is delivered to the step rather than to an intermediate shell.
run_step_async() {
  local case_dir="$1"
  shift
  step_command "${case_dir}" "$@"
  "${STEP_COMMAND[@]}" > "${case_dir}/output.log" 2>&1 &
  RUN_STEP_PID=$!
}

single_cluster_yaml() {
  printf -- '- name: %s\n  type: classic-sts\n  env: staging\n  region: us-east-1\n  version: "4.22"\n  oidc-config-id: oidc-1\n' \
    "${CLUSTER_NAME}"
}

two_cluster_yaml() {
  single_cluster_yaml
  printf -- '- name: %s\n  type: classic-sts\n  env: staging\n  region: us-east-1\n  version: "4.22"\n  oidc-config-id: oidc-2\n' \
    "rosa-lease-02"
}


# Budget settings every scenario shares. Ample by default: a scenario that
# exercises a deadline overrides only the values it needs to shrink.
budget_defaults() {
  BUDGET_DEFAULTS=(
    STEP_TIMEOUT_SECONDS=3600
    CONTROLLER_SHUTDOWN_RESERVE_SECONDS=60
    CONTROLLER_FINALIZATION_RESERVE_SECONDS=60
    PROVISION_MIN_BUDGET_SECONDS=10
    PROVISION_POLL_INTERVAL_SECONDS=1
    PROVISION_MAX_POLL_ATTEMPTS=3
    DELETE_CONFIRM_MAX_ATTEMPTS=1
    DELETE_CONFIRM_INTERVAL_SECONDS=1
    DELETE_CLEANUP_SLACK_SECONDS=10
  )
}
budget_defaults

# ---------------------------------------------------------------------------
# Unit tests for the helpers the step exposes when sourced.
# ---------------------------------------------------------------------------
test_budget_and_condition_helpers() {
  (
    # shellcheck source=/dev/null
    source "${COMMAND_SCRIPT}"
    local now
    now=$(monotonic_seconds)
    [[ -n "${now}" && "${now}" =~ ^[0-9]+$ ]] || fail "monotonic_seconds did not return whole seconds"
    remaining_seconds "$((now + 50))" > /dev/null || fail "expected budget left before a future deadline"
    ! remaining_seconds "$((now - 1))" > /dev/null || fail "expected a passed deadline to report exhaustion"
    budget_allows 10 "$((now + 50))" || fail "expected 10s to fit in a 50s budget"
    ! budget_allows 100 "$((now + 50))" || fail "expected 100s not to fit in a 50s budget"
    ! budget_allows 1 "$((now - 1))" || fail "expected nothing to fit past the deadline"

    # An unreadable clock must stop the budgeted work, not unlock it.
    monotonic_seconds() { printf '\n'; }
    ! remaining_seconds "$((now + 50))" > /dev/null || fail "expected an unreadable clock to report exhaustion"
    ! budget_allows 1 "$((now + 50))" || fail "expected an unreadable clock to deny the budget"
  ) || fail "budget helper unit checks failed"

  (
    # shellcheck source=/dev/null
    source "${COMMAND_SCRIPT}"
    [[ "$(ocm_status_condition '{"status":{"dns_ready":true}}' dns_ready)" == "true" ]] \
      || fail "documented true condition not reported"
    [[ "$(ocm_status_condition '{"status":{"dns_ready":false}}' dns_ready)" == "false" ]] \
      || fail "documented false condition not reported"
    [[ "$(ocm_status_condition '{"status":{"dns_ready":true}}' oidc_ready)" == "unavailable" ]] \
      || fail "absent condition must be reported as unavailable"
    [[ "$(ocm_status_condition '{}' dns_ready)" == "unavailable" ]] \
      || fail "absent status must be reported as unavailable"
    [[ "$(ocm_status_condition '' dns_ready)" == "unavailable" ]] \
      || fail "unparseable response must be reported as unavailable"
    [[ "$(ocm_status_condition 'not json at all' dns_ready)" == "unavailable" ]] \
      || fail "invalid JSON must be reported as unavailable"
    [[ "$(ocm_status_condition "{\"status\":{\"dns_ready\":\"${SENSITIVE}\"}}" dns_ready)" == "unsupported" ]] \
      || fail "unmodelled condition value must be reported as unsupported"
    [[ "$(ocm_status_condition '{"status":{"dns_ready":{"nested":"value"}}}' dns_ready)" == "unsupported" ]] \
      || fail "structured condition value must be reported as unsupported"
    [[ "$(ocm_status_configuration_mode '{"status":{"configuration_mode":"full"}}')" == "full" ]] \
      || fail "documented configuration mode not reported"
    [[ "$(ocm_status_configuration_mode '{"status":{"configuration_mode":"read_only"}}')" == "read_only" ]] \
      || fail "documented read_only configuration mode not reported"
    [[ "$(ocm_status_configuration_mode '{"status":{}}')" == "unavailable" ]] \
      || fail "absent configuration mode must be reported as unavailable"
    [[ "$(ocm_status_configuration_mode "{\"status\":{\"configuration_mode\":\"${SENSITIVE}\"}}")" == "unsupported" ]] \
      || fail "unmodelled configuration mode must be reported as unsupported"
  ) || fail "OCM status condition unit checks failed"
}

# ---------------------------------------------------------------------------
# The defaults have to match the ref they are budgeting, or the step is back to
# being killed mid-wait.
# ---------------------------------------------------------------------------
test_defaults_match_the_ref() {
  assert_contains "${REF_FILE}" 'timeout: 2h0m0s'
  assert_contains "${REF_FILE}" 'grace_period: 5m'
  # 2h0m0s
  assert_contains "${COMMAND_SCRIPT}" 'STEP_TIMEOUT_SECONDS:-7200'
  # 5m of grace before SIGKILL, kept free for an orderly exit.
  assert_contains "${COMMAND_SCRIPT}" 'CONTROLLER_SHUTDOWN_RESERVE_SECONDS:-300'
  assert_contains "${COMMAND_SCRIPT}" 'CONTROLLER_FINALIZATION_RESERVE_SECONDS:-900'
  assert_contains "${COMMAND_SCRIPT}" 'PROVISION_MIN_BUDGET_SECONDS:-600'
  assert_contains "${COMMAND_SCRIPT}" 'PROVISION_POLL_INTERVAL_SECONDS:-60'
  assert_contains "${COMMAND_SCRIPT}" 'PROVISION_MAX_POLL_ATTEMPTS:-60'
  # The deletion budget is derived from the removal confirmation loop, so the
  # two cannot drift apart.
  assert_contains "${COMMAND_SCRIPT}" 'DELETE_CONFIRM_MAX_ATTEMPTS:-60'
  assert_contains "${COMMAND_SCRIPT}" 'DELETE_CONFIRM_INTERVAL_SECONDS:-60'
  assert_contains "${COMMAND_SCRIPT}" 'DELETE_STS_BUDGET_SECONDS=$((DELETE_CONFIRM_MAX_ATTEMPTS * DELETE_CONFIRM_INTERVAL_SECONDS + DELETE_CLEANUP_SLACK_SECONDS))'
  assert_contains "${COMMAND_SCRIPT}" 'for wait_attempt in $(seq 1 "${DELETE_CONFIRM_MAX_ATTEMPTS}"); do'
  assert_contains "${COMMAND_SCRIPT}" 'sleep "${DELETE_CONFIRM_INTERVAL_SECONDS}"'
}

# ---------------------------------------------------------------------------
# A normal provisioning run is unchanged: create, register, mark available.
# ---------------------------------------------------------------------------
test_normal_provisioning_is_unchanged() {
  local case_dir="${TEST_ROOT}/normal"
  setup_case "${case_dir}" "$(inventory)" after-create ready
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    || fail "normal provisioning run failed"

  assert_line_count "${case_dir}/state/rosa-create-cluster" 1
  assert_contains "${case_dir}/state/applied" 'rosa-cluster-lease/status: available'
  assert_contains "${case_dir}/artifacts/controller-report.txt" "PROVISION: ${CLUSTER_NAME}"
  assert_not_contains "${case_dir}/artifacts/controller-report.txt" "DEFERRED"
  assert_contains "${case_dir}/artifacts/controller-report.txt" "Summary:"
  # A successful provision records no provisioning outcome.
  assert_missing "${case_dir}/artifacts/provisioning-outcomes.jsonl"
}

# ---------------------------------------------------------------------------
# A cluster OCM already knows about is adopted rather than created again. This
# is what keeps a create that completed just before a cancellation from being
# submitted twice, and what the provisioning budget guard relies on.
# ---------------------------------------------------------------------------
test_existing_ocm_cluster_is_adopted_not_recreated() {
  local case_dir="${TEST_ROOT}/adoption"
  setup_case "${case_dir}" "$(inventory)" pre installing
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    || fail "adoption run failed"

  assert_missing "${case_dir}/state/rosa-create-cluster"
  assert_missing "${case_dir}/state/rosa-delete-operator-roles"
  assert_contains "${case_dir}/state/applied" 'rosa-cluster-lease/status: provisioning'
  assert_contains "${case_dir}/artifacts/controller-report.txt" \
    "PROVISIONING: ${CLUSTER_NAME} (already installing in OCM)"
}

# ---------------------------------------------------------------------------
# A genuine installer failure is still reported as an error, not a deferral.
# ---------------------------------------------------------------------------
test_installer_error_is_still_an_error() {
  local case_dir="${TEST_ROOT}/installer-error"
  setup_case "${case_dir}" "$(inventory)" after-create error
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    || fail "installer error run failed"

  assert_line_count "${case_dir}/artifacts/provisioning-outcomes.jsonl" 1
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"error","state":"error"'
  assert_not_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"deferred"'
  assert_valid_jsonl "${case_dir}/artifacts/provisioning-outcomes.jsonl"
  assert_contains "${case_dir}/artifacts/controller-report.txt" "Summary:"
}

# ---------------------------------------------------------------------------
# Running out of polling attempts while the budget still holds is exhaustion,
# which must keep its own outcome rather than becoming a budget deferral.
# ---------------------------------------------------------------------------
test_attempt_exhaustion_is_not_a_deferral() {
  local case_dir="${TEST_ROOT}/exhausted"
  setup_case "${case_dir}" "$(inventory)" after-create installing
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" PROVISION_MAX_POLL_ATTEMPTS=2 \
    || fail "attempt exhaustion run failed"

  assert_line_count "${case_dir}/artifacts/provisioning-outcomes.jsonl" 1
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"exhausted"'
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"attempts":2'
  assert_not_contains "${case_dir}/artifacts/controller-report.txt" "DEFERRED"
}

# ---------------------------------------------------------------------------
# On the last permitted poll there is no further lookup left to defer, so the
# attempt limit decides the outcome even when the budget could not have funded
# another interval either.
# ---------------------------------------------------------------------------
test_attempt_exhaustion_wins_over_the_budget() {
  local case_dir="${TEST_ROOT}/exhausted-at-deadline"
  setup_case "${case_dir}" "$(inventory)" after-create installing
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  # One permitted poll, and an interval far larger than the whole run budget:
  # a budget check after that poll could only ever fail.
  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    PROVISION_MAX_POLL_ATTEMPTS=1 \
    PROVISION_POLL_INTERVAL_SECONDS=100000 \
    || fail "last-attempt exhaustion run failed"

  assert_line_count "${case_dir}/artifacts/provisioning-outcomes.jsonl" 1
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"exhausted"'
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"attempts":1'
  assert_not_contains "${case_dir}/artifacts/controller-report.txt" "DEFERRED"
  # The interval was never waited on: the loop ended on the attempt limit.
  assert_not_contains "${case_dir}/state/sleep-delays" "100000"
}

# ---------------------------------------------------------------------------
# The observed incident: serial installs eat the run budget, so polling stops
# and the next desired cluster is never created. The run still finishes its
# remaining phases and writes its report instead of being killed mid-wait.
# ---------------------------------------------------------------------------
test_serial_installs_defer_within_budget() {
  local case_dir="${TEST_ROOT}/serial-deadline"
  setup_case "${case_dir}" "$(inventory)" after-create installing
  desired_clusters_cm "$(two_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  # A 30s provisioning window: long enough that the step's own start-up cannot
  # eat it on a loaded machine, short enough to keep the suite quick.
  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    STEP_TIMEOUT_SECONDS=630 \
    CONTROLLER_SHUTDOWN_RESERVE_SECONDS=300 \
    CONTROLLER_FINALIZATION_RESERVE_SECONDS=300 \
    PROVISION_MIN_BUDGET_SECONDS=3 \
    PROVISION_MAX_POLL_ATTEMPTS=60 \
    || fail "serial deadline run failed"

  # The first cluster is created once and left registered as provisioning.
  assert_line_count "${case_dir}/state/rosa-create-cluster" 1
  assert_contains "${case_dir}/state/applied" 'rosa-cluster-lease/status: provisioning'
  assert_not_contains "${case_dir}/state/applied" 'rosa-cluster-lease/status: available'
  assert_not_contains "${case_dir}/state/applied" 'rosa-cluster-lease/status: error'
  # Polling stopped on the deadline, well short of the attempt limit, and the
  # budget deferral is not recorded as an installer failure.
  assert_line_count "${case_dir}/artifacts/provisioning-outcomes.jsonl" 2
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"deferred","state":"installing"'
  assert_not_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"error"'
  assert_not_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"exhausted"'
  assert_not_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"attempts":60'
  assert_valid_jsonl "${case_dir}/artifacts/provisioning-outcomes.jsonl"
  # The second cluster was deferred before any lifecycle mutation, and is not
  # reported as provisioned.
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"deferred","state":"not_started"'
  assert_not_contains "${case_dir}/state/rosa-delete-operator-roles" "rosa-lease-02"
  assert_not_contains "${case_dir}/artifacts/controller-report.txt" "PROVISION: rosa-lease-02 "
  assert_contains "${case_dir}/artifacts/controller-report.txt" \
    "DEFERRED: ${CLUSTER_NAME} (run budget reached while provisioning)"
  assert_contains "${case_dir}/artifacts/controller-report.txt" \
    "DEFERRED: rosa-lease-02 (insufficient run budget to start provisioning)"
  # Only the configured poll interval was ever waited on.
  [[ "$(sort -u "${case_dir}/state/sleep-delays" | tr '\n' ' ')" == "1 " ]] \
    || fail "unexpected sleep delays: $(sort -u "${case_dir}/state/sleep-delays" | tr '\n' ' ')"
  # The later phases still ran and the report was written.
  assert_contains "${case_dir}/output.log" "Phase 7"
  assert_contains "${case_dir}/artifacts/controller-report.txt" "Summary:"
}

# ---------------------------------------------------------------------------
# No lookup is started at or past the provisioning deadline, including the
# first one after a submission that outlasted the budget which admitted it.
# ---------------------------------------------------------------------------
test_no_poll_is_started_past_the_deadline() {
  local case_dir="${TEST_ROOT}/deadline-before-first-poll"
  setup_case "${case_dir}" "$(inventory)" after-create installing
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"
  # The submission alone outlasts the 15s provisioning window below.
  printf '20' > "${case_dir}/state/rosa-create-delay"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    STEP_TIMEOUT_SECONDS=135 \
    CONTROLLER_SHUTDOWN_RESERVE_SECONDS=60 \
    CONTROLLER_FINALIZATION_RESERVE_SECONDS=60 \
    PROVISION_MIN_BUDGET_SECONDS=1 \
    PROVISION_MAX_POLL_ATTEMPTS=60 \
    || fail "run whose create outlasted the deadline failed"

  # The install was submitted and registered as provisioning ...
  assert_line_count "${case_dir}/state/rosa-create-cluster" 1
  assert_contains "${case_dir}/state/applied" 'rosa-cluster-lease/status: provisioning'
  # ... and then never polled, because the deadline had already passed.
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" \
    '"outcome":"deferred","state":"unknown","attempts":0'
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"lookup":"not_attempted"'
  assert_valid_jsonl "${case_dir}/artifacts/provisioning-outcomes.jsonl"
  assert_contains "${case_dir}/artifacts/controller-report.txt" \
    "DEFERRED: ${CLUSTER_NAME} (run budget reached while provisioning)"
  # The lease entry exists, so the deferral says the next reconcile resumes it.
  assert_contains "${case_dir}/output.log" "its lease entry stays provisioning for the next reconcile"
  # The run still finished its remaining phases and wrote its report.
  assert_contains "${case_dir}/artifacts/controller-report.txt" "Summary:"
}

# ---------------------------------------------------------------------------
# A create that OCM accepts but cannot yet be looked up by name registers no
# lease entry, so the deferral must not claim one is waiting for the next
# reconcile: that reconcile has to adopt the install from OCM by name.
# ---------------------------------------------------------------------------
test_deferral_reports_an_unregistered_install() {
  local case_dir="${TEST_ROOT}/deferred-unregistered"
  setup_case "${case_dir}" "$(inventory)" after-create installing
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"
  touch "${case_dir}/state/hide-cluster-id"
  # The submission alone outlasts the 10s provisioning window below.
  printf '14' > "${case_dir}/state/rosa-create-delay"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    STEP_TIMEOUT_SECONDS=130 \
    CONTROLLER_SHUTDOWN_RESERVE_SECONDS=60 \
    CONTROLLER_FINALIZATION_RESERVE_SECONDS=60 \
    PROVISION_MIN_BUDGET_SECONDS=1 \
    PROVISION_MAX_POLL_ATTEMPTS=60 \
    || fail "unregistered deferral run failed"

  assert_line_count "${case_dir}/state/rosa-create-cluster" 1
  # Nothing was registered, and the deferral says so rather than pointing at a
  # lease entry that does not exist.
  assert_not_contains "${case_dir}/state/applied" 'rosa-cluster-lease/status: provisioning'
  assert_contains "${case_dir}/output.log" "no lease entry was registered"
  assert_contains "${case_dir}/output.log" "adopts the install from OCM by name"
  assert_not_contains "${case_dir}/output.log" "its lease entry stays provisioning for the next reconcile"
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"deferred"'
  assert_valid_jsonl "${case_dir}/artifacts/provisioning-outcomes.jsonl"
}

# ---------------------------------------------------------------------------
# resolve_version spends budget of its own, so the create is readmitted right
# before the first mutation. A run that loses the budget while resolving must
# not go on to delete the stale operator roles or submit the install.
# ---------------------------------------------------------------------------
test_budget_is_rechecked_after_version_resolution() {
  local case_dir="${TEST_ROOT}/deadline-during-version-resolution"
  setup_case "${case_dir}" "$(inventory)" after-create installing
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"
  # Version resolution alone outlasts the 10s provisioning window below.
  printf '14' > "${case_dir}/state/rosa-list-versions-delay"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    STEP_TIMEOUT_SECONDS=130 \
    CONTROLLER_SHUTDOWN_RESERVE_SECONDS=60 \
    CONTROLLER_FINALIZATION_RESERVE_SECONDS=60 \
    PROVISION_MIN_BUDGET_SECONDS=1 \
    PROVISION_MAX_POLL_ATTEMPTS=60 \
    || fail "deadline-during-version-resolution run failed"

  # The create was admitted, then deferred before it touched anything.
  assert_contains "${case_dir}/artifacts/controller-report.txt" "PROVISION: ${CLUSTER_NAME}"
  assert_missing "${case_dir}/state/rosa-delete-operator-roles"
  assert_missing "${case_dir}/state/rosa-create-cluster"
  assert_contains "${case_dir}/artifacts/controller-report.txt" \
    "DEFERRED: ${CLUSTER_NAME} (run budget reached before the install was submitted)"
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" \
    '"outcome":"deferred","state":"not_started"'
  assert_valid_jsonl "${case_dir}/artifacts/provisioning-outcomes.jsonl"
  # No lease entry was written for a cluster that was never submitted.
  assert_not_contains "${case_dir}/state/applied" 'rosa-cluster-lease/status: provisioning'
  assert_contains "${case_dir}/artifacts/controller-report.txt" "Summary:"
}

# ---------------------------------------------------------------------------
# The next reconcile picks the same install back up: no second create, and the
# lease entry is only marked available once OCM reports the cluster ready.
# ---------------------------------------------------------------------------
test_later_reconcile_resumes_same_install() {
  local case_dir="${TEST_ROOT}/recheck-installing"
  setup_case "${case_dir}" "$(inventory "$(lease_configmap "${CLUSTER_NAME}" provisioning)")" pre installing
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    || fail "reconcile of an in-flight install failed"

  assert_missing "${case_dir}/state/rosa-create-cluster"
  assert_missing "${case_dir}/state/rosa-delete-cluster"
  assert_contains "${case_dir}/artifacts/controller-report.txt" "PROVISIONING: ${CLUSTER_NAME} (OCM: installing)"
  assert_not_contains "${case_dir}/state/patched" "available"

  local ready_dir="${TEST_ROOT}/recheck-ready"
  setup_case "${ready_dir}" "$(inventory "$(lease_configmap "${CLUSTER_NAME}" provisioning)")" pre ready
  desired_clusters_cm "$(single_cluster_yaml)" > "${ready_dir}/state/desired-cm.json"

  run_step "${ready_dir}" "${BUDGET_DEFAULTS[@]}" \
    || fail "reconcile of a finished install failed"

  assert_missing "${ready_dir}/state/rosa-create-cluster"
  assert_contains "${ready_dir}/artifacts/controller-report.txt" "PROVISIONED: ${CLUSTER_NAME} (available)"
}

# ---------------------------------------------------------------------------
# Cancellation still wins over the budget paths.
# ---------------------------------------------------------------------------
test_cancellation_still_reports_cancelled() {
  local case_dir="${TEST_ROOT}/cancelled"
  setup_case "${case_dir}" "$(inventory)" after-create installing
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  local rc=0
  run_step_async "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    PROVISION_POLL_INTERVAL_SECONDS=2 \
    PROVISION_MAX_POLL_ATTEMPTS=60

  local waited=0
  while [[ ! -f "${case_dir}/state/created-cluster" ]] && (( waited < 300 )); do
    /bin/sleep 0.1
    waited=$((waited + 1))
  done
  [[ -f "${case_dir}/state/created-cluster" ]] || fail "step never reached provisioning before cancellation"

  kill -TERM "${RUN_STEP_PID}"
  wait "${RUN_STEP_PID}" || rc=$?
  RUN_STEP_PID=""
  assert_status "${rc}" 143 "cancelled controller run"
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"outcome":"cancelled"'
  assert_valid_jsonl "${case_dir}/artifacts/provisioning-outcomes.jsonl"
  assert_contains "${case_dir}/output.log" "Controller cancelled"
}

# ---------------------------------------------------------------------------
# Diagnostics stay inside the allowlisted vocabulary and never carry OCM text,
# including the cluster state itself.
# ---------------------------------------------------------------------------
test_diagnostics_are_allowlisted_and_sanitized() {
  local case_dir="${TEST_ROOT}/diagnostics"
  local status_extra
  status_extra=$(jq -n --arg sensitive "${SENSITIVE}" '{
    dns_ready: true,
    configuration_mode: $sensitive,
    description: $sensitive,
    provision_error_code: $sensitive,
    provision_error_message: $sensitive
  }')
  setup_case "${case_dir}" "$(inventory)" after-create "${SENSITIVE}" "${status_extra}"
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" PROVISION_MAX_POLL_ATTEMPTS=2 \
    || fail "diagnostics run failed"

  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"dns_ready":"true"'
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"oidc_ready":"unavailable"'
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"configuration_mode":"unsupported"'
  # An OCM state outside the known set is reported as "unknown", never verbatim.
  assert_contains "${case_dir}/artifacts/provisioning-outcomes.jsonl" '"state":"unknown"'
  assert_valid_jsonl "${case_dir}/artifacts/provisioning-outcomes.jsonl"
  assert_no_sensitive_output "${case_dir}"
}

# ---------------------------------------------------------------------------
# A deletion only starts when its whole worst case fits in the budget, and is
# otherwise deferred without touching the cluster or its lease entry.
# ---------------------------------------------------------------------------
test_replacement_respects_the_delete_budget() {
  local error_at inventory_json
  error_at=$(date -u -d "-3 hours" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
    || date -u -v-3H '+%Y-%m-%dT%H:%M:%SZ')
  inventory_json=$(inventory "$(lease_configmap "${CLUSTER_NAME}" error "${error_at}")")

  local deferred_dir="${TEST_ROOT}/replace-deferred"
  setup_case "${deferred_dir}" "${inventory_json}" pre error
  desired_clusters_cm "$(single_cluster_yaml)" > "${deferred_dir}/state/desired-cm.json"

  run_step "${deferred_dir}" "${BUDGET_DEFAULTS[@]}" \
    ERROR_REPLACE_HOURS=1 \
    DELETE_CLEANUP_SLACK_SECONDS=100000 \
    || fail "deferred replacement run failed"

  assert_missing "${deferred_dir}/state/rosa-delete-cluster"
  assert_contains "${deferred_dir}/artifacts/controller-report.txt" \
    "DEFERRED: ${CLUSTER_NAME} (replacement needs more run budget)"
  assert_not_contains "${deferred_dir}/state/deleted" "configmap ${CLUSTER_NAME}"
  # The error stamp is left alone, so the replacement clock keeps running.
  assert_missing "${deferred_dir}/state/patched"

  local runs_dir="${TEST_ROOT}/replace-runs"
  setup_case "${runs_dir}" "${inventory_json}" pre error
  desired_clusters_cm "$(single_cluster_yaml)" > "${runs_dir}/state/desired-cm.json"

  run_step "${runs_dir}" "${BUDGET_DEFAULTS[@]}" ERROR_REPLACE_HOURS=1 \
    || fail "replacement run failed"

  assert_line_count "${runs_dir}/state/rosa-delete-cluster" 1
  assert_contains "${runs_dir}/state/deleted" "configmap ${CLUSTER_NAME}"
  assert_not_contains "${runs_dir}/artifacts/controller-report.txt" "DEFERRED"
}

# ---------------------------------------------------------------------------
# A refresh takes a healthy cluster out of the pool, so it must not start
# without the budget to finish the deletion it implies.
# ---------------------------------------------------------------------------
test_refresh_respects_the_delete_budget() {
  local inventory_json
  inventory_json=$(inventory "$(lease_configmap "${CLUSTER_NAME}" available)")
  # A fixed weekday, stubbed for the step too, so neither scenario can be
  # skipped by the refresh-day comparison when the run straddles midnight.
  local refresh_day=3

  local deferred_dir="${TEST_ROOT}/refresh-deferred"
  setup_case "${deferred_dir}" "${inventory_json}" pre ready
  desired_clusters_cm "$(single_cluster_yaml)" > "${deferred_dir}/state/desired-cm.json"
  printf '%s\n' "${refresh_day}" > "${deferred_dir}/state/weekday"

  run_step "${deferred_dir}" "${BUDGET_DEFAULTS[@]}" \
    MAX_CLUSTER_AGE_HOURS=1 \
    "REFRESH_DAY=${refresh_day}" \
    DELETE_CLEANUP_SLACK_SECONDS=100000 \
    || fail "deferred refresh run failed"

  assert_contains "${deferred_dir}/artifacts/controller-report.txt" \
    "DEFERRED: ${CLUSTER_NAME} (refresh needs more run budget)"
  assert_missing "${deferred_dir}/state/rosa-delete-cluster"
  # The cluster is still available: it was never taken into maintenance.
  assert_not_contains "${deferred_dir}/state/patched" "maintenance"
  assert_not_contains "${deferred_dir}/state/deleted" "configmap ${CLUSTER_NAME}"

  local runs_dir="${TEST_ROOT}/refresh-runs"
  setup_case "${runs_dir}" "${inventory_json}" pre ready
  desired_clusters_cm "$(single_cluster_yaml)" > "${runs_dir}/state/desired-cm.json"
  printf '%s\n' "${refresh_day}" > "${runs_dir}/state/weekday"

  run_step "${runs_dir}" "${BUDGET_DEFAULTS[@]}" \
    MAX_CLUSTER_AGE_HOURS=1 \
    "REFRESH_DAY=${refresh_day}" \
    || fail "refresh run failed"

  assert_contains "${runs_dir}/artifacts/controller-report.txt" "REFRESH: ${CLUSTER_NAME}"
  assert_line_count "${runs_dir}/state/rosa-delete-cluster" 1
  assert_not_contains "${runs_dir}/artifacts/controller-report.txt" "DEFERRED"
}

# ---------------------------------------------------------------------------
# Decommissioning an undesired cluster is a deletion too.
# ---------------------------------------------------------------------------
test_decommission_respects_the_delete_budget() {
  local inventory_json
  inventory_json=$(inventory "$(lease_configmap "rosa-lease-retired" available)")

  local deferred_dir="${TEST_ROOT}/decommission-deferred"
  setup_case "${deferred_dir}" "${inventory_json}" pre ready
  desired_clusters_cm "$(single_cluster_yaml)" > "${deferred_dir}/state/desired-cm.json"

  run_step "${deferred_dir}" "${BUDGET_DEFAULTS[@]}" \
    PROVISION_MIN_BUDGET_SECONDS=100000 \
    DELETE_CLEANUP_SLACK_SECONDS=100000 \
    || fail "deferred decommission run failed"

  assert_contains "${deferred_dir}/artifacts/controller-report.txt" \
    "DEFERRED: rosa-lease-retired (decommission needs more run budget)"
  assert_missing "${deferred_dir}/state/rosa-delete-cluster"
  assert_not_contains "${deferred_dir}/state/deleted" "configmap rosa-lease-retired"

  local runs_dir="${TEST_ROOT}/decommission-runs"
  setup_case "${runs_dir}" "${inventory_json}" pre ready
  desired_clusters_cm "$(single_cluster_yaml)" > "${runs_dir}/state/desired-cm.json"

  run_step "${runs_dir}" "${BUDGET_DEFAULTS[@]}" PROVISION_MIN_BUDGET_SECONDS=100000 \
    || fail "decommission run failed"

  assert_contains "${runs_dir}/artifacts/controller-report.txt" "DECOMMISSION: rosa-lease-retired"
  assert_line_count "${runs_dir}/state/rosa-delete-cluster" 1
  assert_contains "${runs_dir}/state/deleted" "configmap rosa-lease-retired"
}

# ---------------------------------------------------------------------------
# Settings are validated as decimal, so they have to be budgeted as decimal
# too: bash arithmetic reads a leading zero as an octal prefix.
# ---------------------------------------------------------------------------
test_leading_zero_settings_are_read_as_decimal() {
  local case_dir="${TEST_ROOT}/leading-zero-interval"
  setup_case "${case_dir}" "$(inventory)" after-create installing
  desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

  run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" \
    PROVISION_POLL_INTERVAL_SECONDS=010 \
    PROVISION_MAX_POLL_ATTEMPTS=2 \
    || fail "leading-zero poll interval run failed"

  # The setting is carried as the decimal 10 the validation accepted, so the
  # waits and the budget arithmetic agree on it instead of reading octal 8.
  [[ "$(sort -u "${case_dir}/state/sleep-delays" | tr '\n' ' ')" == "10 " ]] \
    || fail "unexpected sleep delays: $(sort -u "${case_dir}/state/sleep-delays" | tr '\n' ' ')"

  # A value that is a decimal number but not an octal one must still budget
  # the run rather than break the arithmetic that reads it.
  local octal_dir="${TEST_ROOT}/leading-zero-timeout"
  setup_case "${octal_dir}" "$(inventory)" after-create ready
  desired_clusters_cm "$(single_cluster_yaml)" > "${octal_dir}/state/desired-cm.json"

  run_step "${octal_dir}" "${BUDGET_DEFAULTS[@]}" STEP_TIMEOUT_SECONDS=08000 \
    || fail "leading-zero step timeout run failed"

  assert_not_contains "${octal_dir}/output.log" "value too great for base"
  assert_contains "${octal_dir}/state/applied" 'rosa-cluster-lease/status: available'
}

# ---------------------------------------------------------------------------
# A budget that cannot fit its own reserves, or that is not a number at all, is
# a configuration error caught before anything is created.
# ---------------------------------------------------------------------------
test_invalid_budget_is_rejected() {
  local case_dir rc setting
  local -a invalid_settings=(
    "STEP_TIMEOUT_SECONDS=600 CONTROLLER_SHUTDOWN_RESERVE_SECONDS=300 CONTROLLER_FINALIZATION_RESERVE_SECONDS=300"
    "STEP_TIMEOUT_SECONDS=2h0m0s"
    "PROVISION_MAX_POLL_ATTEMPTS=0"
    "PROVISION_POLL_INTERVAL_SECONDS=abc"
    "DELETE_CONFIRM_MAX_ATTEMPTS=-1"
    # Reserves whose sum wraps a signed 64-bit integer: each value passes a
    # bare positive-number check, and their sum compares as negative.
    "STEP_TIMEOUT_SECONDS=7200 CONTROLLER_SHUTDOWN_RESERVE_SECONDS=9223372036854775700 CONTROLLER_FINALIZATION_RESERVE_SECONDS=900"
    # A value bash would silently wrap rather than reject on conversion.
    "PROVISION_POLL_INTERVAL_SECONDS=99999999999999999999"
    # Above the accepted ceiling, so no later product can overflow either.
    "STEP_TIMEOUT_SECONDS=31536001"
  )
  local index=0
  for setting in "${invalid_settings[@]}"; do
    index=$((index + 1))
    case_dir="${TEST_ROOT}/invalid-budget-${index}"
    rc=0
    setup_case "${case_dir}" "$(inventory)" after-create installing
    desired_clusters_cm "$(single_cluster_yaml)" > "${case_dir}/state/desired-cm.json"

    # shellcheck disable=SC2086 # Each entry is a list of NAME=VALUE settings.
    run_step "${case_dir}" "${BUDGET_DEFAULTS[@]}" ${setting} || rc=$?

    assert_status "${rc}" 2 "invalid run budget (${setting})"
    assert_contains "${case_dir}/output.log" "Invalid run budget"
    assert_missing "${case_dir}/state/rosa-create-cluster"
  done
}

test_budget_and_condition_helpers
test_defaults_match_the_ref
test_normal_provisioning_is_unchanged
test_existing_ocm_cluster_is_adopted_not_recreated
test_installer_error_is_still_an_error
test_attempt_exhaustion_is_not_a_deferral
test_attempt_exhaustion_wins_over_the_budget
test_serial_installs_defer_within_budget
test_no_poll_is_started_past_the_deadline
test_deferral_reports_an_unregistered_install
test_budget_is_rechecked_after_version_resolution
test_later_reconcile_resumes_same_install
test_cancellation_still_reports_cancelled
test_diagnostics_are_allowlisted_and_sanitized
test_replacement_respects_the_delete_budget
test_refresh_respects_the_delete_budget
test_decommission_respects_the_delete_budget
test_leading_zero_settings_are_read_as_decimal
test_invalid_budget_is_rejected

echo "PASS: rosa cluster lease controller budget and diagnostics tests"
