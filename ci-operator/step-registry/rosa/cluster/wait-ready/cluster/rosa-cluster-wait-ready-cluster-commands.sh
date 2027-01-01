#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM


HOSTED_CP=${HOSTED_CP:-false}
BYO_OIDC=${BYO_OIDC:-false}
ENABLE_BYOVPC=${ENABLE_BYOVPC:-false}
ENABLE_SHARED_VPC=${ENABLE_SHARED_VPC:-"no"}
CLUSTER_TIMEOUT=${CLUSTER_TIMEOUT}
STALL_TIMEOUT=${STALL_TIMEOUT:-3600}
PROVISIONER_LAUNCH_TIMEOUT=${PROVISIONER_LAUNCH_TIMEOUT:-900}
OCM_RECONCILIATION_TIMEOUT=${OCM_RECONCILIATION_TIMEOUT:-600}
if [[ ! "${PROVISIONER_LAUNCH_TIMEOUT}" =~ ^[0-9]+$ ]]; then
  log "ERROR: PROVISIONER_LAUNCH_TIMEOUT must be a non-negative integer, got '${PROVISIONER_LAUNCH_TIMEOUT}'. Using default 900."
  PROVISIONER_LAUNCH_TIMEOUT=900
fi
if [[ ! "${OCM_RECONCILIATION_TIMEOUT}" =~ ^[0-9]+$ ]]; then
  echo "ERROR: OCM_RECONCILIATION_TIMEOUT must be a non-negative integer, got '${OCM_RECONCILIATION_TIMEOUT}'. Using default 600." >&2
  OCM_RECONCILIATION_TIMEOUT=600
fi
CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")

capture_classic_resources() {
    if [[ "${HOSTED_CP}" == "true" ]]; then
        return
    fi

    local live_resources
    local account_claim
    live_resources=$(mktemp)

    if ! timeout 30 ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/resources/live" \
        > "${live_resources}" 2>/dev/null; then
        log "Unable to retrieve live Classic cluster resources"
        rm -f "${live_resources}"
        return
    fi

    jq '.resources.cluster_deployment' "${live_resources}" \
        > "${ARTIFACT_DIR}/cluster-deployment.json" 2>/dev/null || true

    # The live-resource API returns each resource as a JSON-encoded string. Keep only
    # the AccountClaim fields needed for diagnosing AAO reconciliation. In particular,
    # do not publish role ARNs, external IDs, legal entity data, or secret references
    # in CI artifacts.
    account_claim=$(jq -r '.resources.aws_account_claim // empty' "${live_resources}" 2>/dev/null || true)
    if [[ -n "${account_claim}" ]]; then
        if jq '{
            apiVersion: .apiVersion,
            kind: .kind,
            metadata: {
                name: .metadata.name,
                namespace: .metadata.namespace,
                creationTimestamp: .metadata.creationTimestamp,
                generation: .metadata.generation
            },
            spec: {
                accountLink: .spec.accountLink,
                byoc: .spec.byoc,
                manualSTSMode: .spec.manualSTSMode,
                aws: .spec.aws
            },
            status: .status
        }' <<< "${account_claim}" > "${ARTIFACT_DIR}/aws-account-claim.json" 2>/dev/null; then
            log "Saved sanitized AWS AccountClaim to ${ARTIFACT_DIR}/aws-account-claim.json"
        else
            log "Unable to parse the AWS AccountClaim returned by the live-resource API"
            rm -f "${ARTIFACT_DIR}/aws-account-claim.json"
        fi
    else
        log "AWS AccountClaim is not available in the live Classic cluster resources"
    fi

    rm -f "${live_resources}"
}

capture_diagnostics_on_crash() {
    log "UNEXPECTED EXIT: Capturing diagnostics before crash..."
    timeout 30 rosa describe cluster -c "${CLUSTER_ID}" -o json > "${ARTIFACT_DIR}/cluster-description.json" 2>&1 || true
    timeout 60 rosa logs install -c "${CLUSTER_ID}" > "${ARTIFACT_DIR}/.install.log" 2>&1 || true
    capture_classic_resources || true
    log "Diagnostics captured to ${ARTIFACT_DIR}/"
}
trap 'capture_diagnostics_on_crash' ERR

log(){
    echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m"
}

retry_cmd() {
    local max_retries="${1:-3}"
    local delay="${2:-10}"
    shift 2 || shift $#
    local attempt=1
    local rc=0
    local retry_out
    retry_out=$(mktemp)
    trap 'rm -f "${retry_out}"' RETURN
    while (( attempt <= max_retries )); do
        rc=0
        "$@" > "${retry_out}" && { cat "${retry_out}"; return 0; } || rc=$?
        if (( attempt == max_retries )); then
            log "Command failed after ${max_retries} attempts: $*" >&2
            return ${rc}
        fi
        log "Attempt ${attempt}/${max_retries} failed (exit ${rc}), retrying in ${delay}s..." >&2
        sleep "${delay}"
        delay=$(( delay * 2 ))
        attempt=$(( attempt + 1 ))
    done
    return ${rc}
}

# DNS error evidence
#
# An install log reaches the artifacts only once this step gives up or hits its crash
# trap, and that copy may no longer report a DNS error seen earlier in the wait. The
# first such error is therefore recorded when it is seen, from install-log output this
# step is already reading, and recorded once.
#
# Only the allowlisted facts below are published: when this step read the error, which
# poll read it, the cluster state at the time, which pattern matched and how many lines
# matched. No log text, host name, address, cluster identifier or credential is copied
# into the artifact. Everything here is bounded and best effort: it adds only local text
# matching to a poll it was already doing, ignores its own failures, and leaves the
# readiness criteria, fail-fast behaviour, timeouts and exit status untouched.
DNS_ERROR_PATTERN="no such host|dial tcp: lookup"
dns_first_error_saved="no"
# Set to "yes" once an install log this step fetched has matched the pattern above. It is
# kept in memory for the rest of the step so that the failure path can still tell that a
# DNS error was seen, because the install log published at exit is a later copy that may
# no longer report one.
#
# It is settled independently of the summary artifact below. That artifact is written at
# most once and its write is best effort, so neither a missing artifact directory, nor a
# failed write, nor a summary already written for an earlier poll may decide whether a
# later poll's evidence is remembered.
#
# Only the log text the step actually received counts. The client's own error output is
# excluded: a client that cannot reach the management API reports a DNS failure of its
# own, which says nothing about the cluster being waited on.
dns_error_seen_while_waiting="no"

# Set the latch from ${1}, which must be only the log content a fetch returned. Every
# install log the wait loop reads goes through here, so that evidence is kept wherever
# in the loop the step happened to read it. The two reads outside the loop, in the crash
# trap and on the failure path, are not latched: the first runs where the failure path
# never does, and the second is already one of the sources that path checks directly.
note_dns_error_in_fetched_log() {
    local fetched_log="${1:-}"

    [[ "${dns_error_seen_while_waiting}" == "no" && -n "${fetched_log}" ]] || return 0
    grep -qE "${DNS_ERROR_PATTERN}" <<< "${fetched_log}" || return 0
    dns_error_seen_while_waiting="yes"
    return 0
}

# ${1} is everything the install-log health check captured, including the client's error
# output, and is what the summary has always been written from. ${4} is only the log
# content a fetch returned, and is what the latch is set from.
record_first_dns_error() {
    local fetch_output="${1:-}" cluster_state="${2:-unknown}" poll="${3:-0}" fetched_log="${4:-}"
    local matched category

    note_dns_error_in_fetched_log "${fetched_log}"

    # From here the summary keeps the source, the guards and the write-once behaviour it
    # has always had.
    [[ "${dns_first_error_saved}" == "no" ]] || return 0
    [[ -n "${fetch_output}" && -n "${ARTIFACT_DIR:-}" && -d "${ARTIFACT_DIR}" ]] || return 0

    matched=$(grep -cE "${DNS_ERROR_PATTERN}" <<< "${fetch_output}" || true)
    [[ "${matched}" =~ ^[0-9]+$ ]] || return 0
    (( matched > 0 )) || return 0

    # One category per matching pattern, chosen from a fixed set; never the log text.
    if grep -qE "no such host" <<< "${fetch_output}"; then
        category="name-not-resolved"
    else
        category="lookup-failed"
    fi

    {
        echo "=== First DNS error observed while waiting for the cluster ==="
        echo "observed-at:    $(date -u '+%Y-%m-%dT%H:%M:%SZ') (UTC, clock of this CI step pod)"
        echo "observed-by:    rosa-cluster-wait-ready-cluster, install-log read while waiting"
        echo "poll:           ${poll}"
        echo "cluster-state:  ${cluster_state}"
        echo "error-category: ${category}"
        echo "matching-lines: ${matched}"
        echo ""
        echo "Recorded when the error was first seen, because the install log published later"
        echo "may no longer show it. These fields are the whole record: the matching log text"
        echo "is deliberately not copied here, and neither is any host name, address or"
        echo "identifier. The times are when this step read the log, not when the events in it"
        echo "occurred."
    } > "${ARTIFACT_DIR}/dns-first-error.txt" 2>/dev/null || return 0
    dns_first_error_saved="yes"
    log "First DNS-related error seen in install-log output; summary saved to ${ARTIFACT_DIR}/dns-first-error.txt"
    return 0
}

# Read the install log, for any caller in the wait loop that needs it. Each call makes
# a fresh fetch; a poll that also runs the provisioner-launch check below still reads
# the log twice, exactly as it did before.
#
# retry_cmd returns the log only from an attempt that succeeded, while every attempt's
# error output reaches this caller. Keeping the two apart lets the DNS latch read only
# the fetched log:
#   install_log_merged  - everything captured, which is what the checks in the wait loop
#                         have always read. It holds the same lines as a single merged
#                         capture, in a different order: retry_cmd buffers the log and
#                         releases it only once the command has finished, so a single
#                         capture put the error output first, and this one puts it last
#                         and adds a leading empty line when the fetch returned no log
#                         at all. Those checks all match line by line, so neither
#                         difference affects them.
#   install_log_fetched - only the log content an attempt returned, so it is empty
#                         unless a fetch succeeded.
#
# If the scratch file cannot be opened the whole fetch would not run and those checks
# would silently lose their input, so fall back to the single merged capture and leave
# the latch without input for this read.
fetch_install_log() {
    install_log_fetched=""
    if : > "${install_log_stderr}" 2>/dev/null; then
        install_log_fetched=$(retry_cmd 3 10 timeout 60 rosa logs install -c "${CLUSTER_ID}" \
            2>"${install_log_stderr}") || true
        install_log_merged=$(printf '%s\n%s' "${install_log_fetched}" \
            "$(cat "${install_log_stderr}" 2>/dev/null)")
    else
        log "Unable to use the scratch file for install-log error output; reading both together."
        install_log_merged=$(retry_cmd 3 10 timeout 60 rosa logs install -c "${CLUSTER_ID}" 2>&1 || true)
    fi
    return 0
}

# Resolve ${1} from this CI step pod and report one allowlisted outcome. The lookup is
# bounded and best effort; its output and its stderr are read only to classify it and
# are never published.
dns_probe_outcome() {
    local host="${1:-}" status=0

    [[ -n "${host}" ]] || { echo "skipped-no-hostname"; return 0; }
    [[ "${host}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "${host}" == *.* ]] \
        || { echo "skipped-invalid-hostname"; return 0; }
    command -v dig >/dev/null 2>&1 || { echo "skipped-no-resolver-tool"; return 0; }

    local answer
    answer=$(timeout 10 dig +time=2 +tries=1 +short "${host}" 2>/dev/null) || status=$?
    if (( status == 124 )); then
        echo "lookup-timed-out"
    elif (( status != 0 )); then
        echo "lookup-failed"
    elif [[ -n "${answer}" ]]; then
        echo "resolved"
    else
        echo "not-resolved"
    fi
    return 0
}

# OCM state reconciliation stall evidence
#
# When the wait below ends on the Classic OCM-state-reconciliation stall, the failure
# path already publishes a final readiness snapshot (cluster-description.json) and, best
# effort, the live Classic resources (cluster-deployment.json). Reading those two
# snapshots side by side against what the step itself observed is the first thing a
# triager does by hand, and the second snapshot is best effort, so what was available at
# the time is worth recording once, in the run.
#
# This summary is diagnostic only. It adds no API call, no credential and no
# controller-event lookup: every input is either an artifact this step has already
# written or a value it already held. It infers no root cause, and it changes nothing
# about the wait: the readiness criteria, the timeouts, the retries, the cleanup, the
# other artifacts and the exit status are all untouched, and none of it runs for HCP
# clusters.
#
# Only allowlisted, bounded values are published: fixed categories, booleans, integer
# seconds, timestamps this step validated against a fixed format, and condition types
# taken from the allowlist below. No raw message, reason, identifier, host name, URL or
# other free text from either snapshot is copied into the artifact.

# Cluster states published verbatim. Anything else is reported as "other", so a new or
# unexpected state cannot put arbitrary text into the artifact.
OCM_STATE_ALLOWLIST="error hibernating installing pending powering_down ready resuming uninstalling unknown validating waiting"

# Hive ClusterDeployment condition types published by the summary, in this order. These
# are the install-lifecycle conditions. A condition whose type is not listed here is
# counted and never named.
HIVE_LIFECYCLE_CONDITIONS="ClusterInstallCompleted ClusterInstallFailed ClusterInstallRequirementsMet ClusterInstallStopped DNSNotReady Hibernating InstallImagesNotResolved InstallLaunchError ProvisionFailed ProvisionStopped Provisioned RequirementsMet Unreachable"

# The largest snapshot this summary will parse. A Kubernetes object cannot approach this
# size, so the limit only stops an unexpected answer from turning the summary into an
# unbounded amount of parsing and temporary disk on a step that has already failed.
JSON_SNAPSHOT_MAX_BYTES=4194304

# Timestamps are published only in this exact form, so a value that is not one is
# reported as malformed rather than copied. The fractional part is capped because a
# matching value is published verbatim and an uncapped one would be unbounded in length.
RFC3339_UTC_PATTERN='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$'

# Render ${1}, seconds since the epoch, as a UTC timestamp, or report why there is none.
epoch_to_utc() {
    local epoch="${1:-0}"
    if [[ "${epoch}" =~ ^[0-9]+$ ]] && (( epoch > 0 )); then
        date -u -d "@${epoch}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "unavailable"
    else
        echo "unavailable"
    fi
    return 0
}

# Report ${1} as an allowlisted cluster state, or as the category explaining why it is
# not one. The value itself is echoed only when the allowlist matched it.
classify_ocm_state() {
    local state="${1:-}" allowed
    case "${state}" in
        ""|"<absent>") echo "absent"; return 0 ;;
        "<malformed>") echo "malformed"; return 0 ;;
    esac
    for allowed in ${OCM_STATE_ALLOWLIST}; do
        [[ "${state}" == "${allowed}" ]] || continue
        echo "${state}"
        return 0
    done
    echo "other"
    return 0
}

# Map a Hive condition reason to one of a fixed set of categories. The reason is read
# only to pick a category and is never published, because reasons are controller text
# and may carry names or other detail this artifact must not repeat.
hive_reason_category() {
    local reason="${1:-}" lower
    case "${reason}" in
        ""|"<absent>") echo "absent"; return 0 ;;
        "<malformed>") echo "malformed"; return 0 ;;
    esac
    lower=$(printf '%s' "${reason}" | tr '[:upper:]' '[:lower:]' 2>/dev/null) || lower=""
    # Ordered so that a negative form is categorised before the positive word it
    # contains: "DNSNotReady" is not-ready, not succeeded.
    case "${lower}" in
        *notready*|*notfound*|*notresolved*|*unreachable*|*unresolved*|*missing*|*unsupported*) echo "not-ready" ;;
        *fail*|*error*|*denied*|*invalid*|*unauthorized*) echo "failure" ;;
        *timeout*|*timedout*|*exceeded*) echo "timeout" ;;
        *stopped*|*paused*|*aborted*|*cancel*) echo "halted" ;;
        *complete*|*success*|*succeeded*|*provisioned*|*ready*|*met*|*resolved*) echo "succeeded" ;;
        *progress*|*launch*|*pending*|*waiting*|*initializ*|*running*|*creating*|*installing*) echo "in-progress" ;;
        *) echo "other" ;;
    esac
    return 0
}

# Report ${1} as a condition status, which Kubernetes defines as one of three values.
classify_condition_status() {
    case "${1:-}" in
        "True"|"False"|"Unknown") echo "${1}" ;;
        ""|"<absent>") echo "absent" ;;
        "<malformed>") echo "malformed" ;;
        *) echo "other" ;;
    esac
    return 0
}

# Echo ${1} only if it is a timestamp in the one published form, and otherwise say why
# it was not published.
classify_timestamp() {
    local value="${1:-}"
    case "${value}" in
        ""|"<absent>") echo "absent"; return 0 ;;
        "<malformed>") echo "malformed"; return 0 ;;
    esac
    [[ "${value}" =~ ${RFC3339_UTC_PATTERN} ]] && { echo "${value}"; return 0; }
    echo "malformed"
    return 0
}

# Recover a JSON object from the snapshot file ${1} and write it to ${2}, printing an
# availability category and the form the snapshot was in, separated by a space:
#   available   - an object was recovered; the form is "object" or "json-encoded-string"
#   unavailable - no snapshot file exists, so the capture did not get as far as writing
#                 one
#   empty       - a file exists but holds nothing, so the capture ran and the command or
#                 the filter that wrote it produced no output
#   too-large   - the file is bigger than this summary will parse
#   absent      - the snapshot holds JSON null, so the source answered without this
#                 resource
#   malformed   - the snapshot is not JSON, or is JSON that is neither an object nor a
#                 JSON-encoded object
#   read-error  - the snapshot parsed, but this pod could not take a copy of it, so the
#                 failure is here and says nothing about the data
# The form is "n/a" whenever no object was recovered.
#
# The categories above are kept apart because they lead a reader to different places:
# "unavailable" and "empty" point at the capture, "absent" at the source, "malformed" at
# what the source sent, and "too-large" and "read-error" at this step.
#
# When ${3} is "allow-encoded" a JSON string is accepted and decoded, because the
# live-resource API returns each resource either as an object or as a JSON-encoded
# string and a snapshot of it can be in either form. Nothing else is accepted in either
# mode, and the recovered object is only ever read through jq below.
read_json_snapshot() {
    local snapshot="${1}" out="${2}" mode="${3:-strict}" kind size

    [[ -e "${snapshot}" ]] || { echo "unavailable n/a"; return 0; }
    [[ -s "${snapshot}" ]] || { echo "empty n/a"; return 0; }
    size=$(wc -c < "${snapshot}" 2>/dev/null) || size=""
    [[ "${size}" =~ ^[0-9]+$ ]] || { echo "read-error n/a"; return 0; }
    (( size <= JSON_SNAPSHOT_MAX_BYTES )) || { echo "too-large n/a"; return 0; }

    kind=$(jq -r 'type' "${snapshot}" 2>/dev/null) || kind="invalid"
    case "${kind}" in
        object)
            if jq '.' "${snapshot}" > "${out}" 2>/dev/null; then
                echo "available object"
            else
                # The type above was read from this same file, so the file is JSON and a
                # failure to copy it is a failure here, not bad input.
                echo "read-error n/a"
            fi
            ;;
        "null")
            echo "absent n/a"
            ;;
        string)
            if [[ "${mode}" != "allow-encoded" ]]; then
                echo "malformed n/a"
            elif jq -e 'fromjson | objects' "${snapshot}" > "${out}" 2>/dev/null; then
                echo "available json-encoded-string"
            else
                echo "malformed n/a"
            fi
            ;;
        *)
            echo "malformed n/a"
            ;;
    esac
    return 0
}

# Read the string field ${2} of the JSON object in ${1}, for a caller that classifies it
# before publishing anything. Prints the raw value, or "<absent>" when the field is not
# set, or "<malformed>" when it is set to something other than a string.
json_string_field() {
    jq -r --arg f "${2}" '
        if has($f) | not then "<absent>"
        elif .[$f] == null then "<absent>"
        elif (.[$f] | type) == "string" then .[$f]
        else "<malformed>" end' "${1}" 2>/dev/null || echo "<malformed>"
    return 0
}

# Report the boolean at jq path ${2} in the JSON object in ${1} as "true" or "false", or
# as the category explaining why there is no boolean there. A field that exists with a
# non-boolean value is reported as not-a-boolean rather than coerced, so a type change
# in the source cannot be read here as a readiness answer.
json_bool_field() {
    local file="${1}" path="${2}" kind
    kind=$(jq -r "${path} | type" "${file}" 2>/dev/null) || { echo "malformed"; return 0; }
    case "${kind}" in
        boolean) jq -r "${path}" "${file}" 2>/dev/null || echo "malformed" ;;
        "null") echo "absent" ;;
        "") echo "malformed" ;;
        *) echo "not-a-boolean" ;;
    esac
    return 0
}

# Report whether the string at jq path ${2} in ${1} has a value, without publishing it.
# Used for identifiers, which this artifact may never repeat.
json_string_presence() {
    local file="${1}" path="${2}" kind
    kind=$(jq -r "${path} | type" "${file}" 2>/dev/null) || { echo "malformed"; return 0; }
    case "${kind}" in
        string)
            if [[ -n "$(jq -r "${path}" "${file}" 2>/dev/null)" ]]; then
                echo "present"
            else
                echo "empty"
            fi
            ;;
        "null") echo "absent" ;;
        "") echo "malformed" ;;
        *) echo "malformed" ;;
    esac
    return 0
}

# Read field ${3} of the condition of type ${2} in the ClusterDeployment object ${1}.
# Prints the raw value for the caller to classify, "<absent>" when the condition or the
# field is not there, or "<malformed>" when the field is not a string. A conditions list
# that is not a list, or entries that are not objects, yield no match and so read as
# absent.
#
# When the snapshot holds more than one condition of the same type, which is not valid
# but is cheap to survive, the first one that carries any of the three fields read here
# is used. Picking the first match outright would let an empty duplicate hide a real
# condition, and every field is selected the same way so they all come from one entry.
hive_condition_field() {
    jq -r --arg t "${2}" --arg f "${3}" '
        [ .status.conditions | arrays | .[] | select((type == "object") and (.type == $t)) ] as $matched
        | ( first($matched[] | select(
              (has("status") and (.status != null))
              or (has("reason") and (.reason != null))
              or (has("lastTransitionTime") and (.lastTransitionTime != null))))
            // $matched[0] ) as $entry
        | if $entry == null then "<absent>"
          elif ($entry | has($f) | not) then "<absent>"
          elif ($entry[$f] == null) then "<absent>"
          elif (($entry[$f] | type) == "string") then $entry[$f]
          else "<malformed>" end' "${1}" 2>/dev/null || echo "<malformed>"
    return 0
}

# Report the shape of .status.conditions in the ClusterDeployment object ${1}: whether
# there is a list to read at all.
hive_conditions_status() {
    local kind
    kind=$(jq -r '.status | if type != "object" then "no-status" elif has("conditions") | not then "absent" elif .conditions == null then "absent" else (.conditions | type) end' "${1}" 2>/dev/null) || kind="invalid"
    case "${kind}" in
        array) echo "available" ;;
        absent|no-status) echo "absent" ;;
        *) echo "malformed" ;;
    esac
    return 0
}

# Record the evidence summary for the Classic OCM state reconciliation stall.
#
# Everything it reads was captured by the failure path above: the final readiness
# snapshot in ${1} and, when the live-resource capture produced one, the Hive
# ClusterDeployment snapshot in ${2}. Neither is re-fetched here and neither is required:
# a snapshot that is missing, empty, or not in a form this can read is reported as such.
# ${3} is where the summary is written, and ${4} to ${8} are what the wait loop observed:
# the epoch second at which installer completion was first seen, the reconciliation
# timeout, the seconds elapsed at detection, the poll that detected it and the cluster
# state it saw. Like record_first_dns_error above, every input is a parameter.
#
# Best effort, like every other capture on the failure path. It returns 0 whatever
# happens so that a summary that cannot be written cannot change the step's outcome.
record_ocm_state_stall_evidence() {
    local description_snapshot="${1}" hive_snapshot="${2}" target="${3}"
    local completion_epoch="${4:-0}" timeout_seconds="${5:-unavailable}"
    local elapsed_seconds="${6:-unavailable}" poll="${7:-unavailable}"
    local observed_state="${8:-}"
    local description_obj hive_obj description_status description_form
    local hive_status hive_form
    local conditions_status conditions_total conditions_shown conditions_other
    local published_types matched_entries
    local condition_lines condition_type raw_status raw_reason raw_transition
    local transition latest_transition latest_epoch latest_epoch_set transition_epoch
    local staleness

    # Only the shapes this function guarantees are published, so the three numbers the
    # caller passes are checked here like every other field.
    [[ "${completion_epoch}" =~ ^[0-9]+$ ]] || completion_epoch=0
    [[ "${timeout_seconds}" =~ ^[0-9]+$ ]] || timeout_seconds="unavailable"
    [[ "${elapsed_seconds}" =~ ^-?[0-9]+$ ]] || elapsed_seconds="unavailable"
    [[ "${poll}" =~ ^[0-9]+$ ]] || poll="unavailable"

    description_obj=$(mktemp) || return 0
    hive_obj=$(mktemp) || { rm -f "${description_obj}"; return 0; }

    read -r description_status description_form \
        <<< "$(read_json_snapshot "${description_snapshot}" "${description_obj}" "strict")" || true
    # The Hive snapshot comes from the live-resource API, which returns a resource either
    # as an object or as a JSON-encoded string, so both are accepted here.
    read -r hive_status hive_form \
        <<< "$(read_json_snapshot "${hive_snapshot}" "${hive_obj}" "allow-encoded")" || true

    conditions_status="n/a"
    conditions_total=0
    conditions_shown=0
    conditions_other=0
    published_types=""
    condition_lines=""
    latest_transition="absent"
    latest_epoch=0
    latest_epoch_set="no"
    if [[ "${hive_status}" == "available" ]]; then
        conditions_status=$(hive_conditions_status "${hive_obj}")
    fi
    if [[ "${conditions_status}" == "available" ]]; then
        conditions_total=$(jq -r '[ .status.conditions | arrays | .[] ] | length' "${hive_obj}" 2>/dev/null) || conditions_total=0
        [[ "${conditions_total}" =~ ^[0-9]+$ ]] || conditions_total=0
        # The allowlist is walked, not the snapshot, so the number of published entries
        # and the names in them are fixed by this script.
        for condition_type in ${HIVE_LIFECYCLE_CONDITIONS}; do
            raw_status=$(hive_condition_field "${hive_obj}" "${condition_type}" "status")
            raw_reason=$(hive_condition_field "${hive_obj}" "${condition_type}" "reason")
            raw_transition=$(hive_condition_field "${hive_obj}" "${condition_type}" "lastTransitionTime")
            # A condition is published when it has any of the three fields; one that is
            # absent in all three carries nothing to report.
            if [[ "${raw_status}" == "<absent>" && "${raw_reason}" == "<absent>" \
                && "${raw_transition}" == "<absent>" ]]; then
                continue
            fi
            conditions_shown=$(( conditions_shown + 1 ))
            published_types+="${condition_type} "
            transition=$(classify_timestamp "${raw_transition}")
            condition_lines+="  - type:            ${condition_type}"$'\n'
            condition_lines+="    status:          $(classify_condition_status "${raw_status}")"$'\n'
            condition_lines+="    reason-category: $(hive_reason_category "${raw_reason}")"$'\n'
            condition_lines+="    last-transition: ${transition}"$'\n'
            if [[ "${transition}" != "absent" && "${transition}" != "malformed" ]]; then
                # Only a value the pattern above accepted reaches date, and a time before
                # 1970 is negative, so the comparison must allow a leading sign.
                transition_epoch=$(date -u -d "${transition}" '+%s' 2>/dev/null) || transition_epoch=""
                if [[ "${transition_epoch}" =~ ^-?[0-9]+$ ]]; then
                    if [[ "${latest_epoch_set}" == "no" ]] || (( transition_epoch > latest_epoch )); then
                        latest_epoch=${transition_epoch}
                        latest_transition="${transition}"
                        latest_epoch_set="yes"
                    fi
                fi
            fi
        done
        # How many entries the summary does not name: those of a type outside the
        # allowlist, those that are not objects, and any duplicate of a type it did
        # publish, since only one entry per type is shown. Counted in one pass over the
        # types that were published, never by subtracting the number of blocks above.
        matched_entries=$(jq -r --arg types "${published_types}" '
            ($types | split(" ") | map(select(length > 0))) as $published
            | [ .status.conditions | arrays | .[]
                | select((type == "object")
                    and ((.type | type) == "string")
                    and (.type as $t | $published | index($t) != null)) ]
            | length' "${hive_obj}" 2>/dev/null) || matched_entries=""
        if [[ "${matched_entries}" =~ ^[0-9]+$ ]] && (( matched_entries <= conditions_total )); then
            conditions_other=$(( conditions_total - matched_entries ))
        else
            conditions_other="unavailable"
        fi
    fi

    # Whether the newest published transition is older than the installer completion this
    # step first observed. It is reported as an observation about two snapshots, not as a
    # finding: the two timestamps come from different clocks, so a small difference is not
    # evidence of anything.
    staleness="indeterminate"
    if [[ "${latest_epoch_set}" == "yes" ]] && [[ "${completion_epoch}" =~ ^[0-9]+$ ]] \
        && (( completion_epoch > 0 )); then
        if (( latest_epoch < completion_epoch )); then
            staleness="older-than-observed-installer-completion"
        else
            staleness="at-or-after-observed-installer-completion"
        fi
    fi

    if {
        echo "=== OCM state reconciliation stall: readiness and lifecycle evidence ==="
        echo "captured-at:   $(date -u '+%Y-%m-%dT%H:%M:%SZ') (UTC, clock of this CI step pod)"
        echo "captured-by:   rosa-cluster-wait-ready-cluster, Classic OCM state reconciliation stall"
        echo "cluster-type:  classic (this summary is not produced for HCP clusters)"
        echo ""
        echo "--- What this step observed while waiting ---"
        echo "installer-completion-first-observed-at: $(epoch_to_utc "${completion_epoch}") (UTC, clock of this CI step pod)"
        echo "reconciliation-timeout-seconds:         ${timeout_seconds}"
        echo "reconciliation-elapsed-seconds:         ${elapsed_seconds}"
        echo "poll:                                   ${poll}"
        echo "ocm-state-at-detection:                 $(classify_ocm_state "${observed_state}")"
        echo ""
        echo "--- Final readiness snapshot (cluster-description.json, published beside this file) ---"
        echo "snapshot:          ${description_status}"
        echo "snapshot-form:     ${description_form}"
        if [[ "${description_status}" == "available" ]]; then
            echo "ocm-state:         $(classify_ocm_state "$(json_string_field "${description_obj}" "state")")"
            echo "infra-id:          $(json_string_presence "${description_obj}" ".infra_id") (value not published here)"
            echo "status-dns-ready:  $(json_bool_field "${description_obj}" ".status.dns_ready")"
            echo "status-oidc-ready: $(json_bool_field "${description_obj}" ".status.oidc_ready")"
        fi
        echo ""
        echo "--- Hive ClusterDeployment snapshot (cluster-deployment.json, best effort) ---"
        echo "snapshot:                       ${hive_status}"
        echo "snapshot-form:                  ${hive_form}"
        if [[ "${hive_status}" == "available" ]]; then
            echo "spec-installed:                 $(json_bool_field "${hive_obj}" ".spec.installed")"
            echo "conditions:                     ${conditions_status}"
            if [[ "${conditions_status}" == "available" ]]; then
                echo "conditions-in-snapshot:         ${conditions_total}"
                echo "conditions-published:           ${conditions_shown}"
                echo "conditions-not-published:       ${conditions_other} (entries of an unlisted type, entries that are not objects, and duplicates of a published type; none of their types is named)"
                if (( conditions_shown > 0 )); then
                    echo "allowlisted-conditions:"
                    printf '%s' "${condition_lines}"
                fi
                echo "latest-published-transition:    ${latest_transition}"
                echo "latest-transition-vs-observed-installer-completion: ${staleness}"
            fi
        fi
        echo ""
        echo "--- How to read the categories ---"
        echo "A snapshot is 'available' when an object could be read from it, 'unavailable'"
        echo "when the capture wrote no file at all, 'empty' when it wrote one that holds"
        echo "nothing, 'absent' when the source answered without the resource, 'malformed'"
        echo "when what the source sent is not an object this can read, and 'too-large' or"
        echo "'read-error' when this step, not the data, is why it was not read. A field is"
        echo "'absent' when the object does not set it, 'malformed'"
        echo "or 'not-a-boolean' when it is set to a value of the wrong kind, and otherwise it"
        echo "is reported as its own value for booleans, as an allowlisted cluster state or"
        echo "condition status, as 'present'/'empty' for an identifier whose value is not"
        echo "published, as a category for a condition reason, and verbatim for a timestamp"
        echo "that matched the one published format."
        echo ""
        echo "--- Scope and limits ---"
        echo "- Diagnostic only. This summary changed nothing about the wait: the readiness"
        echo "  criteria, the timeouts, the retries, the cleanup, the other artifacts and the"
        echo "  exit status are exactly what they would have been without it."
        echo "- It added no API call and no credential. Every value above comes from an"
        echo "  artifact this step had already written or from what the step itself observed."
        echo "- No controller events were collected. This step has no access to the Hive"
        echo "  management cluster, and none was added for this summary, so nothing here shows"
        echo "  what the controllers were doing."
        echo "- No root cause is stated or implied. These are the observations that were"
        echo "  available when the step gave up, and the Hive snapshot in particular is best"
        echo "  effort and may be older than the installer completion reported above."
        echo "- The two 'clock of this CI step pod' times are when this step observed"
        echo "  something, not when it happened. Condition transition times come from the"
        echo "  cluster's own snapshot and are on a different clock."
        echo "=== End of OCM state reconciliation stall evidence ==="
    } > "${target}" 2>/dev/null; then
        log "OCM state reconciliation stall evidence saved to ${target}"
    else
        log "Unable to save the OCM state reconciliation stall evidence to ${target}"
        rm -f "${target}" 2>/dev/null || true
    fi

    rm -f "${description_obj}" "${hive_obj}" 2>/dev/null || true
    return 0
}

# Record Cluster Configurations
cluster_config_file="${SHARED_DIR}/cluster-config"
function record_cluster() {
  if [ $# -eq 2 ]; then
    location="."
    key=$1
    value=$2
  else
    location=".$1"
    key=$2
    value=$3
  fi

  payload=$(cat $cluster_config_file)
  if [[ "$value" == "true" ]] || [[ "$value" == "false" ]]; then
    echo $payload | jq "$location += {\"$key\":$value}" > $cluster_config_file
  else
    echo $payload | jq "$location += {\"$key\":\"$value\"}" > $cluster_config_file
  fi
}

# Configure aws
CLOUD_PROVIDER_REGION=${LEASED_RESOURCE}
if [[ "$HOSTED_CP" == "true" ]] && [[ ! -z "$REGION" ]]; then
  CLOUD_PROVIDER_REGION="${REGION}"
fi

AWSCRED="${CLUSTER_PROFILE_DIR}/.awscred"
if [[ -f "${AWSCRED}" ]]; then
  export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
  export AWS_DEFAULT_REGION="${CLOUD_PROVIDER_REGION}"
else
  echo "Did not find compatible cloud provider cluster_profile"
  exit 1
fi

read_profile_file() {
  local file="${1}"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

# Log in
SSO_CLIENT_ID=$(read_profile_file "sso-client-id")
SSO_CLIENT_SECRET=$(read_profile_file "sso-client-secret")
ROSA_TOKEN=$(read_profile_file "ocm-token")
if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
  rosa login --env "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
elif [[ -n "${ROSA_TOKEN}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with offline token"
  rosa login --env "${OCM_LOGIN_ENV}" --token "${ROSA_TOKEN}"
else
  echo "Cannot login! You need to securely supply SSO credentials or an ocm-token!"
  exit 1
fi
AWS_ACCOUNT_ID=$(rosa whoami --output json | jq -r '."AWS Account ID"')
AWS_ACCOUNT_ID_MASK=$(echo "${AWS_ACCOUNT_ID:0:4}***")

# Get shared_vpc mask
if [[ ${ENABLE_SHARED_VPC} == "yes" ]]; then
  if [[ ! -e "${CLUSTER_PROFILE_DIR}/.awscred_shared_account" ]]; then
    echo "Error: Shared VPC is enabled, but not find .awscred_shared_account, exit now"
    exit 1
  fi
  export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred_shared_account"

  SHARED_VPC_AWS_ACCOUNT_ID=$(aws sts get-caller-identity --output text | awk '{print $1}')
  SHARED_VPC_AWS_ACCOUNT_ID_MASK=$(echo "${SHARED_VPC_AWS_ACCOUNT_ID:0:4}***")

  # reset
  export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
fi

function post_shared_vpc_auto(){
  local -r cluster_info_json=$1; shift
  echo "Shared-VPC: Auto mode is enabled, adding ingress operator arn to shrared-role's trust policy"
  status_description=$(cat $cluster_info_json | jq -r '.status.description')
  match=$(echo ${status_description} | grep -E "^Failed to verify ingress operator for shared VPC:.*OCM is not authorized to perform: sts:AssumeRole on resource:.*" || true)
  echo "Shared-VPC: cluster status: ${status_description}" \
    | sed "s/${AWS_ACCOUNT_ID}/${AWS_ACCOUNT_ID_MASK}/g" | sed "s/${SHARED_VPC_AWS_ACCOUNT_ID}/${SHARED_VPC_AWS_ACCOUNT_ID_MASK}/g"

  if [[ ${match} != "" ]]; then
    echo "Shared-VPC: Status match, waiting for 2 mins to make sure operator role is ready."
    sleep 120

    account_intaller_role_arn=$(cat "${cluster_info_json}" | jq -r '.aws.sts.role_arn')
    ingress_operator_arn=$(cat "${cluster_info_json}" | jq -r '.aws.sts.operator_iam_roles[] | select(.namespace=="openshift-ingress-operator") .role_arn')
    shared_role_name=$(cat "${cluster_info_json}" | jq -r '.aws.private_hosted_zone_role_arn' | cut -d '/' -f 2)
    echo "Shared-VPC: ingress: ${ingress_operator_arn}, shared_role: ${shared_role_name}, installer: ${account_intaller_role_arn}" \
      | sed "s/${AWS_ACCOUNT_ID}/${AWS_ACCOUNT_ID_MASK}/g" \
      | sed "s/${SHARED_VPC_AWS_ACCOUNT_ID}/${SHARED_VPC_AWS_ACCOUNT_ID_MASK}/g"

    export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred_shared_account"
    trust_policy=$(mktemp)
    cat > ${trust_policy} <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
      {
          "Effect": "Allow",
          "Principal": {
              "AWS": [
                "${account_intaller_role_arn}",
                "${ingress_operator_arn}"
              ]
          },
          "Action": "sts:AssumeRole",
          "Condition": {}
      }
  ]
}
EOF
    aws iam update-assume-role-policy --role-name ${shared_role_name} --policy-document file://${trust_policy}
    echo "Shared-VPC: Applied new policy."

    echo "Shared-VPC: waiting for 2 mins to make sure the cluster status is up to date."
    sleep 120

    # reset
    export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
  else
    echo "Shared-VPC: Status not match, continuing"
  fi
}

# Wait for cluster to be ready
log "Waiting for cluster ready..."
FAILED_INSTALL="no"
cluster_info_json=$(mktemp)
# Reused by the install-log health check below to keep the client's error output apart
# from the log the fetch returned. Created once, like cluster_info_json above, and
# truncated by each redirection into it.
install_log_stderr=$(mktemp)
# Set by every fetch_install_log call; declared here so the contract is visible beside
# the other wait-loop state and never reads as a value left over from an earlier poll.
install_log_merged=""
install_log_fetched=""
start_time=$(date +"%s")
dyn_start_time=${start_time}
CLUSTER_PREVIOUS_STATE="claim"
record_cluster "timers" "status" "claim"
loop_count=0
install_complete_seen_at=0
# Set only by the Classic OCM-state-reconciliation stall below, so the failure path can
# tell that this particular stall, and not one of the other failures that reach the same
# block, ended the wait. The three values beside it are what that detection saw, kept
# because the failure path runs after the loop has left them behind.
ocm_state_stall_seen="no"
ocm_state_stall_elapsed=0
ocm_state_stall_poll=0
ocm_state_stall_state=""
while true; do
  retry_cmd 3 10 rosa describe cluster -c "${CLUSTER_ID}" -o json > "${cluster_info_json}"
  CLUSTER_STATE=$(cat ${cluster_info_json} | jq -r '.state')
  log "Cluster state: ${CLUSTER_STATE}"
  current_time=$(date +"%s")
  if [[ "${CLUSTER_STATE}" != "installing" ]]; then
    install_complete_seen_at=0
  fi
  if [[ "${CLUSTER_STATE}" == "error" ]] || (( "${current_time}" - "${start_time}" >= "${CLUSTER_TIMEOUT}" )); then
    record_cluster "timers" "status" "${CLUSTER_STATE}"
    FAILED_INSTALL="yes"
    break
  fi
  if [[ "${CLUSTER_STATE}" != "${CLUSTER_PREVIOUS_STATE}" ]] ; then
    record_cluster "timers" "status" "${CLUSTER_STATE}"
    record_cluster "timers.install" "${CLUSTER_PREVIOUS_STATE}" $(( "${current_time}" - "${dyn_start_time}" ))
    dyn_start_time=${current_time}
    CLUSTER_PREVIOUS_STATE=${CLUSTER_STATE}
    if [[ "${CLUSTER_STATE}" == "ready" ]]; then
      break
    fi
  else
      # Stall detection: fail early if state is stuck for too long
      stall_elapsed=$(( current_time - dyn_start_time ))
      if (( stall_elapsed >= STALL_TIMEOUT )) && [[ "${CLUSTER_STATE}" == "installing" || "${CLUSTER_STATE}" == "pending" ]]; then
        if [[ "${CLUSTER_STATE}" == "installing" ]] && (( install_complete_seen_at > 0 )); then
          log "Cluster has exceeded the general stall timeout, but installer completion was detected; applying the OCM reconciliation timeout."
        else
          log "ERROR: Cluster state '${CLUSTER_STATE}' has not changed for $(( stall_elapsed / 60 )) minutes (stall timeout: $(( STALL_TIMEOUT / 60 )) minutes)"
          log "Cluster appears to be stalled. Failing early."
          record_cluster "timers" "status" "${CLUSTER_STATE}"
          FAILED_INSTALL="yes"
          break
        fi
      fi

      # Install log health check: every 5 iterations, check for fatal errors
      loop_count=$((loop_count + 1))
      if (( loop_count % 5 == 0 )); then
        log "Checking install logs for fatal errors..."
        fetch_install_log
        install_log_output="${install_log_merged}"
        # Record the first DNS error from the output just read, before any later fetch
        # can lose it, and remember that one was seen. Nothing about the wait itself
        # changes: only what the failure path below collects.
        record_first_dns_error "${install_log_output}" "${CLUSTER_STATE}" "${loop_count}" \
          "${install_log_fetched}" || true
        fatal_pattern=$(echo "${install_log_output}" | grep -E "ProvisionFailed|failed to create|InvalidSubnet|LimitExceeded|QuotaExceeded|InsufficientFreeAddresses|UnauthorizedAccess" || true)
        # Filter known transient errors. The KMS provider x509 error (OCPBUGS-49661) is caused by
        # the admin-kubeconfig CA not trusting the Let's Encrypt CA on ROSA HCP API servers. CAPI
        # also reports the guest cluster as unreachable while its API server is still bootstrapping.
        if [[ -n "${fatal_pattern}" ]]; then
          fatal_pattern=$(echo "${fatal_pattern}" | grep -v -E 'kms-provider.*x509|x509.*kms-provider|failed to create cluster accessor.*cluster is not reachable' || true)
        fi
        if [[ -n "${fatal_pattern}" ]]; then
          log "ERROR: Fatal error detected in install logs:"
          log "${fatal_pattern}"
          log "Failing early due to unrecoverable error."
          record_cluster "timers" "status" "${CLUSTER_STATE}"
          FAILED_INSTALL="yes"
          break
        fi

        # Provisioner launch detection: for Classic clusters, check if Hive ever started
        if [[ "${HOSTED_CP}" != "true" ]] && [[ "${CLUSTER_STATE}" == "installing" ]]; then
          infra_id_check=$(jq -r '.infra_id' "${cluster_info_json}")
          installing_elapsed=$(( current_time - dyn_start_time ))

          if [[ "${infra_id_check}" == "null" ]] && (( installing_elapsed >= PROVISIONER_LAUNCH_TIMEOUT )); then
            # A second read of the same log, which can carry a line the read above did
            # not, so record its evidence too. Both the latch and the summary are given
            # only the log this read fetched, never the client's own error output: this
            # read must not add a trigger the step did not have before, and the summary
            # is written at most once, so spending it on a client error here would cost
            # a later poll the record of a real one. The stall check below still reads
            # everything this fetch captured, exactly as before.
            fetch_install_log
            install_log_check="${install_log_merged}"
            record_first_dns_error "${install_log_fetched}" "${CLUSTER_STATE}" \
              "${loop_count}" "${install_log_fetched}" || true
            if echo "${install_log_check}" | grep -q "waiting for installation to begin"; then
              log "FATAL: Hive provisioner never launched."
              log "  infra_id is null after $(( installing_elapsed / 60 )) minutes in 'installing' state."
              log "  Install logs still show: 'waiting for installation to begin'"
              log "  This indicates the OCM-to-Hive handoff failed."
              record_cluster "timers" "status" "provisioner_stall"
              FAILED_INSTALL="yes"
              break
            fi
          fi

          # Installer completion can precede the OCM state transition by a short period.
          # Measure reconciliation independently from provisioner launch and install duration.
          if [[ "${infra_id_check}" != "null" ]] && echo "${install_log_output}" | grep -Eiq 'install complete!|install completed successfully'; then
            reconciliation_now=$(date +"%s")
            if (( install_complete_seen_at == 0 )); then
              install_complete_seen_at=${reconciliation_now}
              log "Installer completed while OCM state is still 'installing'; starting the reconciliation timeout."
            fi

            reconciliation_elapsed=$(( reconciliation_now - install_complete_seen_at ))
            if (( reconciliation_elapsed >= OCM_RECONCILIATION_TIMEOUT )); then
              log "FATAL: OCM state reconciliation failure detected."
              log "  infra_id is set (provisioner launched) but cluster is still in 'installing' state"
              log "  $(( reconciliation_elapsed / 60 )) minutes after install logs showed completion."
              log "  This indicates OCM failed to reconcile the cluster state from 'installing' to 'ready'."
              record_cluster "timers" "status" "ocm_state_stall"
              ocm_state_stall_seen="yes"
              ocm_state_stall_elapsed=${reconciliation_elapsed}
              ocm_state_stall_poll=${loop_count}
              ocm_state_stall_state="${CLUSTER_STATE}"
              FAILED_INSTALL="yes"
              break
            fi

            log "Waiting for OCM state reconciliation ($(( reconciliation_elapsed / 60 ))/$(( OCM_RECONCILIATION_TIMEOUT / 60 )) minutes)."
          fi
        fi
      fi

      if [[ ${CLUSTER_STATE} == "installing" ]]; then
      	sleep 60
      else
        sleep 1
      fi
  fi
  if [[ "${CLUSTER_STATE}" == "waiting" ]] && [[ "${ENABLE_SHARED_VPC}" == "yes" ]] && [[ "${BYO_OIDC}" == "false" ]]; then
    # Adding ingress role to trust policy
    post_shared_vpc_auto ${cluster_info_json}
  fi
done
cat $cluster_config_file | jq -r '.timers'

if [[ "$FAILED_INSTALL" == "yes" ]]; then
  # Save full cluster description for diagnostics
  rosa describe cluster -c "${CLUSTER_ID}" -o json > "${ARTIFACT_DIR}/cluster-description.json" || true
  # Log the cluster status description
  status_desc=$(jq -r '.status.description // "N/A"' "${ARTIFACT_DIR}/cluster-description.json" 2>/dev/null || echo "N/A")
  log "Cluster status description: ${status_desc}"
  # Save install logs
  timeout 60 rosa logs install -c ${CLUSTER_ID} > "${ARTIFACT_DIR}/.install.log" || true
  # Save Hive ClusterDeployment and AWS AccountClaim status for Classic clusters.
  if [[ "${HOSTED_CP}" != "true" ]]; then
    log "Saving Classic cluster resources..."
    capture_classic_resources || true
    # Summarise what the two snapshots above say about readiness and the Hive install
    # lifecycle, but only for the OCM state reconciliation stall, which is the failure
    # where the step observed installer completion and OCM never followed. The summary
    # re-reads those snapshots and adds no call of its own.
    if [[ "${ocm_state_stall_seen}" == "yes" ]]; then
      record_ocm_state_stall_evidence \
        "${ARTIFACT_DIR}/cluster-description.json" \
        "${ARTIFACT_DIR}/cluster-deployment.json" \
        "${ARTIFACT_DIR}/ocm-state-stall-evidence.txt" \
        "${install_complete_seen_at}" "${OCM_RECONCILIATION_TIMEOUT}" \
        "${ocm_state_stall_elapsed}" "${ocm_state_stall_poll}" \
        "${ocm_state_stall_state}" || true
    fi
  fi
  # Save machinepool/NodePool status for HCP clusters.
  if [[ "${HOSTED_CP}" == "true" ]]; then
    log "Saving HCP machinepool status..."
    rosa list machinepools -c "${CLUSTER_ID}" -o json > "${ARTIFACT_DIR}/machinepools.json" 2> "${ARTIFACT_DIR}/machinepools.json.stderr" || true
    rosa describe machinepool -c "${CLUSTER_ID}" --machinepool workers -o json > "${ARTIFACT_DIR}/machinepool-workers-describe.json" 2> "${ARTIFACT_DIR}/machinepool-workers-describe.json.stderr" || true
  fi
  # DNS diagnostics: when the failure involves DNS resolution errors ("no such host" or
  # "dial tcp: lookup"), record where the hostname this step was waiting on came from and
  # the outcome of one lookup of it from this pod, so a reader can tell that resolution
  # failed without reproducing the run. The hostname itself is not repeated here; the
  # cluster description published beside this file carries the names. Nothing is queried
  # from a cloud API here.
  #
  # Three sources can show the error, and all three are checked so the artifact can say
  # which ones did. The two published sources come first because a reader can verify them
  # beside this file. The third is this step's own observation while polling, which is
  # the only source left when the install log saved above is a later copy that no longer
  # reports an error seen earlier and the status description carries only the cluster's
  # final error.
  dns_trigger=""
  if [[ -f "${ARTIFACT_DIR}/.install.log" ]] && grep -qE "${DNS_ERROR_PATTERN}" "${ARTIFACT_DIR}/.install.log" 2>/dev/null; then
    dns_trigger="install log saved when this step gave up"
  fi
  if echo "${status_desc}" | grep -qE "${DNS_ERROR_PATTERN}" 2>/dev/null; then
    dns_trigger="${dns_trigger:+${dns_trigger}; }cluster status description"
  fi
  if [[ "${dns_error_seen_while_waiting}" == "yes" ]]; then
    dns_trigger="${dns_trigger:+${dns_trigger}; }install-log output read while waiting for the cluster"
  fi
  if [[ -n "${dns_trigger}" ]]; then
    log "DNS-related error detected, capturing DNS diagnostics..."
    # Best effort, like every other capture in this block: a diagnostics file that cannot
    # be written must not turn into an unexpected exit through the ERR trap. Running the
    # group as the condition keeps errexit out of it and reports what actually happened.
    if {
      echo "=== DNS Diagnostics ==="
      echo "Captured at: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
      echo "Cluster ID: ${CLUSTER_ID}"
      # Every source above that matched, in the order they are checked. This names the
      # sources, never the matching text.
      echo "Triggered by: ${dns_trigger}"
      echo ""

      # Extract the API URL and the cluster DNS zone from the saved cluster description.
      # Both stay inside this step: the hostname below is what the lookup is run against,
      # and this file says only whether one could be established and where it came from.
      # The cluster description is published beside this file for anyone who needs the
      # names themselves, so repeating them here would add nothing but exposure.
      api_url=$(jq -r '.api.url // empty' "${ARTIFACT_DIR}/cluster-description.json" 2>/dev/null || true)
      cluster_name=$(jq -r '.name // empty' "${ARTIFACT_DIR}/cluster-description.json" 2>/dev/null || true)
      base_domain=$(jq -r '.dns.base_domain // empty' "${ARTIFACT_DIR}/cluster-description.json" 2>/dev/null || true)

      cluster_zone=""
      if [[ -n "${cluster_name}" && -n "${base_domain}" ]]; then
        cluster_zone="${cluster_name}.${base_domain}"
        echo "Cluster DNS zone: established (value not published here)"
      fi

      api_host=""
      if [[ -n "${api_url}" ]]; then
        api_host=$(echo "${api_url}" | sed -e 's|https\?://||' -e 's|:[0-9]*$||')
        echo "Lookup target: the API hostname from the cluster's API URL (value not published here)"
      elif [[ -n "${cluster_zone}" ]]; then
        api_host="api.${cluster_zone}"
        echo "Lookup target: API URL not available, so the hostname was derived from the"
        echo "  cluster name and base domain (value not published here)"
      else
        echo "Lookup target: none. Neither an API URL nor a cluster DNS zone could be"
        echo "  established, so no hostname was looked up."
      fi
      echo ""

      # Resolve the API hostname from this CI step pod, using whatever resolver
      # /etc/resolv.conf gives this pod. That is not the resolver the client in the
      # install log used, and seeing the same resolver service address in two clusters
      # would not make it the same resolver. The outcome below therefore describes
      # resolution here, at the time printed, and nothing else: in particular a
      # "resolved" outcome does not show that the earlier failure has recovered, only
      # that this pod could resolve the name after the step had already given up.
      if [[ -n "${api_host}" ]]; then
        echo "=== DNS probe from this CI step pod ==="
        echo "probe-time:    $(date -u '+%Y-%m-%dT%H:%M:%SZ') (UTC, clock of this CI step pod)"
        echo "probe-origin:  the ci-operator step pod running this step on the CI build farm"
        echo "probe-outcome: $(dns_probe_outcome "${api_host}" 2>/dev/null)"
        echo "  one of: resolved | not-resolved | lookup-timed-out | lookup-failed |"
        echo "  skipped-no-hostname | skipped-invalid-hostname | skipped-no-resolver-tool."
        echo "  The lookup output and its stderr are read only to pick one of these and are"
        echo "  not published."
        echo ""
      fi

      echo "=== End DNS Diagnostics ==="
      echo "Completed at: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    } > "${ARTIFACT_DIR}/dns-diagnostics.txt" 2>&1; then
      log "DNS diagnostics saved to ${ARTIFACT_DIR}/dns-diagnostics.txt"
    else
      log "Unable to save DNS diagnostics to ${ARTIFACT_DIR}"
    fi
  fi
  exit 1
fi

# Verify the subnets of the cluster to remove the 'Inflight Checks' warning
if [[ "$ENABLE_BYOVPC" == "true" ]]; then
  verify_cmd=$(rosa verify network -c ${CLUSTER_ID} | grep 'rosa verify network' || true)
  if [[ ! -z "$verify_cmd" ]]; then
    echo -e "Force verifying the network of the cluster to remove the 'Inflight Checks' warning\n$verify_cmd"
    eval $verify_cmd
  fi
fi

# Output
cluster_info_json=$(mktemp)
rosa describe cluster -c "${CLUSTER_ID}" -o json > ${cluster_info_json}
API_URL=$(cat $cluster_info_json | jq -r '.api.url')
CONSOLE_URL=$(cat $cluster_info_json | jq -r '.console.url')
if [[ "${API_URL}" == "null" ]]; then
  port="6443"
  if [[ "$HOSTED_CP" == "true" ]]; then
    port="443"
  fi
  log "warning: API URL was null, attempting to build API URL"
  base_domain=$(cat $cluster_info_json | jq -r '.dns.base_domain')
  CLUSTER_NAME=$(cat $cluster_info_json | jq -r '.name')
  echo "info: Using baseDomain : ${base_domain} and clusterName : ${CLUSTER_NAME}"
  API_URL="https://api.${CLUSTER_NAME}.${base_domain}:${port}"
  CONSOLE_URL="https://console-openshift-console.apps.${CLUSTER_NAME}.${base_domain}"
fi
echo "API URL: ${API_URL}"
echo "Console URL: ${CONSOLE_URL}"
echo "${CONSOLE_URL}" > "${SHARED_DIR}/console.url"
echo "${API_URL}" > "${SHARED_DIR}/api.url"

PRODUCT_ID=$(cat $cluster_info_json | jq -r '.product.id')
echo "${PRODUCT_ID}" > "${SHARED_DIR}/cluster-type"

INFRA_ID=$(cat $cluster_info_json | jq -r '.infra_id')
if [[ "$HOSTED_CP" == "true" ]] && [[ "${INFRA_ID}" == "null" ]]; then
  # Currently, there is no infra_id for rosa hypershift cluster, use a fake one instead of null
  INFRA_ID=$(cat $cluster_info_json | jq -r '.name')
fi
echo "${INFRA_ID}" > "${SHARED_DIR}/infra_id"
