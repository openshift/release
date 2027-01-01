#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

collect_operator_logs() {
    local ns="${OPERATOR_NAMESPACE:-openshift-${OPERATOR_NAME}}"
    local kube_cmd
    if command -v oc &>/dev/null; then
        kube_cmd="oc"
    elif command -v kubectl &>/dev/null; then
        kube_cmd="kubectl"
    else
        return
    fi
    if [[ -n "${ARTIFACT_DIR:-}" ]] && ${kube_cmd} get namespace "${ns}" &>/dev/null; then
        for deploy in $(${kube_cmd} get deployment -n "${ns}" --no-headers -o custom-columns=':metadata.name' 2>/dev/null || true); do
            ${kube_cmd} logs "deployment/${deploy}" -n "${ns}" --all-containers --tail=500 \
                > "${ARTIFACT_DIR}/${deploy}-logs.txt" 2>&1 || true
        done
        ${kube_cmd} get events -n "${ns}" --sort-by='.lastTimestamp' \
            > "${ARTIFACT_DIR}/operator-namespace-events.txt" 2>&1 || true
    fi
}

# The helpers between the markers below are extracted and sourced by
# hack/tests/rosa-operator-e2e-commands_test.sh, which exercises them against a
# mocked cluster CLI. Keep them self-contained and free of side effects at
# definition time.
# BEGIN: sa-token-diagnostics helpers

# Name of the artifact written by collect_sa_token_diagnostics.
SA_TOKEN_DIAGNOSTICS_FILE="sa-token-diagnostics.txt"
# Written once per step, even though both the TERM and the EXIT trap fire on a
# timed-out job.
SA_TOKEN_DIAGNOSTICS_DONE=false
# Set when any read did not return an answer, so the artifact says so instead of
# letting a reader mistake an unknown for an observation.
SA_TOKEN_DIAGNOSTICS_INCOMPLETE=false
# A workload with more pods than this is reported as truncated rather than
# walked, so the artifact stays bounded whatever the cluster holds.
SA_TOKEN_DIAGNOSTICS_POD_LIMIT=20

# Echo the value when it is one of the allowed literals, otherwise "unknown".
# Every value in the artifact passes through this, sa_token_int or
# sa_token_name, so nothing read from the cluster is written out verbatim.
sa_token_enum() {
    local value="$1"
    shift
    local allowed
    for allowed in "$@"; do
        if [[ "${value}" == "${allowed}" ]]; then
            echo "${value}"
            return 0
        fi
    done
    echo "unknown"
}

# Echo a bounded non-negative integer, otherwise "unknown". Ten digits covers
# every field read here -- a replica count, and an expirationSeconds the API
# bounds at 1<<32 -- while still refusing anything unbounded.
sa_token_int() {
    local value="$1"
    if [[ "${value}" =~ ^[0-9]{1,10}$ ]]; then
        echo "${value}"
    else
        echo "unknown"
    fi
}

# Echo a Kubernetes object name (an RFC 1123 subdomain), otherwise "unknown".
# Names reach `oc` as arguments, so a value that is not a name -- one that
# could be read as a flag, for instance -- is refused rather than passed on.
sa_token_name() {
    local value="$1"
    if [[ ${#value} -le 253 && "${value}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ ]]; then
        echo "${value}"
    else
        echo "unknown"
    fi
}

# True when sa_token_name refused the value, so it must not be handed to `oc`.
#
# Ask it this way round rather than comparing the answer with "unknown": that
# word is both how a refusal is spelled and a perfectly legal object name, so a
# workload or namespace really called "unknown" would otherwise be turned away
# as though its name were malformed. A refusal replaces the value; an accepted
# name comes back exactly as it went in. Nothing is relaxed by this -- an
# empty, flag-like or otherwise non-conforming value is still replaced, and so
# is still refused here, the empty string included.
sa_token_name_refused() {
    [[ "$(sa_token_name "$1")" != "$1" ]]
}

# Map an optional boolean field to true, false or unset. An unset field is not
# an unknown: it means the object really does leave the default in place.
sa_token_tristate() {
    local value="$1"
    if [[ -z "${value}" ]]; then
        echo "unset"
    else
        sa_token_enum "${value}" "true" "false"
    fi
}

# Map an omitempty integer status field, where an absent value is a real zero.
sa_token_status_count() {
    local value="$1"
    if [[ -z "${value}" ]]; then
        echo "0"
    else
        sa_token_int "${value}"
    fi
}

# The literal marker sa_token_read puts in front of every jsonpath it sends.
# Text outside a jsonpath's braces is copied to the output verbatim -- the
# workload read below already relies on that for its "|" field separators -- so
# an object that was read always answers with this marker in front of it. A
# read that comes back empty is therefore an object that was not there, not a
# field that was unset. The marker is stripped again before the value is
# returned, so callers see exactly what the cluster holds.
SA_TOKEN_READ_MARKER="@"

# Read one jsonpath expression from one object, keeping apart the three answers
# the callers must not confuse:
#
#   0 -- the object was read, and its value is echoed. An empty echo is an
#        unset field on an object that exists.
#   2 -- the object is verifiably not there.
#   1 -- the read did not come back with an answer at all: forbidden, timed
#        out, or anything else. Callers record an unknown for this, never a
#        negative result.
#
# `--ignore-not-found` is what separates 2 from 1 without reading any error
# text: the CLI filters NotFound, and only NotFound, out of the result, so an
# absent named object exits 0 having printed nothing while a forbidden or
# timed-out read still exits nonzero. A CLI too old to know the flag rejects it
# and exits nonzero, which lands on 1 -- an unknown, never a false missing.
sa_token_read() {
    local kube_cmd="$1" kind="$2" name="$3" ns="$4" jsonpath="$5" out
    out=$(${kube_cmd} get "${kind}" "${name}" -n "${ns}" --request-timeout=30s \
        --ignore-not-found -o jsonpath="${SA_TOKEN_READ_MARKER}${jsonpath}" 2>/dev/null) || return 1
    if [[ -z "${out}" ]]; then
        return 2
    fi
    if [[ "${out}" != "${SA_TOKEN_READ_MARKER}"* ]]; then
        # An answer, but not to this request. Reported as no answer rather
        # than parsed for what it might have been.
        return 1
    fi
    printf '%s' "${out#"${SA_TOKEN_READ_MARKER}"}"
    return 0
}

# Echo the workload's equality label selector, or return 1 when it cannot be
# turned into one safely. The selector is the only cluster-read value that is
# sent back to the API server, so it is length-bounded and must match the
# characters of a plain `key=value,key=value` selector; anything else is
# refused and the pod records become unknown. It is never written to the
# artifact.
#
# A selector that also has matchExpressions is refused rather than narrowed to
# its matchLabels: the matchLabels alone select a superset, which would count
# pods of another workload as if they were this one's. An unknown is the right
# answer there, not a plausible wrong one. The marker the template emits for
# that case cannot be mistaken for a selector, because the pattern below
# requires the value to start with an alphanumeric.
sa_token_selector() {
    local kube_cmd="$1" name="$2" ns="$3" selector
    selector=$(${kube_cmd} get deployment "${name}" -n "${ns}" --request-timeout=30s \
        -o go-template='{{if .spec.selector.matchExpressions}}!{{end}}{{range $k, $v := .spec.selector.matchLabels}}{{$k}}={{$v}},{{end}}' 2>/dev/null) || return 1
    selector="${selector%,}"
    if [[ -z "${selector}" || ${#selector} -gt 253 ]]; then
        return 1
    fi
    if [[ ! "${selector}" =~ ^[A-Za-z0-9][-A-Za-z0-9_./=,]*$ ]]; then
        return 1
    fi
    printf '%s' "${selector}"
}

# Record how the selected workload is wired for ServiceAccount token
# authentication, and how many of its pods are ready.
#
# When an operator's e2e suite fails while the operator cannot authenticate to
# the API server, the artifacts say which assertion failed but nothing about
# whether the workload was even given a token to authenticate with. The three
# facts that separate "the token was never projected" from "the token was
# projected and rejected" -- the pod template's and the ServiceAccount's
# automountServiceAccountToken, the projected ServiceAccount token volumes, and
# how many pods are ready -- are all namespace-local metadata, and none of them
# reaches the artifacts today.
#
# This is a metadata snapshot, not an authentication test. It records how the
# workload is configured; it does not attempt a request as the ServiceAccount,
# and it cannot say whether a token that was projected is accepted. Finding out
# why the API server rejected a request means reading audit events, which is an
# authorized operator follow-up and deliberately not collected here.
#
# Scope, deliberately narrow:
#   - opt-in: nothing is read or written unless COLLECT_SA_TOKEN_DIAGNOSTICS is
#     "true" and SA_TOKEN_DIAGNOSTICS_DEPLOYMENT names the workload;
#   - failure-only: nothing is written when the step is on its way to success;
#   - read-only: `get` on the Deployment, its ServiceAccount and its pods in the
#     operator namespace, with the step's existing access. No impersonation, no
#     exec, no Secret or token-file read, no write of any kind;
#   - bounded: a fixed set of keys whose values are a closed vocabulary or a
#     bounded integer. Nothing read from the cluster is written out verbatim:
#     no object dumps, no names, no identifiers, no message or reason strings.
#     The one name in the artifact is the workload this step was configured to
#     describe, which the public ci-operator config already carries;
#   - every record that was not observed is written as "unknown", so a forbidden,
#     unavailable or ambiguous read is never mistaken for a negative result.
#
# It cannot change the outcome of the step: it runs from the exit trap, after
# the test result is decided, and every failure inside it is swallowed.
collect_sa_token_diagnostics() {
    local rc="$1"
    local signal="${2:-}"
    local ns="${OPERATOR_NAMESPACE:-openshift-${OPERATOR_NAME:-}}"
    local workload="${SA_TOKEN_DIAGNOSTICS_DEPLOYMENT:-}"
    local kube_cmd out status reason read_status
    local workload_name="unknown" workload_found="unknown"
    local sa_name="" sa_usable=false sa_kind="unknown" sa_found="unknown"
    local workload_automount="unknown" sa_automount="unknown" effective_automount="unknown"
    local template_token_sources="unknown"
    local desired_replicas="unknown" status_replicas="unknown" ready_replicas="unknown"
    local available_replicas="unknown" unavailable_replicas="unknown"
    local pods_observed="unknown" pods_truncated="unknown"
    local pods_ready="unknown" pods_not_ready="unknown" pods_ready_unknown="unknown"
    local pods_with_token="unknown" pods_without_token="unknown"
    local pods_automount_true="unknown" pods_automount_false="unknown" pods_automount_unset="unknown"
    local pod_token_expiration="unknown"
    # Every field of the workload read lands in one of these read_* temporaries
    # and is only copied into a record above once the answer has identified
    # itself as the workload that was asked for. Keeping the two sets apart is
    # what lets an unverified answer leave every record it would have filled at
    # "unknown", and the naming is what makes that visible: nothing the read
    # produces is a record variable, so no raw cluster value can reach the
    # artifact without passing a validator on the way.
    local read_name="" read_sa_name="" read_automount="" read_desired=""
    local read_status_replicas="" read_ready_replicas=""
    local read_available_replicas="" read_unavailable_replicas=""
    local read_expirations=""
    local selector pods_raw pod_line ready automount expirations exp exp_first
    local exp_values="" exp_invalid=false exp_count=0 line_count=0

    [[ "${COLLECT_SA_TOKEN_DIAGNOSTICS:-}" == "true" ]] || return 0
    [[ "${SA_TOKEN_DIAGNOSTICS_DONE}" == "false" ]] || return 0
    # Failure-only. A step on its way to success produces no artifact at all; a
    # termination counts as a failure because the outcome is already lost.
    [[ "${rc}" != "0" || "${signal}" == "terminated" ]] || return 0
    [[ -n "${ARTIFACT_DIR:-}" ]] || return 0
    SA_TOKEN_DIAGNOSTICS_DONE=true
    SA_TOKEN_DIAGNOSTICS_INCOMPLETE=false

    if command -v oc &>/dev/null; then
        kube_cmd="oc"
    elif command -v kubectl &>/dev/null; then
        kube_cmd="kubectl"
    else
        kube_cmd=""
    fi

    workload_name=$(sa_token_name "${workload}")
    if [[ -z "${kube_cmd}" ]]; then
        reason="cli_unavailable"
    elif sa_token_name_refused "${workload}"; then
        reason="workload_not_selected"
    # The namespace reaches `oc` as a bare argument here, so it is validated
    # first and the same way: a value that is not an object name could
    # otherwise be read as a flag and change what the command does.
    elif sa_token_name_refused "${ns}"; then
        reason="namespace_unavailable"
    elif ! ${kube_cmd} get namespace "${ns}" --request-timeout=30s &>/dev/null; then
        reason="namespace_unavailable"
    else
        reason="ok"
    fi

    if [[ "${reason}" == "ok" ]]; then
        # One read for the whole workload. Nine reads of the same object would
        # each carry their own 30s timeout, and this runs on the way out of a
        # step that may already be out of time.
        read_status=0
        out=$(sa_token_read "${kube_cmd}" deployment "${workload}" "${ns}" \
            '{.metadata.name}|{.spec.template.spec.serviceAccountName}|{.spec.template.spec.automountServiceAccountToken}|{.spec.replicas}|{.status.replicas}|{.status.readyReplicas}|{.status.availableReplicas}|{.status.unavailableReplicas}|{.spec.template.spec.volumes[*].projected.sources[*].serviceAccountToken.expirationSeconds}') || read_status=$?
        case "${read_status}" in
            0)
                workload_found="true"
                ;;
            2)
                # The API server answered that the workload is not there,
                # which is an observation and worth reporting as one.
                workload_found="false"
                reason="workload_not_found"
                ;;
            *)
                # Forbidden, timed out, or otherwise unanswered. A workload
                # the step could not read is not a workload that is missing,
                # and calling it missing would send the reader of a failed
                # job after a deployment that is very likely running.
                workload_found="unknown"
                reason="workload_read_failed"
                # The non-ok reason already settles the status below; this
                # keeps the flag true to its name if that ladder ever changes.
                SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
                ;;
        esac
    fi

    if [[ "${workload_found}" == "true" ]]; then
        IFS='|' read -r read_name read_sa_name read_automount read_desired \
            read_status_replicas read_ready_replicas read_available_replicas \
            read_unavailable_replicas read_expirations <<< "${out}"

        if [[ "${read_name}" != "${workload_name}" ]]; then
            # The object answered to a name other than the one asked for, or
            # to no name at all. Either way the fields beside it describe
            # whatever did answer, not the selected workload, so none of them
            # is recorded and none of the reads that follow from them is made.
            workload_found="unknown"
            SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
        fi
    fi

    # Only an answer that identified itself as the selected workload gets to
    # describe it. Everything in here either records one of that answer's
    # fields or is derived from one, so an unverified answer leaves the lot at
    # "unknown" rather than contributing a plausible-looking guess -- an
    # inferred "default" ServiceAccount, a zero ready_replicas, an "unset"
    # automount -- that reads exactly like an observation.
    if [[ "${workload_found}" == "true" ]]; then
        # An empty serviceAccountName is the namespace's "default" account. The
        # name itself is cluster-read, so it is used to address the account and
        # never written out; only whether it is the default is recorded.
        sa_name="${read_sa_name:-default}"
        if sa_token_name_refused "${sa_name}"; then
            # Read, but not a name this step will hand to `oc`.
            SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
        elif [[ "${sa_name}" == "default" ]]; then
            sa_usable=true
            sa_kind="default"
        else
            sa_usable=true
            sa_kind="named"
        fi

        workload_automount=$(sa_token_tristate "${read_automount}")
        # Unlike the status counters, an absent spec.replicas is not a zero; it
        # defaults to one. Report it as unknown rather than guess.
        desired_replicas=$(sa_token_int "${read_desired}")
        status_replicas=$(sa_token_status_count "${read_status_replicas}")
        ready_replicas=$(sa_token_status_count "${read_ready_replicas}")
        available_replicas=$(sa_token_status_count "${read_available_replicas}")
        unavailable_replicas=$(sa_token_status_count "${read_unavailable_replicas}")

        # Every projected ServiceAccount token source carries an
        # expirationSeconds, so counting the values counts the sources without
        # reading a path, an audience or any other string into the artifact.
        template_token_sources=0
        for exp in ${read_expirations}; do
            if [[ "$(sa_token_int "${exp}")" != "unknown" ]]; then
                template_token_sources=$((template_token_sources + 1))
            else
                template_token_sources="unknown"
                SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
                break
            fi
        done
    fi

    if [[ "${sa_usable}" == "true" ]]; then
        read_status=0
        out=$(sa_token_read "${kube_cmd}" serviceaccount "${sa_name}" "${ns}" \
            '{.automountServiceAccountToken}') || read_status=$?
        case "${read_status}" in
            0)
                sa_found="true"
                sa_automount=$(sa_token_tristate "${out}")
                ;;
            2)
                # The account the workload asks for is not there. That is an
                # observation, but its automount setting still is not one:
                # there is no object to hold a value, unset or otherwise, so
                # it stays unknown and the artifact is marked incomplete.
                sa_found="false"
                SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
                ;;
            *)
                # A ServiceAccount the step may not read is not a missing one,
                # so this stays unknown rather than claiming the account is
                # absent.
                sa_found="unknown"
                SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
                ;;
        esac
    fi

    # The pod template's setting wins over the ServiceAccount's, and both unset
    # leaves the Kubernetes default of true.
    case "${workload_automount}:${sa_automount}" in
        true:*)      effective_automount="true" ;;
        false:*)     effective_automount="false" ;;
        unset:true)  effective_automount="true" ;;
        unset:false) effective_automount="false" ;;
        unset:unset) effective_automount="true" ;;
        *)           effective_automount="unknown" ;;
    esac

    # Pods, not the template: on OpenShift the API token volume is injected at
    # admission, so a workload whose template declares no projected token can
    # still run pods that have one. Reading the pods is what tells them apart.
    if [[ "${workload_found}" == "true" ]]; then
        if selector=$(sa_token_selector "${kube_cmd}" "${workload}" "${ns}"); then
            if pods_raw=$(${kube_cmd} get pods -n "${ns}" --selector "${selector}" --request-timeout=30s \
                -o jsonpath='{range .items[*]}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"|"}{.spec.automountServiceAccountToken}{"|"}{.spec.volumes[*].projected.sources[*].serviceAccountToken.expirationSeconds}{"\n"}{end}' 2>/dev/null); then
                pods_observed=0
                pods_truncated="false"
                pods_ready=0
                pods_not_ready=0
                pods_ready_unknown=0
                pods_with_token=0
                pods_without_token=0
                pods_automount_true=0
                pods_automount_false=0
                pods_automount_unset=0
                # Filter on the raw line, not on the parsed fields: a pod with
                # no Ready condition, no automount setting and no projected
                # token is all-empty fields but a real pod, and dropping it
                # would undercount exactly the pods this artifact exists for.
                # Only the trailing newline of the response is skipped.
                while IFS= read -r pod_line; do
                    [[ -n "${pod_line}" ]] || continue
                    IFS='|' read -r ready automount expirations <<< "${pod_line}"
                    line_count=$((line_count + 1))
                    if [[ ${line_count} -gt ${SA_TOKEN_DIAGNOSTICS_POD_LIMIT} ]]; then
                        pods_truncated="true"
                        break
                    fi
                    pods_observed=$((pods_observed + 1))
                    case "${ready}" in
                        True)  pods_ready=$((pods_ready + 1)) ;;
                        False) pods_not_ready=$((pods_not_ready + 1)) ;;
                        *)     pods_ready_unknown=$((pods_ready_unknown + 1)) ;;
                    esac
                    case "${automount}" in
                        true)  pods_automount_true=$((pods_automount_true + 1)) ;;
                        false) pods_automount_false=$((pods_automount_false + 1)) ;;
                        "")    pods_automount_unset=$((pods_automount_unset + 1)) ;;
                        # Counted nowhere rather than guessed at, so the three
                        # counters never add up to more than they observed.
                        *)     SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true ;;
                    esac
                    if [[ -z "${expirations}" ]]; then
                        pods_without_token=$((pods_without_token + 1))
                    else
                        pods_with_token=$((pods_with_token + 1))
                    fi
                    for exp in ${expirations}; do
                        if [[ "$(sa_token_int "${exp}")" != "unknown" ]]; then
                            case " ${exp_values} " in
                                *" ${exp} "*) ;;
                                *) exp_values="${exp_values}${exp} " ;;
                            esac
                        else
                            exp_invalid=true
                        fi
                    done
                done <<< "${pods_raw}"
                if [[ "${exp_invalid}" == "true" ]]; then
                    pod_token_expiration="unknown"
                    SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
                else
                    exp_count=0
                    exp_first=""
                    for exp in ${exp_values}; do
                        exp_count=$((exp_count + 1))
                        [[ -n "${exp_first}" ]] || exp_first="${exp}"
                    done
                    case "${exp_count}" in
                        0) pod_token_expiration="none" ;;
                        1) pod_token_expiration=$(sa_token_int "${exp_first}") ;;
                        *) pod_token_expiration="mixed" ;;
                    esac
                fi
                if [[ "${pods_truncated}" == "true" ]]; then
                    SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
                fi
            else
                SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
            fi
        else
            SA_TOKEN_DIAGNOSTICS_INCOMPLETE=true
        fi
    fi

    if [[ "${reason}" != "ok" ]]; then
        status="unavailable"
    elif [[ "${SA_TOKEN_DIAGNOSTICS_INCOMPLETE}" == "true" ]]; then
        status="incomplete"
    else
        status="collected"
    fi

    {
        echo "# rosa-operator-e2e ServiceAccount token diagnostics"
        echo "#"
        echo "# A metadata snapshot of how the selected workload is wired for"
        echo "# ServiceAccount token authentication, taken from the exit trap of a"
        echo "# failed step, before the cleanup steps run. It is NOT an"
        echo "# authentication test: no request was made as the ServiceAccount, and"
        echo "# a projected token recorded here may still be rejected. Why the API"
        echo "# server rejected a request is an authorized operator follow-up in the"
        echo "# cluster's audit log, not something this step collects."
        echo "#"
        echo "# Every value below is a closed vocabulary term or a bounded"
        echo "# integer. Nothing read from the cluster is reproduced verbatim;"
        echo "# workload_name is the name this step was configured with."
        echo "# \"unknown\" means the fact was not observed -- forbidden, unavailable"
        echo "# or ambiguous -- and never that the answer is negative. A \"false\" for"
        echo "# workload_found or service_account_found is the other way round: the"
        echo "# API server answered that the object is not there. workload_name is"
        echo "# exempt from the convention: it is a name, and a workload may really"
        echo "# be called \"unknown\", so read it together with status and reason"
        echo "# rather than on its own."
        echo "schema=1"
        echo "status=${status}"
        echo "reason=${reason}"
        echo "workload_kind=deployment"
        echo "workload_name=${workload_name}"
        echo "workload_found=${workload_found}"
        echo "service_account=${sa_kind}"
        echo "service_account_found=${sa_found}"
        echo "workload_automount_service_account_token=${workload_automount}"
        echo "service_account_automount_service_account_token=${sa_automount}"
        echo "effective_automount_service_account_token=${effective_automount}"
        echo "workload_template_projected_service_account_token_sources=${template_token_sources}"
        echo "desired_replicas=${desired_replicas}"
        echo "status_replicas=${status_replicas}"
        echo "ready_replicas=${ready_replicas}"
        echo "available_replicas=${available_replicas}"
        echo "unavailable_replicas=${unavailable_replicas}"
        echo "pods_observed=${pods_observed}"
        echo "pods_truncated=${pods_truncated}"
        echo "pods_ready=${pods_ready}"
        echo "pods_not_ready=${pods_not_ready}"
        echo "pods_ready_unknown=${pods_ready_unknown}"
        echo "pods_with_projected_service_account_token=${pods_with_token}"
        echo "pods_without_projected_service_account_token=${pods_without_token}"
        echo "pods_automount_service_account_token_true=${pods_automount_true}"
        echo "pods_automount_service_account_token_false=${pods_automount_false}"
        echo "pods_automount_service_account_token_unset=${pods_automount_unset}"
        echo "pod_projected_service_account_token_expiration_seconds=${pod_token_expiration}"
    } > "${ARTIFACT_DIR}/${SA_TOKEN_DIAGNOSTICS_FILE}" 2>/dev/null || true
}

# END: sa-token-diagnostics helpers

handle_exit() {
    local rc="$1"
    local signal="${2:-}"
    collect_operator_logs
    CHILDREN=$(jobs -p)
    # Each `|| true` keeps a child that has already exited -- which `jobs -p`
    # still lists, and which makes `kill` fail -- from ending the trap early
    # under errexit, which would both skip the collection below and overwrite
    # the step's exit status.
    # `kill` and `wait` are guarded independently rather than chained with
    # `&&`, so the signal's status never decides whether the wait runs. Under
    # this script's bash the chained form was already safe: the builtin
    # reports success whenever at least one signal was sent, so a mix of an
    # already-exited child and a live one still reached the wait. That is a
    # property of the builtin rather than of the ordering -- util-linux
    # `kill(1)` returns 64 for the same mix while still signalling the live
    # child, and chained under that one the wait would be skipped and these
    # reads would start while the child was shutting down. Guarding separately
    # keeps the ordering from resting on which `kill` is in play.
    if test -n "${CHILDREN}"; then
        kill ${CHILDREN} || true
        wait || true
    fi
    # Last: the port-forward child is reaped before this runs, so a cluster
    # that has stopped answering cannot leave it running while these reads
    # wait out their timeouts on an already terminated step.
    collect_sa_token_diagnostics "${rc}" "${signal}" || true
}

trap 'handle_exit "$?"' EXIT
trap 'handle_exit "$?" terminated' TERM

log(){
    echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

# Detect available CLI tool for cluster operations.
# collect_operator_logs() handles detection internally; this is for the rest of the script.
if command -v oc &>/dev/null; then
    KUBE="oc"
elif command -v kubectl &>/dev/null; then
    KUBE="kubectl"
else
    log "ERROR: Neither oc nor kubectl found"
    exit 1
fi

if [[ -z "${OPERATOR_NAME:-}" ]]; then
    log "ERROR: OPERATOR_NAME is required"
    exit 1
fi

# Get cluster access: prefer shared kubeconfig from provision step,
# fall back to backplane for persistent clusters
if [[ -n "${SHARED_DIR:-}" && -f "${SHARED_DIR}/kubeconfig" ]]; then
    log "Using kubeconfig from provision step"
    export KUBECONFIG="${SHARED_DIR}/kubeconfig"
elif [[ -n "${OPERATOR_E2E_CLUSTER_ID:-}" ]]; then
    # Log into OCM for backplane access
    SSO_CLIENT_ID=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-id" 2>/dev/null || true)
    SSO_CLIENT_SECRET=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-secret" 2>/dev/null || true)
    OCM_TOKEN=$(cat "${CLUSTER_PROFILE_DIR}/ocm-token" 2>/dev/null || true)

    if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
        log "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
        ocm login --url "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
    elif [[ -n "${OCM_TOKEN}" ]]; then
        log "Logging into ${OCM_LOGIN_ENV} with offline token"
        ocm login --url "${OCM_LOGIN_ENV}" --token "${OCM_TOKEN}"
    else
        log "ERROR: No OCM credentials found in cluster profile"
        exit 1
    fi

    log "Getting kubeconfig for cluster ${OPERATOR_E2E_CLUSTER_ID} via backplane"
    ocm backplane login "${OPERATOR_E2E_CLUSTER_ID}"
else
    log "ERROR: No cluster access method available (no SHARED_DIR/kubeconfig or OPERATOR_E2E_CLUSTER_ID)"
    exit 1
fi

# Verify cluster access
if command -v oc &>/dev/null; then
    oc whoami
    log "Connected to cluster: $(oc whoami --show-server)"
else
    log "oc not available, skipping cluster verification (e2e binary uses kubeconfig directly)"
fi

# Wait for the operator resource to exist before proceeding.
# When a Hive SyncSet applies late, the resource may not be present yet.
DEPLOY_NS="${OPERATOR_NAMESPACE:-openshift-${OPERATOR_NAME}}"
DEPLOY_NAME="${OPERATOR_DEPLOYMENT_NAME:-${OPERATOR_NAME}}"
DEPLOY_KIND="${OPERATOR_RESOURCE_KIND:-deployment}"
DEPLOY_WAIT="${OPERATOR_DEPLOY_WAIT_SECONDS:-120}"
log "Waiting up to ${DEPLOY_WAIT}s for ${DEPLOY_KIND}/${DEPLOY_NAME} in ${DEPLOY_NS}"
DEPLOY_DEADLINE=$(( $(date +%s) + DEPLOY_WAIT ))
DEPLOY_FOUND=false
while [[ $(date +%s) -lt ${DEPLOY_DEADLINE} ]]; do
    if ${KUBE} get "${DEPLOY_KIND}" "${DEPLOY_NAME}" -n "${DEPLOY_NS}" &>/dev/null; then
        DEPLOY_FOUND=true
        break
    fi
    sleep 5
done
if [[ "${DEPLOY_FOUND}" != "true" ]]; then
    log "ERROR: ${DEPLOY_KIND} ${DEPLOY_NAME} not found in ${DEPLOY_NS} after ${DEPLOY_WAIT}s"
    log "Diagnostic: resources in ${DEPLOY_NS}:"
    ${KUBE} get all -n "${DEPLOY_NS}" 2>&1 || true
    log "Diagnostic: events in ${DEPLOY_NS}:"
    ${KUBE} get events -n "${DEPLOY_NS}" --sort-by='.lastTimestamp' 2>&1 || true
    exit 1
fi
log "${DEPLOY_KIND} ${DEPLOY_NAME} found in ${DEPLOY_NS}"

# Set up port-forward if requested (e.g. for services like ocm-agent that
# need a local endpoint for e2e tests to reach the in-cluster service).
if [[ -n "${PORT_FORWARD_SVC:-}" ]]; then
    PF_NS="${PORT_FORWARD_SVC%%/*}"
    PF_SVC_PORT="${PORT_FORWARD_SVC#*/}"
    PF_SVC="${PF_SVC_PORT%%:*}"
    PF_PORT="${PF_SVC_PORT#*:}"
    # Wait for the service to exist before attempting port-forward.
    # After cleanup, PKO may still be re-deploying the service.
    log "Waiting up to 120s for service ${PF_SVC} to appear in ${PF_NS}"
    SVC_DEADLINE=$(( $(date +%s) + 120 ))
    SVC_FOUND=false
    while [[ $(date +%s) -lt ${SVC_DEADLINE} ]]; do
        if ${KUBE} get svc "${PF_SVC}" -n "${PF_NS}" &>/dev/null; then
            SVC_FOUND=true
            break
        fi
        sleep 5
    done
    if [[ "${SVC_FOUND}" != "true" ]]; then
        log "ERROR: Service ${PF_SVC} not found in ${PF_NS} after 120s"
        log "Diagnostic: resources in ${PF_NS}:"
        ${KUBE} get all -n "${PF_NS}" 2>&1 || true
        log "Diagnostic: OcmAgent resources:"
        ${KUBE} get ocmagents -A 2>&1 || true
        exit 1
    fi
    log "Service ${PF_SVC} found in ${PF_NS}"
    log "Starting ${KUBE} port-forward svc/${PF_SVC} ${PF_PORT}:${PF_PORT} -n ${PF_NS}"
    ${KUBE} port-forward "svc/${PF_SVC}" "${PF_PORT}:${PF_PORT}" -n "${PF_NS}" &
    PF_PID=$!
    sleep 3
    if ! kill -0 "${PF_PID}" 2>/dev/null; then
        log "ERROR: port-forward failed to start"
        exit 1
    fi
    log "Port-forward running on localhost:${PF_PORT} (PID ${PF_PID})"
fi

# Disable the boilerplate runner's hardcoded JUnit path (/test-run-results/)
# which fails with permission denied. Our --ginkgo.junit-report flag handles JUnit output.
export DISABLE_JUNIT_REPORT=true

# Run the operator e2e tests
JUNIT_REPORT="${ARTIFACT_DIR}/junit-${OPERATOR_NAME}-e2e.xml"
GINKGO_ARGS=("--ginkgo.junit-report=${JUNIT_REPORT}" "--ginkgo.v")

if [[ -n "${GINKGO_LABEL_FILTER:-}" ]]; then
    GINKGO_ARGS+=("--ginkgo.label-filter=${GINKGO_LABEL_FILTER}")
fi

if [[ -n "${GINKGO_FOCUS:-}" ]]; then
    GINKGO_ARGS+=("--ginkgo.focus=${GINKGO_FOCUS}")
fi

# Export the cluster ID so operator e2e tests can identify the target cluster
if [[ -f "${SHARED_DIR}/cluster-id" ]]; then
    export OCM_CLUSTER_ID
    OCM_CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
    log "OCM_CLUSTER_ID set to ${OCM_CLUSTER_ID}"
fi

# Export OCM credentials so operator e2e tests can interact with OCM API
if [[ -f "${CLUSTER_PROFILE_DIR}/sso-client-id" ]]; then
    export OCM_CLIENT_ID
    OCM_CLIENT_ID=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-id")
    log "OCM_CLIENT_ID set from cluster profile"
fi
if [[ -f "${CLUSTER_PROFILE_DIR}/sso-client-secret" ]]; then
    export OCM_CLIENT_SECRET
    OCM_CLIENT_SECRET=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-secret")
    log "OCM_CLIENT_SECRET set from cluster profile"
fi

log "Running ${OPERATOR_NAME} e2e tests..."
/usr/local/bin/e2e.test "${GINKGO_ARGS[@]}" || {
    log "Tests failed. JUnit report at ${JUNIT_REPORT}"
    exit 1
}

log "Tests passed. JUnit report at ${JUNIT_REPORT}"
