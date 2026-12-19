#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

export KUBECONFIG=${SHARED_DIR}/kubeconfig

# Grant image pull access for openshift-tests to extract test binaries from the payload
KUBECONFIG_BAK=$KUBECONFIG
unset KUBECONFIG
oc adm policy add-role-to-group system:image-puller system:unauthenticated --namespace "${NAMESPACE}"
export KUBECONFIG=$KUBECONFIG_BAK

REGION="$(oc get -o jsonpath='{.status.platformStatus.aws.region}' infrastructure cluster)"
ZONE="$(oc get -o jsonpath='{.items[0].metadata.labels.failure-domain\.beta\.kubernetes\.io/zone}' nodes)"
export TEST_PROVIDER="{\"type\":\"aws\",\"region\":\"${REGION}\",\"zone\":\"${ZONE}\",\"multizone\":true,\"multimaster\":true}"

if [[ -n "${TEST_SKIPS:-}" ]]; then
    # Strip whitespace around \| separators injected by YAML >- folding
    TEST_SKIPS=$(echo "$TEST_SKIPS" | sed 's/ *\\|/\\|/g; s/\\| */\\|/g')
    TESTS="$(openshift-tests run --dry-run --provider "${TEST_PROVIDER}" "${TEST_SUITE}")"
    echo "${TESTS}" | grep -v "${TEST_SKIPS}" >/tmp/tests || { echo 'Error: all tests were filtered out by TEST_SKIPS regex:'; echo "$TEST_SKIPS"; exit 1; }
    echo "Tests to be skipped:"
    echo "${TESTS}" | grep "${TEST_SKIPS}" || true
    TEST_ARGS="${TEST_ARGS:-} --file /tmp/tests"

    # Warn about individual skip patterns that match nothing.
    # Assumes \| is only used as a top-level OR (true for all known usages at the time of writing).
    echo "${TEST_SKIPS}" | sed 's/\\|/\n/g' | while IFS= read -r pattern; do
        [[ -z "${pattern}" ]] && continue
        echo "${TESTS}" | grep "${pattern}" > /dev/null 2>&1 ||
            echo "Warning: TEST_SKIPS pattern matched 0 tests (test renamed/removed or regex invalid): ${pattern}"
    done
fi

set +e
set -x
openshift-tests run "${TEST_SUITE}" ${TEST_ARGS:-} \
    --provider "${TEST_PROVIDER}" \
    -o "${ARTIFACT_DIR}/e2e.log" \
    --junit-dir "${ARTIFACT_DIR}/junit" 2>&1 | tee /tmp/openshift-tests.log

exit_code=${PIPESTATUS[0]}
set +x
set -e

if [[ "${SKIP_MONITOR_TEST:-}" == "true" ]] && [[ ${exit_code} -ne 0 ]]; then
    if grep -q 'failed due to a MonitorTest failure' /tmp/openshift-tests.log && \
       ! grep -q 'Blocking test failures:' /tmp/openshift-tests.log; then
        echo "Overriding MonitorTest-only failure (SKIP_MONITOR_TEST=true, no blocking test failures)"
        exit_code=0
    fi
fi


# Best-effort cleanup-Job diagnostics, collected only on the failure path.
#
# The post phase deprovisions the cluster, so evidence that is not recorded here
# is unrecoverable. osd-gather-extra copies the Hive logs and the operator
# inventory, which leaves the cleanup Job's own status conditions and the state
# of the pod that failed first unrecorded. This fills exactly that gap, for the
# one namespace where the gap was observed.
#
# The artifact is publicly browsable, so it carries no object names and no
# free text: every value is either one of the documented API values for its
# field, an RFC 3339 timestamp, or a small integer. Object names are replaced
# by indexes that are only meaningful inside this snapshot.
#
# Nothing below changes the test result. The collection runs detached from
# errexit, starts only after ${exit_code} is final, and never reassigns it.
# It needs no access beyond the namespaced reads below on the kubeconfig the
# step already uses, and it is not written when the step is killed by its own
# timeout, because only the failure path reaches this point.
#
# The only external commands used are oc and mkdir; everything else is a bash
# builtin, so the step image needs nothing it does not already provide.
CLEANUP_DIAGNOSTICS_NAMESPACE="openshift-ocm-agent-operator"
CLEANUP_DIAGNOSTICS_NAME_PATTERN="cleanup"
# The bounds are deliberately fixed rather than configurable: they are what
# keeps the artifact small and the collection short on an unhealthy cluster.
# Records that cannot be parsed are counted, not emitted, so malformed input
# cannot grow the artifact either. --request-timeout bounds one request, so a
# wall-clock budget bounds the collection as a whole.
CLEANUP_DIAGNOSTICS_MAX_JOBS=5
CLEANUP_DIAGNOSTICS_MAX_PODS=4
CLEANUP_DIAGNOSTICS_MAX_EVENTS=20
CLEANUP_DIAGNOSTICS_REQUEST_TIMEOUT=30s
CLEANUP_DIAGNOSTICS_BUDGET_SECONDS=120
CLEANUP_DIAGNOSTICS_DEADLINE=0
CLEANUP_DIAGNOSTICS_FILE="${ARTIFACT_DIR}/cleanup-diagnostics/cleanup-diagnostics.jsonl"
CLEANUP_DIAGNOSTICS_OTHER="other"

# A value is reported only when it is one of the documented values for its
# field; anything else becomes "other". An allowlist, rather than a character
# pattern, is what keeps an arbitrary controller-supplied string out of a public
# artifact: a reason is free-form in the API, so a pattern that merely looks
# like an identifier would still pass a token or a host name through verbatim.
CLEANUP_DIAGNOSTICS_CONDITION_TYPES=" Complete Failed Suspended FailureTarget SuccessCriteriaMet "
CLEANUP_DIAGNOSTICS_CONDITION_STATUSES=" True False Unknown "
CLEANUP_DIAGNOSTICS_CONDITION_REASONS=" BackoffLimitExceeded CompletionsReached DeadlineExceeded FailedIndexes JobResumed JobSuspended MaxFailedIndexesExceeded PodFailurePolicy SuccessPolicy "
CLEANUP_DIAGNOSTICS_POD_PHASES=" Pending Running Succeeded Failed Unknown "
CLEANUP_DIAGNOSTICS_POD_REASONS=" DeadlineExceeded Evicted NodeAffinity NodeLost Preempting Shutdown Terminated UnexpectedAdmissionError "
CLEANUP_DIAGNOSTICS_WAITING_REASONS=" ConfigPodSandboxError ContainerCreating ContainerStatusUnknown CrashLoopBackOff CreateContainerConfigError CreateContainerError CreatePodSandboxError ErrImageNeverPull ErrImagePull ImageInspectError ImagePullBackOff InvalidImageName PodInitializing PostStartHookError RegistryUnavailable RunContainerError "
CLEANUP_DIAGNOSTICS_TERMINATED_REASONS=" Completed ContainerCannotRun ContainerStatusUnknown Error OOMKilled StartError "
CLEANUP_DIAGNOSTICS_EVENT_TYPES=" Normal Warning "
CLEANUP_DIAGNOSTICS_EVENT_REASONS=" BackOff BackoffLimitExceeded Completed Created ErrImageNeverPull Evicted Failed FailedAttachVolume FailedCreate FailedCreatePodSandBox FailedDelete FailedKillPod FailedMount FailedScheduling InspectFailed Killing NetworkNotReady NodeNotReady Preempted Pulled Pulling SandboxChanged Scheduled Started SuccessfulCreate SuccessfulDelete Unhealthy "
CLEANUP_DIAGNOSTICS_INVOLVED_KINDS=" Job Pod "
CLEANUP_DIAGNOSTICS_CONTAINER_ROLES=" init container "
CLEANUP_DIAGNOSTICS_RE_TIME='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$'

# Report a known value as itself and every other value as "other". An absent
# field stays absent, so "not reported" and "not recognized" stay distinct.
sanitize_enum() {
    local value="${1:-}" allowed="$2"
    if [[ -z "${value}" || "${value}" == "null" ]]; then
        return 0
    fi
    # Single-token check first, so a value holding a space cannot span two
    # allowlist entries and be accepted as a substring of the list.
    if [[ "${value}" =~ ^[A-Za-z][A-Za-z0-9]*$ && "${allowed}" == *" ${value} "* ]]; then
        printf '%s' "${value}"
    else
        printf '%s' "${CLEANUP_DIAGNOSTICS_OTHER}"
    fi
}

# RFC 3339 UTC timestamps as serialized by the API server. Timestamps cannot be
# enumerated, but the shape admits only digits and fixed punctuation, and the
# fractional part is length-bounded so nothing arbitrary can ride along.
sanitize_timestamp() {
    local value="${1:-}"
    if [[ -z "${value}" || "${value}" == "null" ]]; then
        return 0
    fi
    if [[ "${value}" =~ ${CLEANUP_DIAGNOSTICS_RE_TIME} ]]; then
        printf '%s' "${value}"
    else
        printf '%s' "${CLEANUP_DIAGNOSTICS_OTHER}"
    fi
}

# Counters, as JSON numbers. These fields are all omitempty, so an absent one
# really is 0; an unparsable one is -1.
sanitize_count() {
    local value="${1:-}"
    if [[ -z "${value}" || "${value}" == "null" ]]; then
        printf '0'
    elif [[ "${value}" =~ ^(0|[1-9][0-9]{0,8})$ ]]; then
        printf '%s' "${value}"
    else
        printf -- '-1'
    fi
}

# ContainerStateTerminated.exitCode is not omitempty: it is absent exactly when
# the container has not terminated, which must not be reported as a clean 0.
# The range covers a process exit status and the negative values a runtime
# reports when it cannot determine one.
sanitize_exit_code() {
    local value="${1:-}"
    if [[ "${value}" =~ ^-?(0|[1-9][0-9]{0,3})$ ]]; then
        printf '%s' "${value}"
    else
        printf 'null'
    fi
}

# Echo the first argument that was actually reported. The modern event recorder
# leaves firstTimestamp, lastTimestamp, and count unset and fills eventTime and
# series instead, so each of those has a fallback.
first_reported() {
    local value
    for value in "$@"; do
        if [[ -n "${value}" && "${value}" != "null" ]]; then
            printf '%s' "${value}"
            return 0
        fi
    done
}

emit_diagnostic() {
    printf '%s\n' "$1" >>"${CLEANUP_DIAGNOSTICS_FILE}"
}

# Each query emits exactly one status record, always in this shape, so a reader
# can tell absent evidence from evidence that could not be read without having
# to reconcile several records. Records that could not be parsed are counted
# here rather than emitted individually, which also keeps malformed input from
# growing the artifact. Every argument is a step literal or an in-step counter.
emit_status() {
    local query="$1" job_index="$2" pod_index="$3" result="$4"
    local matched="${5:-0}" malformed="${6:-0}" extra="${7:-}"
    emit_diagnostic "{\"kind\":\"status\",\"query\":\"${query}\",\"jobIndex\":${job_index},\"podIndex\":${pod_index},\"result\":\"${result}\",\"matched\":${matched},\"malformed\":${malformed}${extra}}"
}

# Split a record into CLEANUP_DIAGNOSTICS_FIELDS and confirm it has exactly the
# expected number of fields. A value holding a separator would otherwise shift
# data into a neighboring slot that a different, possibly looser, rule
# validates. The appended separator makes the count exact, because read folds a
# trailing empty field.
split_fields() {
    local record="$1" expected="$2" separator="$3"
    IFS="${separator}" read -r -a CLEANUP_DIAGNOSTICS_FIELDS <<<"${record}${separator}"
    [[ "${#CLEANUP_DIAGNOSTICS_FIELDS[@]}" -eq "${expected}" ]]
}

budget_exhausted() {
    [[ "${SECONDS}" -ge "${CLEANUP_DIAGNOSTICS_DEADLINE}" ]]
}

# Record up to CLEANUP_DIAGNOSTICS_MAX_PODS pods of one cleanup Job. Pods are
# taken in the order the API returns them, which for a Job's pods is name order
# rather than creation order, so with more pods than the bound the retained set
# is a subset and not necessarily the earliest. Pod names are kept in
# CLEANUP_DIAGNOSTICS_POD_NAMES so the event pass can attribute an event to a
# pod index without the name reaching the artifact.
collect_cleanup_job_pods() {
    local job="$1" job_index="$2"
    local pod_jsonpath container_jsonpath selector pods_raw="" queried=0 denied=0
    local pod_count=0 truncated=0 malformed=0
    local container_index container_malformed
    local record pod_name phase pod_reason start_time containers container

    CLEANUP_DIAGNOSTICS_POD_NAMES=()

    # "|" separates record fields: it cannot occur in the identifiers and
    # timestamps collected here, and unlike a tab it does not make bash collapse
    # the empty fields Kubernetes leaves for absent optional values.
    container_jsonpath='{","}{.state.waiting.reason}{","}{.state.terminated.reason}{","}'
    container_jsonpath+='{.state.terminated.exitCode}{","}{.state.terminated.finishedAt}{","}{.restartCount}{";"}'
    pod_jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.phase}{"|"}{.status.reason}{"|"}{.status.startTime}{"|"}'
    pod_jsonpath+="{range .status.initContainerStatuses[*]}init${container_jsonpath}{end}"
    pod_jsonpath+="{range .status.containerStatuses[*]}container${container_jsonpath}{end}"
    pod_jsonpath+='{"\n"}{end}'

    # Kubernetes sets both the current and the legacy Job label; try each so the
    # lookup works across the cluster versions this workflow runs against.
    for selector in "batch.kubernetes.io/job-name=${job}" "job-name=${job}"; do
        if pods_raw="$(oc --request-timeout="${CLEANUP_DIAGNOSTICS_REQUEST_TIMEOUT}" get pods \
            --namespace "${CLEANUP_DIAGNOSTICS_NAMESPACE}" --selector "${selector}" \
            -o jsonpath="${pod_jsonpath}" 2>/dev/null)"; then
            queried=1
            if [[ -n "${pods_raw}" ]]; then
                break
            fi
        else
            denied=1
            pods_raw=""
        fi
    done

    # An empty answer only means "no pods" when no attempt actually failed;
    # otherwise the pods may exist and simply could not be read.
    if [[ "${queried}" -eq 0 ]] || { [[ -z "${pods_raw}" ]] && [[ "${denied}" -eq 1 ]]; }; then
        emit_status pods "${job_index}" null unavailable
        return 0
    fi

    while IFS= read -r record; do
        [[ -n "${record}" ]] || continue
        if ! split_fields "${record}" 5 '|'; then
            malformed=$((malformed + 1))
            continue
        fi
        pod_name="${CLEANUP_DIAGNOSTICS_FIELDS[0]}"
        phase="${CLEANUP_DIAGNOSTICS_FIELDS[1]}"
        pod_reason="${CLEANUP_DIAGNOSTICS_FIELDS[2]}"
        start_time="${CLEANUP_DIAGNOSTICS_FIELDS[3]}"
        containers="${CLEANUP_DIAGNOSTICS_FIELDS[4]}"
        [[ -n "${pod_name}" ]] || continue
        if [[ "${pod_count}" -ge "${CLEANUP_DIAGNOSTICS_MAX_PODS}" ]]; then
            truncated=1
            break
        fi
        pod_count=$((pod_count + 1))
        CLEANUP_DIAGNOSTICS_POD_NAMES+=("${pod_name}")
        # The pod record stands on its own: a pod that has no container status
        # yet, which is exactly the state of a cleanup pod stuck on scheduling
        # or on an image pull, must still appear in the snapshot.
        emit_diagnostic "{\"kind\":\"pod\",\"jobIndex\":${job_index},\"podIndex\":${pod_count},\"phase\":\"$(sanitize_enum "${phase}" "${CLEANUP_DIAGNOSTICS_POD_PHASES}")\",\"reason\":\"$(sanitize_enum "${pod_reason}" "${CLEANUP_DIAGNOSTICS_POD_REASONS}")\",\"startTime\":\"$(sanitize_timestamp "${start_time}")\"}"
        container_index=0
        container_malformed=0
        while IFS= read -r container; do
            [[ -n "${container}" ]] || continue
            if ! split_fields "${container}" 6 ','; then
                container_malformed=$((container_malformed + 1))
                continue
            fi
            container_index=$((container_index + 1))
            emit_diagnostic "{\"kind\":\"container\",\"jobIndex\":${job_index},\"podIndex\":${pod_count},\"containerIndex\":${container_index},\"role\":\"$(sanitize_enum "${CLEANUP_DIAGNOSTICS_FIELDS[0]}" "${CLEANUP_DIAGNOSTICS_CONTAINER_ROLES}")\",\"waitingReason\":\"$(sanitize_enum "${CLEANUP_DIAGNOSTICS_FIELDS[1]}" "${CLEANUP_DIAGNOSTICS_WAITING_REASONS}")\",\"terminatedReason\":\"$(sanitize_enum "${CLEANUP_DIAGNOSTICS_FIELDS[2]}" "${CLEANUP_DIAGNOSTICS_TERMINATED_REASONS}")\",\"exitCode\":$(sanitize_exit_code "${CLEANUP_DIAGNOSTICS_FIELDS[3]}"),\"finishedAt\":\"$(sanitize_timestamp "${CLEANUP_DIAGNOSTICS_FIELDS[4]}")\",\"restartCount\":$(sanitize_count "${CLEANUP_DIAGNOSTICS_FIELDS[5]}")}"
        done <<<"${containers//;/$'\n'}"
        if [[ "${container_index}" -eq 0 ]]; then
            emit_status containers "${job_index}" "${pod_count}" empty 0 "${container_malformed}"
        else
            emit_status containers "${job_index}" "${pod_count}" ok "${container_index}" "${container_malformed}"
        fi
    done <<<"${pods_raw}"

    if [[ "${truncated}" -eq 1 ]]; then
        emit_status pods "${job_index}" null truncated "${pod_count}" "${malformed}" ",\"limit\":${CLEANUP_DIAGNOSTICS_MAX_PODS}"
    elif [[ "${pod_count}" -eq 0 ]]; then
        # The Job is present but its pods are not: they were deleted, or never
        # created. Either way the pod state is gone and cannot be recovered.
        emit_status pods "${job_index}" null empty 0 "${malformed}"
    else
        emit_status pods "${job_index}" null ok "${pod_count}" "${malformed}"
    fi
}

# Resolve an event's involved object to a pod index recorded above, so the event
# can be attributed without its object name reaching the artifact.
pod_index_of() {
    local name="$1" index
    for ((index = 0; index < ${#CLEANUP_DIAGNOSTICS_POD_NAMES[@]}; index++)); do
        if [[ "${CLEANUP_DIAGNOSTICS_POD_NAMES[index]}" == "${name}" ]]; then
            printf '%s' "$((index + 1))"
            return 0
        fi
    done
    printf 'null'
}

# Record the bounded event stream of one cleanup Job and the pods it owns, from
# the single namespace-wide read taken before the Job loop. Only the type,
# reason, count, and timestamps are kept; event messages are free text and are
# deliberately dropped.
collect_cleanup_job_events() {
    local job="$1" job_index="$2"
    local emitted=0 truncated=0 malformed=0 owned
    local record involved_kind involved_name event_type reason occurrences
    local first_seen last_seen event_time series_count series_last

    if [[ "${CLEANUP_DIAGNOSTICS_EVENTS_STATE}" != "ok" ]]; then
        emit_status events "${job_index}" null unavailable
        return 0
    fi

    while IFS= read -r record; do
        [[ -n "${record}" ]] || continue
        # Filter on the raw record first, so an unrelated event is skipped
        # without being counted as malformed.
        case "${record}" in
        *"|${job}|"*) ;;
        *"|${job}-"*) ;;
        *) continue ;;
        esac
        if ! split_fields "${record}" 10 '|'; then
            malformed=$((malformed + 1))
            continue
        fi
        involved_kind="${CLEANUP_DIAGNOSTICS_FIELDS[0]}"
        involved_name="${CLEANUP_DIAGNOSTICS_FIELDS[1]}"
        event_type="${CLEANUP_DIAGNOSTICS_FIELDS[2]}"
        reason="${CLEANUP_DIAGNOSTICS_FIELDS[3]}"
        occurrences="${CLEANUP_DIAGNOSTICS_FIELDS[4]}"
        first_seen="${CLEANUP_DIAGNOSTICS_FIELDS[5]}"
        last_seen="${CLEANUP_DIAGNOSTICS_FIELDS[6]}"
        event_time="${CLEANUP_DIAGNOSTICS_FIELDS[7]}"
        series_count="${CLEANUP_DIAGNOSTICS_FIELDS[8]}"
        series_last="${CLEANUP_DIAGNOSTICS_FIELDS[9]}"

        # Prefer an exact match against the pods actually read, so an event
        # belonging to a different Job whose name extends this one is not
        # attributed here. Fall back to the name prefix only when no pod was
        # read, which is the case where the pods are already deleted and their
        # events are the only surviving evidence.
        owned=0
        if [[ "${involved_name}" == "${job}" ]]; then
            owned=1
        elif [[ "${#CLEANUP_DIAGNOSTICS_POD_NAMES[@]}" -gt 0 ]]; then
            [[ "$(pod_index_of "${involved_name}")" != "null" ]] && owned=1
        elif [[ "${involved_name}" == "${job}-"* ]]; then
            owned=1
        fi
        [[ "${owned}" -eq 1 ]] || continue

        if [[ "${emitted}" -ge "${CLEANUP_DIAGNOSTICS_MAX_EVENTS}" ]]; then
            truncated=1
            break
        fi
        emitted=$((emitted + 1))
        emit_diagnostic "{\"kind\":\"event\",\"jobIndex\":${job_index},\"podIndex\":$(pod_index_of "${involved_name}"),\"involvedKind\":\"$(sanitize_enum "${involved_kind}" "${CLEANUP_DIAGNOSTICS_INVOLVED_KINDS}")\",\"type\":\"$(sanitize_enum "${event_type}" "${CLEANUP_DIAGNOSTICS_EVENT_TYPES}")\",\"reason\":\"$(sanitize_enum "${reason}" "${CLEANUP_DIAGNOSTICS_EVENT_REASONS}")\",\"count\":$(sanitize_count "$(first_reported "${occurrences}" "${series_count}")"),\"firstTimestamp\":\"$(sanitize_timestamp "$(first_reported "${first_seen}" "${event_time}")")\",\"lastTimestamp\":\"$(sanitize_timestamp "$(first_reported "${last_seen}" "${series_last}" "${event_time}")")\"}"
    done <<<"${CLEANUP_DIAGNOSTICS_EVENTS_RAW}"

    if [[ "${truncated}" -eq 1 ]]; then
        emit_status events "${job_index}" null truncated "${emitted}" "${malformed}" ",\"limit\":${CLEANUP_DIAGNOSTICS_MAX_EVENTS}"
    elif [[ "${emitted}" -eq 0 ]]; then
        emit_status events "${job_index}" null empty 0 "${malformed}"
    else
        emit_status events "${job_index}" null ok "${emitted}" "${malformed}"
    fi
}

# Read the namespace's events once. Every Job then filters the same snapshot,
# so the number of API calls does not grow with the number of matching Jobs.
read_cleanup_events() {
    local events_jsonpath

    events_jsonpath='{range .items[*]}{.involvedObject.kind}{"|"}{.involvedObject.name}{"|"}{.type}{"|"}'
    events_jsonpath+='{.reason}{"|"}{.count}{"|"}{.firstTimestamp}{"|"}{.lastTimestamp}{"|"}'
    events_jsonpath+='{.eventTime}{"|"}{.series.count}{"|"}{.series.lastObservedTime}{"\n"}{end}'

    if CLEANUP_DIAGNOSTICS_EVENTS_RAW="$(oc --request-timeout="${CLEANUP_DIAGNOSTICS_REQUEST_TIMEOUT}" \
        get events --namespace "${CLEANUP_DIAGNOSTICS_NAMESPACE}" -o jsonpath="${events_jsonpath}" 2>/dev/null)"; then
        CLEANUP_DIAGNOSTICS_EVENTS_STATE="ok"
    else
        CLEANUP_DIAGNOSTICS_EVENTS_RAW=""
        CLEANUP_DIAGNOSTICS_EVENTS_STATE="unavailable"
    fi
}

collect_cleanup_diagnostics() {
    local jobs_jsonpath jobs_raw matched=0 truncated=0 malformed=0 expired=0
    local record job_name active succeeded failed conditions condition
    local condition_index condition_malformed

    if ! mkdir -p "${CLEANUP_DIAGNOSTICS_FILE%/*}" 2>/dev/null ||
        ! : >"${CLEANUP_DIAGNOSTICS_FILE}" 2>/dev/null; then
        echo "Cleanup diagnostics artifact is not writable; skipping collection"
        return 0
    fi

    CLEANUP_DIAGNOSTICS_DEADLINE=$((SECONDS + CLEANUP_DIAGNOSTICS_BUDGET_SECONDS))

    emit_diagnostic '{"kind":"note","note":"point-in-time-snapshot","detail":"objects-deleted-before-this-snapshot-cannot-be-recovered"}'
    emit_diagnostic "{\"kind\":\"scope\",\"namespace\":\"${CLEANUP_DIAGNOSTICS_NAMESPACE}\",\"namePattern\":\"${CLEANUP_DIAGNOSTICS_NAME_PATTERN}\",\"objectNames\":\"omitted-replaced-by-indexes\",\"maxJobs\":${CLEANUP_DIAGNOSTICS_MAX_JOBS},\"maxPodsPerJob\":${CLEANUP_DIAGNOSTICS_MAX_PODS},\"maxEventsPerJob\":${CLEANUP_DIAGNOSTICS_MAX_EVENTS},\"budgetSeconds\":${CLEANUP_DIAGNOSTICS_BUDGET_SECONDS}}"

    jobs_jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.active}{"|"}'
    jobs_jsonpath+='{.status.succeeded}{"|"}{.status.failed}{"|"}'
    jobs_jsonpath+='{range .status.conditions[*]}{.type}{","}{.status}{","}{.reason}{","}'
    jobs_jsonpath+='{.lastTransitionTime}{";"}{end}{"\n"}{end}'

    if ! jobs_raw="$(oc --request-timeout="${CLEANUP_DIAGNOSTICS_REQUEST_TIMEOUT}" get jobs \
        --namespace "${CLEANUP_DIAGNOSTICS_NAMESPACE}" -o jsonpath="${jobs_jsonpath}" 2>/dev/null)"; then
        emit_status jobs 0 null unavailable
        return 0
    fi

    read_cleanup_events

    while IFS= read -r record; do
        # Filter on the raw record first, so a Job outside the snapshot's scope
        # is skipped without being counted as malformed.
        case "${record}" in
        *"${CLEANUP_DIAGNOSTICS_NAME_PATTERN}"*) ;;
        *) continue ;;
        esac
        if ! split_fields "${record}" 5 '|'; then
            malformed=$((malformed + 1))
            continue
        fi
        job_name="${CLEANUP_DIAGNOSTICS_FIELDS[0]}"
        active="${CLEANUP_DIAGNOSTICS_FIELDS[1]}"
        succeeded="${CLEANUP_DIAGNOSTICS_FIELDS[2]}"
        failed="${CLEANUP_DIAGNOSTICS_FIELDS[3]}"
        conditions="${CLEANUP_DIAGNOSTICS_FIELDS[4]}"
        # The raw filter above matches anywhere in the record, including a
        # condition reason, so re-check the name itself before recording a Job.
        [[ "${job_name}" == *"${CLEANUP_DIAGNOSTICS_NAME_PATTERN}"* ]] || continue
        if [[ "${matched}" -ge "${CLEANUP_DIAGNOSTICS_MAX_JOBS}" ]]; then
            truncated=1
            break
        fi
        if budget_exhausted; then
            expired=1
            break
        fi
        matched=$((matched + 1))
        emit_diagnostic "{\"kind\":\"job\",\"jobIndex\":${matched},\"active\":$(sanitize_count "${active}"),\"succeeded\":$(sanitize_count "${succeeded}"),\"failed\":$(sanitize_count "${failed}")}"
        condition_index=0
        condition_malformed=0
        while IFS= read -r condition; do
            [[ -n "${condition}" ]] || continue
            if ! split_fields "${condition}" 4 ','; then
                condition_malformed=$((condition_malformed + 1))
                continue
            fi
            condition_index=$((condition_index + 1))
            emit_diagnostic "{\"kind\":\"jobCondition\",\"jobIndex\":${matched},\"type\":\"$(sanitize_enum "${CLEANUP_DIAGNOSTICS_FIELDS[0]}" "${CLEANUP_DIAGNOSTICS_CONDITION_TYPES}")\",\"status\":\"$(sanitize_enum "${CLEANUP_DIAGNOSTICS_FIELDS[1]}" "${CLEANUP_DIAGNOSTICS_CONDITION_STATUSES}")\",\"reason\":\"$(sanitize_enum "${CLEANUP_DIAGNOSTICS_FIELDS[2]}" "${CLEANUP_DIAGNOSTICS_CONDITION_REASONS}")\",\"lastTransitionTime\":\"$(sanitize_timestamp "${CLEANUP_DIAGNOSTICS_FIELDS[3]}")\"}"
        done <<<"${conditions//;/$'\n'}"
        if [[ "${condition_index}" -eq 0 ]]; then
            emit_status jobConditions "${matched}" null empty 0 "${condition_malformed}"
        else
            emit_status jobConditions "${matched}" null ok "${condition_index}" "${condition_malformed}"
        fi
        collect_cleanup_job_pods "${job_name}" "${matched}"
        collect_cleanup_job_events "${job_name}" "${matched}"
    done <<<"${jobs_raw}"

    if [[ "${expired}" -eq 1 ]]; then
        emit_status jobs 0 null truncated "${matched}" "${malformed}" ",\"limit\":${CLEANUP_DIAGNOSTICS_BUDGET_SECONDS}"
    elif [[ "${truncated}" -eq 1 ]]; then
        emit_status jobs 0 null truncated "${matched}" "${malformed}" ",\"limit\":${CLEANUP_DIAGNOSTICS_MAX_JOBS}"
    elif [[ "${matched}" -eq 0 ]]; then
        emit_status jobs 0 null empty 0 "${malformed}"
    else
        emit_status jobs 0 null ok "${matched}" "${malformed}"
    fi
}

if [[ ${exit_code} -ne 0 ]]; then
    echo "Collecting best-effort cleanup diagnostics into ${CLEANUP_DIAGNOSTICS_FILE}"
    collect_cleanup_diagnostics || echo "Cleanup diagnostics collection did not complete; continuing"
fi

exit ${exit_code}
