#!/bin/bash

# Offline behavior tests for the ROSA Classic STS conformance step.
#
# The step script is executed for real against mocked `oc` and `openshift-tests`
# binaries, so no cluster, cloud account, or CI run is involved. The tests pin
# the two properties the cleanup-diagnostics snapshot must never break -- the
# exact test result and the SKIP_MONITOR_TEST override -- plus the bounded,
# minimized, and unambiguous shape of the snapshot itself.
#
# Like the step script, the tests depend only on bash and coreutils, so they run
# wherever the step-registry shellcheck job runs. All fixtures are synthetic.

set -o nounset
set -o errexit
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
COMMAND_SCRIPT="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/aws/sts/conformance/test/rosa-aws-sts-conformance-test-commands.sh"
REF_FILE="${SCRIPT_DIR}/../../ci-operator/step-registry/rosa/aws/sts/conformance/test/rosa-aws-sts-conformance-test-ref.yaml"
TEST_ROOT=$(mktemp -d)
trap 'chmod -R u+w "${TEST_ROOT}" 2>/dev/null; rm -rf "${TEST_ROOT}"' EXIT

# Mirrors of the scope and bounds the step script fixes, so a change to either
# side shows up here rather than silently widening a public artifact.
EXPECTED_NAMESPACE="openshift-ocm-agent-operator"
EXPECTED_MAX_JOBS=5
EXPECTED_MAX_PODS=4
EXPECTED_MAX_EVENTS=20
EXPECTED_BUDGET_SECONDS=120
EXPECTED_REQUEST_TIMEOUT="--request-timeout=30s"

# Every emitted record is a flat JSON object whose values are strings without
# quotes or backslashes, integers, or null. Pinning that grammar validates the
# hand-built JSON without needing an interpreter.
JSONL_PAIR='"[A-Za-z]+":("[^"\\]*"|-?[0-9]+|null)'
JSONL_LINE="^\{${JSONL_PAIR}(,${JSONL_PAIR})*\}$"

# Everything the snapshot is allowed to say. Any other string value in the
# artifact is a data-minimization regression.
ALLOWED_STRING_VALUES=$(printf '%s\n' \
  kind note scope job jobCondition pod container event status detail \
  namespace namePattern objectNames query result type status reason role \
  phase waitingReason terminatedReason involvedKind \
  startTime finishedAt lastTransitionTime firstTimestamp lastTimestamp \
  jobIndex podIndex containerIndex active succeeded failed count exitCode \
  restartCount matched malformed limit \
  maxJobs maxPodsPerJob maxEventsPerJob budgetSeconds \
  point-in-time-snapshot objects-deleted-before-this-snapshot-cannot-be-recovered \
  omitted-replaced-by-indexes "${EXPECTED_NAMESPACE}" cleanup other \
  ok empty truncated unavailable \
  jobs pods containers events jobConditions \
  Complete Failed Suspended FailureTarget SuccessCriteriaMet \
  True False Unknown \
  BackoffLimitExceeded CompletionsReached DeadlineExceeded FailedIndexes \
  JobResumed JobSuspended MaxFailedIndexesExceeded PodFailurePolicy SuccessPolicy \
  Pending Running Succeeded \
  Evicted NodeAffinity NodeLost Preempting Shutdown Terminated \
  UnexpectedAdmissionError \
  ConfigPodSandboxError ContainerCreating ContainerStatusUnknown \
  CrashLoopBackOff CreateContainerConfigError CreateContainerError \
  CreatePodSandboxError ErrImageNeverPull ErrImagePull ImageInspectError \
  ImagePullBackOff InvalidImageName PodInitializing PostStartHookError \
  RegistryUnavailable RunContainerError \
  Completed ContainerCannotRun Error OOMKilled StartError \
  Normal Warning \
  BackOff Created FailedAttachVolume FailedCreate FailedCreatePodSandBox \
  FailedDelete FailedKillPod FailedMount FailedScheduling InspectFailed \
  Killing NetworkNotReady NodeNotReady Preempted Pulled Pulling SandboxChanged \
  Scheduled Started SuccessfulCreate SuccessfulDelete Unhealthy \
  Job Pod init container | sort -u)

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_status() {
  local actual="$1" expected="$2" description="$3"
  [[ "${actual}" == "${expected}" ]] || fail "${description}: expected exit status ${expected}, got ${actual}"
}

assert_contains() {
  local file="$1" expected="$2"
  if ! grep -Fq -- "${expected}" "${file}"; then
    sed -n '1,120p' "${file}" >&2
    fail "expected '${expected}' in ${file}"
  fi
}

assert_not_contains() {
  local file="$1" unexpected="$2"
  if grep -Fq -- "${unexpected}" "${file}"; then
    sed -n '1,120p' "${file}" >&2
    fail "did not expect '${unexpected}' in ${file}"
  fi
}

assert_line_count() {
  local file="$1" pattern="$2" expected="$3"
  local actual
  actual=$(grep -Fc -- "${pattern}" "${file}" || true)
  [[ "${actual}" == "${expected}" ]] || fail "expected ${expected} lines matching '${pattern}' in ${file}, got ${actual}"
}

assert_valid_jsonl() {
  local file="$1" offending
  [[ -s "${file}" ]] || fail "${file} is empty"
  if offending=$(grep -nvE -- "${JSONL_LINE}" "${file}"); then
    printf '%s\n' "${offending}" >&2
    fail "${file} contains lines that are not flat JSON objects"
  fi
}

# The snapshot may only ever contain strings the step itself can produce:
# record keys, fixed literals, and documented API enum values. A timestamp is
# allowed because it cannot be enumerated, but its shape admits only digits.
assert_minimized() {
  local file="$1" value
  while IFS= read -r value; do
    value="${value#\"}"
    value="${value%\"}"
    [[ -n "${value}" ]] || continue
    [[ "${value}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$ ]] && continue
    grep -qxF -- "${value}" <<<"${ALLOWED_STRING_VALUES}" ||
      fail "snapshot leaked an unexpected string value: '${value}'"
  done < <(grep -oE -- '"[^"\\]*"' "${file}")
}

# Every query must reach exactly one terminal verdict, so a reader never has to
# reconcile two contradictory results for the same query.
assert_single_result_per_query() {
  local file="$1" query duplicated
  duplicated=$(grep -oE -- '"query":"[A-Za-z]+","jobIndex":[0-9]+,"podIndex":(null|[0-9]+)' "${file}" |
    sort | uniq -d)
  [[ -z "${duplicated}" ]] || fail "more than one status record for: ${duplicated}"
  for query in jobs pods events jobConditions containers; do
    if grep -Fq -- "\"query\":\"${query}\"" "${file}"; then
      grep -F -- "\"query\":\"${query}\"" "${file}" |
        grep -qvE -- '"result":"(ok|empty|truncated|unavailable)"' &&
        fail "query ${query} reported a result outside the documented set"
    fi
  done
  return 0
}

snapshot_for() {
  printf '%s/artifacts/cleanup-diagnostics/cleanup-diagnostics.jsonl' "$1"
}

assert_no_snapshot() {
  local case_dir="$1" description="$2"
  [[ ! -e "${case_dir}/artifacts/cleanup-diagnostics" ]] || fail "${description}: expected no snapshot"
  assert_not_contains "${case_dir}/state/oc-calls" 'get jobs'
}

# Writes the mock binaries the step script calls. Behavior is driven entirely by
# files under MOCK_STATE_DIR so each case can shape it without new mocks.
make_mocks() {
  local mock_dir="$1"
  mkdir -p "${mock_dir}"

  cat >"${mock_dir}/oc" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"${MOCK_STATE_DIR}/oc-calls"
selector=""
previous=""
for argument in "$@"; do
  [[ "${previous}" != "--selector" ]] || selector="${argument}"
  previous="${argument}"
done
case "$*" in
  *"adm policy"*)
    exit 0
    ;;
  *"infrastructure cluster"*)
    printf 'us-east-1'
    exit 0
    ;;
  *" nodes"*)
    printf 'us-east-1a'
    exit 0
    ;;
  *"get jobs"*)
    [[ ! -f "${MOCK_STATE_DIR}/jobs-unavailable" ]] || exit 1
    [[ ! -f "${MOCK_STATE_DIR}/jobs" ]] || cat "${MOCK_STATE_DIR}/jobs"
    exit 0
    ;;
  *"get pods"*)
    [[ ! -f "${MOCK_STATE_DIR}/pods-unavailable" ]] || exit 1
    # Emulate a cluster that only carries the legacy Job label.
    if [[ -f "${MOCK_STATE_DIR}/pods-legacy-label-only" && "${selector}" != job-name=* ]]; then
      exit 1
    fi
    [[ ! -f "${MOCK_STATE_DIR}/pods" ]] || cat "${MOCK_STATE_DIR}/pods"
    exit 0
    ;;
  *"get events"*)
    [[ ! -f "${MOCK_STATE_DIR}/events-unavailable" ]] || exit 1
    [[ ! -f "${MOCK_STATE_DIR}/events" ]] || cat "${MOCK_STATE_DIR}/events"
    exit 0
    ;;
esac
exit 0
EOF

  cat >"${mock_dir}/openshift-tests" <<'EOF'
#!/bin/bash
if [[ -f "${MOCK_STATE_DIR}/tests-output" ]]; then
  cat "${MOCK_STATE_DIR}/tests-output"
fi
exit "$(cat "${MOCK_STATE_DIR}/tests-exit-code")"
EOF

  chmod 0755 "${mock_dir}/oc" "${mock_dir}/openshift-tests"
}

# Creates a case directory and fixes the conformance result, so fixtures can be
# staged before the run. Echoes the case directory.
prepare_case() {
  local case_name="$1" tests_exit_code="$2"
  local case_dir="${TEST_ROOT}/${case_name}"
  mkdir -p "${case_dir}/state"
  printf '%s' "${tests_exit_code}" >"${case_dir}/state/tests-exit-code"
  printf '%s' "${case_dir}"
}

# Runs the step script in an isolated case directory and echoes its exit status.
# Extra arguments are NAME=VALUE environment overrides for the step.
run_script() {
  local case_name="$1"
  shift
  local case_dir="${TEST_ROOT}/${case_name}"
  mkdir -p "${case_dir}/shared" "${case_dir}/artifacts" "${case_dir}/state" "${case_dir}/bin"
  make_mocks "${case_dir}/bin"
  touch "${case_dir}/shared/kubeconfig" "${case_dir}/state/oc-calls"

  local status=0
  env -i \
    PATH="${case_dir}/bin:/usr/bin:/bin" \
    HOME="${case_dir}" \
    MOCK_STATE_DIR="${case_dir}/state" \
    SHARED_DIR="${case_dir}/shared" \
    ARTIFACT_DIR="${case_dir}/artifacts" \
    NAMESPACE="ci-op-test" \
    TEST_SUITE="openshift/conformance/parallel" \
    "$@" \
    bash "${COMMAND_SCRIPT}" >"${case_dir}/output.log" 2>&1 || status=$?
  printf '%s' "${status}"
}

# One matching cleanup Job and one Job that does not match the name pattern.
# All fixture values are synthetic.
JOBS_FIXTURE='example-cleanup-28412|0|1|1|Failed,True,BackoffLimitExceeded,2026-02-03T04:05:06Z;
example-controller-28412|0|1||'

# The pod that failed to pull its image, and the replacement that succeeded.
PODS_FIXTURE='example-cleanup-28412-first|Pending||2026-02-03T04:00:00Z|init,,Completed,0,2026-02-03T04:00:05Z,0;container,ImagePullBackOff,,,,3;
example-cleanup-28412-retry|Succeeded||2026-02-03T04:02:00Z|container,,Completed,0,2026-02-03T04:03:00Z,0;'

EVENTS_FIXTURE='Pod|example-cleanup-28412-first|Warning|Failed|6|2026-02-03T04:00:10Z|2026-02-03T04:01:40Z|||
Pod|example-cleanup-28412-retry|Normal|Pulled|1|2026-02-03T04:02:10Z|2026-02-03T04:02:10Z|||
Pod|unrelated-pod|Warning|Failed|9|2026-02-03T04:02:10Z|2026-02-03T04:02:10Z|||'

stage_full_fixtures() {
  local case_dir="$1"
  printf '%s\n' "${JOBS_FIXTURE}" >"${case_dir}/state/jobs"
  printf '%s\n' "${PODS_FIXTURE}" >"${case_dir}/state/pods"
  printf '%s\n' "${EVENTS_FIXTURE}" >"${case_dir}/state/events"
}

# A conformance failure must keep its exit code and record the cleanup evidence
# that the post-phase artifacts were missing: Job conditions and first pod state.
test_failure_captures_bounded_evidence() {
  local case_dir status snapshot
  case_dir="$(prepare_case failure_captures_evidence 1)"
  printf 'Blocking test failures:\n' >"${case_dir}/state/tests-output"
  stage_full_fixtures "${case_dir}"

  status="$(run_script failure_captures_evidence)"
  assert_status "${status}" 1 "conformance failure"

  snapshot="$(snapshot_for "${case_dir}")"
  [[ -f "${snapshot}" ]] || fail "expected a snapshot at ${snapshot}"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_single_result_per_query "${snapshot}"

  # Deleted objects are unrecoverable, so the snapshot says what it is, and it
  # states the scope and bounds it was collected under.
  assert_contains "${snapshot}" '{"kind":"note","note":"point-in-time-snapshot","detail":"objects-deleted-before-this-snapshot-cannot-be-recovered"}'
  assert_contains "${snapshot}" "{\"kind\":\"scope\",\"namespace\":\"${EXPECTED_NAMESPACE}\",\"namePattern\":\"cleanup\",\"objectNames\":\"omitted-replaced-by-indexes\",\"maxJobs\":${EXPECTED_MAX_JOBS},\"maxPodsPerJob\":${EXPECTED_MAX_PODS},\"maxEventsPerJob\":${EXPECTED_MAX_EVENTS},\"budgetSeconds\":${EXPECTED_BUDGET_SECONDS}}"

  # Job status conditions, which the post-phase artifacts lacked.
  assert_contains "${snapshot}" '{"kind":"job","jobIndex":1,"active":0,"succeeded":1,"failed":1}'
  assert_contains "${snapshot}" '{"kind":"jobCondition","jobIndex":1,"type":"Failed","status":"True","reason":"BackoffLimitExceeded","lastTransitionTime":"2026-02-03T04:05:06Z"}'

  # First pod state, including the registry pull failure and the replacement.
  assert_contains "${snapshot}" '{"kind":"pod","jobIndex":1,"podIndex":1,"phase":"Pending","reason":"","startTime":"2026-02-03T04:00:00Z"}'
  assert_contains "${snapshot}" '"podIndex":1,"containerIndex":1,"role":"init","waitingReason":"","terminatedReason":"Completed","exitCode":0'
  assert_contains "${snapshot}" '"podIndex":1,"containerIndex":2,"role":"container","waitingReason":"ImagePullBackOff","terminatedReason":"","exitCode":null,"finishedAt":"","restartCount":3'
  assert_contains "${snapshot}" '{"kind":"pod","jobIndex":1,"podIndex":2,"phase":"Succeeded","reason":"","startTime":"2026-02-03T04:02:00Z"}'
  assert_contains "${snapshot}" '"podIndex":2,"containerIndex":1,"role":"container","waitingReason":"","terminatedReason":"Completed","exitCode":0,"finishedAt":"2026-02-03T04:03:00Z","restartCount":0'

  # Event reason and timing, attributed to a pod index rather than a pod name.
  assert_contains "${snapshot}" '{"kind":"event","jobIndex":1,"podIndex":1,"involvedKind":"Pod","type":"Warning","reason":"Failed","count":6,"firstTimestamp":"2026-02-03T04:00:10Z","lastTimestamp":"2026-02-03T04:01:40Z"}'
  assert_contains "${snapshot}" '"podIndex":2,"involvedKind":"Pod","type":"Normal","reason":"Pulled"'

  # Scope: only the matching Job, and only events for the pods it owns.
  assert_line_count "${snapshot}" '"kind":"job"' 1
  assert_line_count "${snapshot}" '"kind":"event"' 2
  assert_contains "${snapshot}" '{"kind":"status","query":"jobs","jobIndex":0,"podIndex":null,"result":"ok","matched":1,"malformed":0}'
  assert_contains "${snapshot}" '"query":"jobConditions","jobIndex":1,"podIndex":null,"result":"ok","matched":1,"malformed":0'
  assert_contains "${snapshot}" '"query":"pods","jobIndex":1,"podIndex":null,"result":"ok","matched":2,"malformed":0'
  assert_contains "${snapshot}" '"query":"containers","jobIndex":1,"podIndex":1,"result":"ok","matched":2,"malformed":0'
  assert_contains "${snapshot}" '"query":"events","jobIndex":1,"podIndex":null,"result":"ok","matched":2,"malformed":0'

  echo "ok: failure path records bounded cleanup evidence and keeps exit status 1"
}

# Every read is namespaced to the one namespace where the gap was observed,
# time-bounded, and asks only for the fields the snapshot records.
test_api_reads_are_scoped_and_shaped() {
  local case_dir status calls diagnostics_calls
  case_dir="$(prepare_case api_reads 1)"
  stage_full_fixtures "${case_dir}"

  status="$(run_script api_reads)"
  assert_status "${status}" 1 "conformance failure"
  calls="${case_dir}/state/oc-calls"
  # The diagnostics reads are exactly the time-bounded ones; the step's
  # pre-existing region and zone lookups are not in scope here.
  diagnostics_calls="${case_dir}/state/diagnostics-oc-calls"
  grep -F -- "${EXPECTED_REQUEST_TIMEOUT}" "${calls}" >"${diagnostics_calls}"

  assert_contains "${diagnostics_calls}" "get jobs --namespace ${EXPECTED_NAMESPACE}"
  assert_contains "${diagnostics_calls}" "get pods --namespace ${EXPECTED_NAMESPACE}"
  assert_contains "${diagnostics_calls}" "get events --namespace ${EXPECTED_NAMESPACE}"
  assert_not_contains "${calls}" '--all-namespaces'
  assert_line_count "${calls}" "${EXPECTED_REQUEST_TIMEOUT}" 3

  # The namespace is read once for events, not once per Job.
  assert_line_count "${calls}" 'get events' 1

  # The templates ask for exactly the fields the records carry, and nothing
  # else: no messages, images, node names, labels or annotations.
  assert_contains "${diagnostics_calls}" '.status.conditions[*]}{.type}{","}{.status}{","}{.reason}'
  assert_contains "${diagnostics_calls}" '.status.initContainerStatuses[*]}init'
  assert_contains "${diagnostics_calls}" '.status.containerStatuses[*]}container'
  assert_contains "${diagnostics_calls}" '{.state.waiting.reason}{","}{.state.terminated.reason}'
  assert_contains "${diagnostics_calls}" '{.state.terminated.finishedAt}{","}{.restartCount}'
  assert_contains "${diagnostics_calls}" '{.metadata.name}{"|"}{.status.phase}{"|"}{.status.reason}'
  assert_contains "${diagnostics_calls}" '{.involvedObject.kind}{"|"}{.involvedObject.name}{"|"}{.type}{"|"}'
  assert_contains "${diagnostics_calls}" '{.eventTime}{"|"}{.series.count}{"|"}{.series.lastObservedTime}'
  assert_not_contains "${diagnostics_calls}" '.message'
  assert_not_contains "${diagnostics_calls}" '.nodeName'
  assert_not_contains "${diagnostics_calls}" '.image'
  assert_not_contains "${diagnostics_calls}" '.metadata.labels'
  assert_not_contains "${diagnostics_calls}" '.metadata.annotations'

  echo "ok: API reads are namespaced, time-bounded, and field-scoped"
}

# No object name may reach a public artifact, even though the step reads names
# to select pods and to attribute events.
test_object_names_are_omitted() {
  local case_dir status snapshot
  case_dir="$(prepare_case names_omitted 1)"
  stage_full_fixtures "${case_dir}"

  status="$(run_script names_omitted)"
  assert_status "${status}" 1 "conformance failure"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_minimized "${snapshot}"
  assert_not_contains "${snapshot}" 'example-cleanup-28412'
  assert_not_contains "${snapshot}" 'example-controller'
  assert_not_contains "${snapshot}" 'unrelated-pod'
  assert_not_contains "${snapshot}" '28412'

  echo "ok: object names never reach the artifact"
}

# An arbitrary controller-supplied value must collapse to the generic bucket,
# not pass through because it happens to look like an identifier.
test_unknown_values_become_other() {
  local case_dir status snapshot
  case_dir="$(prepare_case unknown_values 1)"
  printf 'example-cleanup-28412|0|0|1|Failed,True,PlaceholderTokenValue,2026-02-03T04:05:06Z;\n' \
    >"${case_dir}/state/jobs"
  printf 'example-cleanup-28412-first|Pending|PlaceholderPodReason|2026-02-03T04:00:00Z|container,InternalRegistryHostPlaceholder,,,,0;\n' \
    >"${case_dir}/state/pods"
  printf 'Pod|example-cleanup-28412-first|Warning|PlaceholderReasonValue|3|2026-02-03T04:00:10Z|2026-02-03T04:01:40Z|||\n' \
    >"${case_dir}/state/events"

  status="$(run_script unknown_values)"
  assert_status "${status}" 1 "conformance failure with unrecognized values"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_not_contains "${snapshot}" 'PlaceholderTokenValue'
  assert_not_contains "${snapshot}" 'PlaceholderPodReason'
  assert_not_contains "${snapshot}" 'InternalRegistryHostPlaceholder'
  assert_not_contains "${snapshot}" 'PlaceholderReasonValue'
  assert_contains "${snapshot}" '"type":"Failed","status":"True","reason":"other"'
  assert_contains "${snapshot}" '"phase":"Pending","reason":"other"'
  assert_contains "${snapshot}" '"waitingReason":"other"'
  assert_contains "${snapshot}" '"type":"Warning","reason":"other"'

  echo "ok: unrecognized values collapse to the generic bucket"
}

# A pod-level failure reason, such as an eviction, is recorded: it is the field
# that carries the answer when no container ever ran.
test_pod_level_reason_is_recorded() {
  local case_dir status snapshot
  case_dir="$(prepare_case pod_level_reason 1)"
  printf '%s\n' "${JOBS_FIXTURE}" >"${case_dir}/state/jobs"
  printf 'example-cleanup-28412-first|Failed|Evicted|2026-02-03T04:00:00Z|\n' >"${case_dir}/state/pods"

  status="$(run_script pod_level_reason)"
  assert_status "${status}" 1 "conformance failure with an evicted cleanup pod"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_contains "${snapshot}" '{"kind":"pod","jobIndex":1,"podIndex":1,"phase":"Failed","reason":"Evicted","startTime":"2026-02-03T04:00:00Z"}'

  echo "ok: a pod-level failure reason is recorded"
}

# A pod with no container status yet -- stuck scheduling, or pulling its image --
# is the state the snapshot exists to capture, so it must still be recorded.
test_pod_without_container_status() {
  local case_dir status snapshot
  case_dir="$(prepare_case pod_without_container_status 1)"
  printf '%s\n' "${JOBS_FIXTURE}" >"${case_dir}/state/jobs"
  printf 'example-cleanup-28412-first|Pending||2026-02-03T04:00:00Z|\n' >"${case_dir}/state/pods"

  status="$(run_script pod_without_container_status)"
  assert_status "${status}" 1 "conformance failure with a pod that has no container status"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_single_result_per_query "${snapshot}"
  assert_contains "${snapshot}" '{"kind":"pod","jobIndex":1,"podIndex":1,"phase":"Pending","reason":"","startTime":"2026-02-03T04:00:00Z"}'
  assert_line_count "${snapshot}" '"kind":"container"' 0
  assert_contains "${snapshot}" '"query":"containers","jobIndex":1,"podIndex":1,"result":"empty","matched":0,"malformed":0'
  assert_contains "${snapshot}" '"query":"pods","jobIndex":1,"podIndex":null,"result":"ok","matched":1,"malformed":0'

  echo "ok: a pod with no container status is still recorded"
}

# The Job outlived its pods: the pod state is gone and cannot be recovered, and
# that must read as empty rather than as a failed read. The events that survive
# are then the only evidence, so they must still be attributed to the Job.
test_deleted_pods_report_empty() {
  local case_dir status snapshot
  case_dir="$(prepare_case deleted_pods 1)"
  printf '%s\n' "${JOBS_FIXTURE}" >"${case_dir}/state/jobs"
  : >"${case_dir}/state/pods"
  printf 'Pod|example-cleanup-28412-first|Warning|Failed|6|2026-02-03T04:00:10Z|2026-02-03T04:01:40Z|||\n' \
    >"${case_dir}/state/events"

  status="$(run_script deleted_pods)"
  assert_status "${status}" 1 "conformance failure after the cleanup pods were deleted"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_single_result_per_query "${snapshot}"
  assert_contains "${snapshot}" '"query":"pods","jobIndex":1,"podIndex":null,"result":"empty","matched":0,"malformed":0'
  assert_contains "${snapshot}" '"kind":"jobCondition"'
  assert_contains "${snapshot}" '{"kind":"event","jobIndex":1,"podIndex":null,"involvedKind":"Pod","type":"Warning","reason":"Failed"'
  assert_not_contains "${snapshot}" '"result":"unavailable"'

  echo "ok: deleted pods report empty while their events still attribute to the Job"
}

# An event belonging to a different Job whose name extends this one must not be
# attributed here when the Job's own pods are known.
test_event_attribution_is_exact() {
  local case_dir status snapshot
  case_dir="$(prepare_case event_attribution 1)"
  printf 'example-cleanup-1|0|0|1|Failed,True,BackoffLimitExceeded,2026-02-03T04:05:06Z;\n' \
    >"${case_dir}/state/jobs"
  printf 'example-cleanup-1-first|Failed||2026-02-03T04:00:00Z|container,,Error,1,2026-02-03T04:00:30Z,0;\n' \
    >"${case_dir}/state/pods"
  printf 'Pod|example-cleanup-1-first|Warning|Failed|2|2026-02-03T04:00:10Z|2026-02-03T04:01:40Z|||\nPod|example-cleanup-1-2-other|Warning|Failed|7|2026-02-03T04:00:10Z|2026-02-03T04:01:40Z|||\n' \
    >"${case_dir}/state/events"

  status="$(run_script event_attribution)"
  assert_status "${status}" 1 "conformance failure with a similarly named Job"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_line_count "${snapshot}" '"kind":"event"' 1
  assert_contains "${snapshot}" '"count":2,'
  assert_not_contains "${snapshot}" '"count":7,'

  echo "ok: events of a similarly named Job are not attributed here"
}

# Events from the modern recorder carry eventTime and series instead of
# firstTimestamp, lastTimestamp, and count. Their timings must be recovered.
test_modern_event_timestamps() {
  local case_dir status snapshot
  case_dir="$(prepare_case modern_event_timestamps 1)"
  printf '%s\n' "${JOBS_FIXTURE}" >"${case_dir}/state/jobs"
  printf 'Job|example-cleanup-28412|Warning|BackoffLimitExceeded||null|null|2026-02-03T04:05:06.123456Z|4|2026-02-03T04:06:00Z\n' \
    >"${case_dir}/state/events"

  status="$(run_script modern_event_timestamps)"
  assert_status "${status}" 1 "conformance failure with modern-recorder events"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_contains "${snapshot}" '"podIndex":null,"involvedKind":"Job","type":"Warning","reason":"BackoffLimitExceeded","count":4,"firstTimestamp":"2026-02-03T04:05:06.123456Z","lastTimestamp":"2026-02-03T04:06:00Z"'
  assert_not_contains "${snapshot}" '"firstTimestamp":"other"'

  echo "ok: modern-recorder event timings are recovered from eventTime and series"
}

# Only the legacy Job label exists on older clusters; the fallback selector must
# still find the pods.
test_legacy_job_label_selector() {
  local case_dir status snapshot
  case_dir="$(prepare_case legacy_job_label 1)"
  printf '%s\n' "${JOBS_FIXTURE}" >"${case_dir}/state/jobs"
  printf '%s\n' "${PODS_FIXTURE}" >"${case_dir}/state/pods"
  touch "${case_dir}/state/pods-legacy-label-only"

  status="$(run_script legacy_job_label)"
  assert_status "${status}" 1 "conformance failure on a cluster with only the legacy Job label"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_contains "${snapshot}" '{"kind":"pod","jobIndex":1,"podIndex":1'
  assert_contains "${case_dir}/state/oc-calls" '--selector batch.kubernetes.io/job-name=example-cleanup-28412'
  assert_contains "${case_dir}/state/oc-calls" '--selector job-name=example-cleanup-28412'

  echo "ok: the legacy Job label selector is used as a fallback"
}

# A pod lookup that fails must never be reported as "no pods".
test_failed_pod_lookup_is_not_empty() {
  local case_dir status snapshot
  case_dir="$(prepare_case failed_pod_lookup 1)"
  printf '%s\n' "${JOBS_FIXTURE}" >"${case_dir}/state/jobs"
  touch "${case_dir}/state/pods-unavailable"

  status="$(run_script failed_pod_lookup)"
  assert_status "${status}" 1 "conformance failure with a failing pod lookup"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_contains "${snapshot}" '"query":"pods","jobIndex":1,"podIndex":null,"result":"unavailable"'
  assert_not_contains "${snapshot}" '"query":"pods","jobIndex":1,"podIndex":null,"result":"empty"'

  echo "ok: a failing pod lookup is unavailable, never empty"
}

# No matching Job is a real answer and must not look like a failed lookup.
test_empty_evidence_is_distinguished() {
  local case_dir status snapshot
  case_dir="$(prepare_case empty_evidence 1)"
  : >"${case_dir}/state/jobs"

  status="$(run_script empty_evidence)"
  assert_status "${status}" 1 "conformance failure with no cleanup Jobs"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_contains "${snapshot}" '"query":"jobs","jobIndex":0,"podIndex":null,"result":"empty","matched":0,"malformed":0'
  assert_not_contains "${snapshot}" '"result":"unavailable"'
  assert_not_contains "${snapshot}" '"kind":"job"'

  echo "ok: an empty result is reported as empty, not as unavailable"
}

# A denied or failed lookup must be reported as unavailable, and must not change
# the test result or abort the step under errexit.
test_denied_evidence_is_distinguished() {
  local case_dir status snapshot
  case_dir="$(prepare_case denied_evidence 1)"
  touch "${case_dir}/state/jobs-unavailable"

  status="$(run_script denied_evidence)"
  assert_status "${status}" 1 "conformance failure with a denied Job lookup"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_contains "${snapshot}" '"query":"jobs","jobIndex":0,"podIndex":null,"result":"unavailable"'
  assert_not_contains "${snapshot}" '"result":"empty"'
  # A denied Job lookup stops the collection; no pod or event read follows.
  assert_not_contains "${case_dir}/state/oc-calls" 'get pods'
  assert_not_contains "${case_dir}/state/oc-calls" 'get events'

  echo "ok: a denied Job lookup is reported as unavailable and preserves exit status 1"
}

# A denied pod or event lookup is per-Job and must not discard the Job evidence.
test_partial_evidence_is_distinguished() {
  local case_dir status snapshot
  case_dir="$(prepare_case partial_evidence 1)"
  printf '%s\n' "${JOBS_FIXTURE}" >"${case_dir}/state/jobs"
  touch "${case_dir}/state/pods-unavailable" "${case_dir}/state/events-unavailable"

  status="$(run_script partial_evidence)"
  assert_status "${status}" 1 "conformance failure with denied pod and event lookups"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_single_result_per_query "${snapshot}"
  assert_contains "${snapshot}" '"query":"pods","jobIndex":1,"podIndex":null,"result":"unavailable"'
  assert_contains "${snapshot}" '"query":"events","jobIndex":1,"podIndex":null,"result":"unavailable"'
  assert_contains "${snapshot}" '"kind":"jobCondition"'

  echo "ok: denied pod and event lookups stay scoped and keep the Job evidence"
}

# An unwritable artifact directory must be a no-op, not a crash, and must not
# disturb the test result.
test_unwritable_artifact_dir() {
  local case_dir status
  case_dir="$(prepare_case unwritable_artifacts 1)"
  stage_full_fixtures "${case_dir}"
  mkdir -p "${case_dir}/artifacts"
  chmod 0555 "${case_dir}/artifacts"

  status="$(run_script unwritable_artifacts)"
  chmod 0755 "${case_dir}/artifacts"
  assert_status "${status}" 1 "conformance failure with an unwritable artifact directory"
  assert_contains "${case_dir}/output.log" 'Cleanup diagnostics artifact is not writable'
  [[ ! -e "$(snapshot_for "${case_dir}")" ]] || fail "expected no snapshot file"

  echo "ok: an unwritable artifact directory is a no-op that preserves the result"
}

# A passing run must behave exactly as before: exit 0, no snapshot, no extra
# cluster calls.
test_success_parity() {
  local case_dir status
  case_dir="$(prepare_case success_parity 0)"
  stage_full_fixtures "${case_dir}"

  status="$(run_script success_parity)"
  assert_status "${status}" 0 "passing conformance run"
  assert_no_snapshot "${case_dir}" "passing run"

  echo "ok: a passing run is unchanged and collects nothing"
}

# A non-zero, non-one conformance status must be propagated unchanged too.
test_other_failure_status_parity() {
  local case_dir status
  case_dir="$(prepare_case other_failure_status 3)"
  stage_full_fixtures "${case_dir}"

  status="$(run_script other_failure_status)"
  assert_status "${status}" 3 "conformance run exiting 3"
  assert_contains "$(snapshot_for "${case_dir}")" '"kind":"jobCondition"'

  echo "ok: a non-zero status other than 1 is propagated unchanged"
}

# The MonitorTest override must still turn a MonitorTest-only failure into a
# pass, and that pass must not trigger collection either.
test_monitor_override_parity() {
  local case_dir status
  case_dir="$(prepare_case monitor_override_parity 1)"
  printf 'the run failed due to a MonitorTest failure\n' >"${case_dir}/state/tests-output"
  stage_full_fixtures "${case_dir}"

  status="$(run_script monitor_override_parity SKIP_MONITOR_TEST=true)"
  assert_status "${status}" 0 "MonitorTest-only failure with SKIP_MONITOR_TEST=true"

  assert_contains "${case_dir}/output.log" 'Overriding MonitorTest-only failure'
  assert_no_snapshot "${case_dir}" "overridden run"

  echo "ok: the SKIP_MONITOR_TEST override is preserved and collects nothing"
}

# A blocking failure is still a failure under SKIP_MONITOR_TEST, and that path
# does collect.
test_monitor_override_not_applied_to_blocking_failure() {
  local case_dir status
  case_dir="$(prepare_case monitor_override_blocking 1)"
  printf 'the run failed due to a MonitorTest failure\nBlocking test failures:\n' >"${case_dir}/state/tests-output"
  stage_full_fixtures "${case_dir}"

  status="$(run_script monitor_override_blocking SKIP_MONITOR_TEST=true)"
  assert_status "${status}" 1 "blocking failure with SKIP_MONITOR_TEST=true"
  assert_not_contains "${case_dir}/output.log" 'Overriding MonitorTest-only failure'
  assert_contains "$(snapshot_for "${case_dir}")" '"kind":"jobCondition"'

  echo "ok: a blocking failure still fails under SKIP_MONITOR_TEST and collects"
}

# Hostile field content must never leave the sanitizer. Quotes and backslashes
# cannot break the JSON, an over-long value cannot pad the artifact, and a
# malformed counter or timestamp is reported rather than copied.
test_malformed_values_are_rejected() {
  local case_dir status snapshot
  case_dir="$(prepare_case malformed_values 1)"
  {
    printf 'example-cleanup-28412|0|0|1|'
    printf 'Failed,True,Backoff"Limit\\Exceeded see https://internal.example.invalid/x,2026-02-03T04:05:06Z;\n'
  } >"${case_dir}/state/jobs"
  {
    printf 'example-cleanup-28412-first|Pending||2026-02-03T04:00:00Z|'
    printf 'container,%s,,,,0;\n' "$(printf 'A%.0s' {1..200})"
  } >"${case_dir}/state/pods"
  printf 'Pod|example-cleanup-28412-first|Warning|Failed "quoted"|many|not-a-time|2026-02-03T04:01:40Z|||\n' \
    >"${case_dir}/state/events"

  status="$(run_script malformed_values)"
  assert_status "${status}" 1 "conformance failure with hostile field content"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_not_contains "${snapshot}" 'internal.example.invalid'
  assert_not_contains "${snapshot}" 'AAAA'
  assert_not_contains "${snapshot}" "$(printf '%b' '\0134')"

  assert_contains "${snapshot}" '"reason":"other","lastTransitionTime":"2026-02-03T04:05:06Z"'
  assert_contains "${snapshot}" '"waitingReason":"other"'
  assert_contains "${snapshot}" '"reason":"other","count":-1,"firstTimestamp":"other"'

  # Well-shaped neighbors of a rejected value are still reported.
  assert_contains "${snapshot}" '"type":"Failed","status":"True"'

  echo "ok: hostile field content is rejected, bounded, and still valid JSON"
}

# A separator inside a value would otherwise shift data into a neighboring slot
# that a looser rule validates, so a record whose field count is wrong is
# counted as malformed instead of re-interpreted.
test_separator_injection_is_rejected() {
  local case_dir status snapshot
  case_dir="$(prepare_case separator_injection 1)"
  printf 'example-cleanup-28412|0|0|1|Failed,True,QuotaExceeded;PlaceholderTokenValue,2026-02-03T04:05:06Z;\n' \
    >"${case_dir}/state/jobs"
  printf 'example-cleanup-28412-first|Pending||2026-02-03T04:00:00Z|container,Image;PullBackOff,,,,0;\n' \
    >"${case_dir}/state/pods"
  printf 'Pod|example-cleanup-28412-first|Warning|Failed|to|pull|6|2026-02-03T04:00:10Z|2026-02-03T04:01:40Z|||\n' \
    >"${case_dir}/state/events"

  status="$(run_script separator_injection)"
  assert_status "${status}" 1 "conformance failure with separator injection"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_single_result_per_query "${snapshot}"
  assert_not_contains "${snapshot}" 'PlaceholderTokenValue'
  assert_not_contains "${snapshot}" 'QuotaExceeded'
  assert_line_count "${snapshot}" '"kind":"jobCondition"' 0
  assert_line_count "${snapshot}" '"kind":"container"' 0
  assert_line_count "${snapshot}" '"kind":"event"' 0
  assert_contains "${snapshot}" '"query":"jobConditions","jobIndex":1,"podIndex":null,"result":"empty","matched":0,"malformed":2'
  assert_contains "${snapshot}" '"query":"containers","jobIndex":1,"podIndex":1,"result":"empty","matched":0,"malformed":2'
  assert_contains "${snapshot}" '"query":"events","jobIndex":1,"podIndex":null,"result":"empty","matched":0,"malformed":1'

  echo "ok: records whose field count is wrong are counted, not re-interpreted"
}

# Malformed input must be counted rather than emitted, so it cannot grow the
# artifact past the bounds.
test_malformed_records_are_bounded() {
  local case_dir status snapshot index lines
  case_dir="$(prepare_case malformed_bounded 1)"
  : >"${case_dir}/state/jobs"
  for index in $(seq 1 200); do
    printf 'example-cleanup-%s|0|0|1|extra|field\n' "${index}" >>"${case_dir}/state/jobs"
  done

  status="$(run_script malformed_bounded)"
  assert_status "${status}" 1 "conformance failure with many malformed Job records"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  lines=$(wc -l <"${snapshot}")
  [[ "${lines}" -le 10 ]] || fail "expected a bounded artifact, got ${lines} lines"
  assert_contains "${snapshot}" '"query":"jobs","jobIndex":0,"podIndex":null,"result":"empty","matched":0,"malformed":200'

  echo "ok: malformed records are counted, and cannot grow the artifact"
}

# The raw-record prefilter matches anywhere in a Job record, so the name itself
# must be re-checked: an unrelated Job whose condition reason mentions cleanup
# must not be recorded or queried.
test_name_is_rechecked_after_split() {
  local case_dir status snapshot
  case_dir="$(prepare_case name_recheck 1)"
  printf 'example-controller-7|0|0|1|Failed,True,cleanupBackoff,2026-02-03T04:05:06Z;\n' \
    >"${case_dir}/state/jobs"

  status="$(run_script name_recheck)"
  assert_status "${status}" 1 "conformance failure with a non-cleanup Job mentioning cleanup"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_line_count "${snapshot}" '"kind":"job"' 0
  assert_contains "${snapshot}" '"query":"jobs","jobIndex":0,"podIndex":null,"result":"empty"'
  assert_not_contains "${case_dir}/state/oc-calls" 'get pods'

  echo "ok: the Job name is re-checked after the raw-record prefilter"
}

# The per-query bounds must hold, so a pathological cluster cannot produce an
# unbounded artifact, and a bounded query reports truncated rather than ok.
test_bounds() {
  local case_dir status snapshot index
  case_dir="$(prepare_case bounds 1)"
  : >"${case_dir}/state/jobs"
  for index in $(seq 1 9); do
    printf 'example-cleanup-%s|0|0|1|Failed,True,BackoffLimitExceeded,2026-02-03T04:05:06Z;\n' "${index}" \
      >>"${case_dir}/state/jobs"
  done
  : >"${case_dir}/state/pods"
  for index in $(seq 1 7); do
    printf 'example-cleanup-1-pod-%s|Failed||2026-02-03T04:00:00Z|container,ImagePullBackOff,,,,0;\n' "${index}" \
      >>"${case_dir}/state/pods"
  done
  : >"${case_dir}/state/events"
  for index in $(seq 1 25); do
    printf 'Pod|example-cleanup-1-pod-1|Warning|Failed|1|2026-02-03T04:00:10Z|2026-02-03T04:01:40Z|||\n' \
      >>"${case_dir}/state/events"
  done

  status="$(run_script bounds)"
  assert_status "${status}" 1 "conformance failure with many cleanup Jobs"

  snapshot="$(snapshot_for "${case_dir}")"
  assert_valid_jsonl "${snapshot}"
  assert_minimized "${snapshot}"
  assert_single_result_per_query "${snapshot}"
  assert_line_count "${snapshot}" '"kind":"job",' "${EXPECTED_MAX_JOBS}"
  assert_line_count "${snapshot}" '"kind":"pod",' $((EXPECTED_MAX_JOBS * EXPECTED_MAX_PODS))
  # Only the first Job owns the fixture's pods, so only its events are kept.
  assert_line_count "${snapshot}" '"kind":"event",' "${EXPECTED_MAX_EVENTS}"
  assert_contains "${snapshot}" "\"query\":\"jobs\",\"jobIndex\":0,\"podIndex\":null,\"result\":\"truncated\",\"matched\":${EXPECTED_MAX_JOBS},\"malformed\":0,\"limit\":${EXPECTED_MAX_JOBS}"
  assert_contains "${snapshot}" "\"query\":\"pods\",\"jobIndex\":1,\"podIndex\":null,\"result\":\"truncated\",\"matched\":${EXPECTED_MAX_PODS},\"malformed\":0,\"limit\":${EXPECTED_MAX_PODS}"
  assert_contains "${snapshot}" "\"query\":\"events\",\"jobIndex\":1,\"podIndex\":null,\"result\":\"truncated\",\"matched\":${EXPECTED_MAX_EVENTS},\"malformed\":0,\"limit\":${EXPECTED_MAX_EVENTS}"

  # A truncated query reports one result, not both truncated and ok.
  assert_not_contains "${snapshot}" '"query":"jobs","jobIndex":0,"podIndex":null,"result":"ok"'

  echo "ok: job, pod, and event bounds hold and report a single result"
}

# The step must not grow configuration knobs that could widen what a public
# artifact carries, the result must stay detached from errexit, and the ref
# must describe what the step actually does.
test_scope_is_fixed_and_documented() {
  assert_not_contains "${COMMAND_SCRIPT}" '--all-namespaces'
  assert_not_contains "${COMMAND_SCRIPT}" 'CLEANUP_DIAGNOSTICS_NAMESPACE:-'
  assert_not_contains "${COMMAND_SCRIPT}" 'CLEANUP_DIAGNOSTICS_NAME_PATTERN:-'
  assert_contains "${COMMAND_SCRIPT}" "CLEANUP_DIAGNOSTICS_NAMESPACE=\"${EXPECTED_NAMESPACE}\""
  # The collection is invoked so that errexit is suspended for its whole extent
  # and the step's exit status is the last thing the script evaluates.
  assert_contains "${COMMAND_SCRIPT}" 'collect_cleanup_diagnostics || echo'
  assert_line_count "${REF_FILE}" 'CLEANUP_DIAGNOSTICS' 0
  assert_contains "${REF_FILE}" "${EXPECTED_NAMESPACE}"
  echo "ok: the scope is fixed in the step and documented in the ref"
}

test_failure_captures_bounded_evidence
test_api_reads_are_scoped_and_shaped
test_object_names_are_omitted
test_unknown_values_become_other
test_pod_level_reason_is_recorded
test_pod_without_container_status
test_deleted_pods_report_empty
test_event_attribution_is_exact
test_modern_event_timestamps
test_legacy_job_label_selector
test_failed_pod_lookup_is_not_empty
test_empty_evidence_is_distinguished
test_denied_evidence_is_distinguished
test_partial_evidence_is_distinguished
test_unwritable_artifact_dir
test_success_parity
test_other_failure_status_parity
test_monitor_override_parity
test_monitor_override_not_applied_to_blocking_failure
test_malformed_values_are_rejected
test_separator_injection_is_rejected
test_malformed_records_are_bounded
test_name_is_rechecked_after_split
test_bounds
test_scope_is_fixed_and_documented

echo "PASS: rosa aws sts conformance cleanup diagnostics tests"
