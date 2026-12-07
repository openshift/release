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

record_first_dns_error() {
    local fetch_output="${1:-}" cluster_state="${2:-unknown}" poll="${3:-0}"
    local matched category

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
        echo "observed-by:    rosa-cluster-wait-ready-cluster, install-log health check"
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

# Classic bootstrap EC2 evidence
#
# A Classic install can fail while the installer tags the bootstrap EC2 instance: the
# tagging call reports that the instance ID does not exist and the installer gives up,
# which the install-log health check below already classifies as fatal. The install log
# this step publishes is fetched again after that decision, so which poll read the error,
# when this step read it, and whether the same lines had already been read on earlier
# polls cannot be recovered from the published copy.
#
# Those facts are recorded here from install-log output this step is already reading. No
# new command, credential, cloud API call or cluster access is involved, and nothing here
# changes the fatal classification, the timers, the wait, the cleanup or the exit status:
# every part of it is best effort and gives up silently on missing or malformed data and
# on a failed write.
#
# The artifact is published publicly, so it carries only the allowlisted facts below:
# counts, poll numbers, elapsed seconds, and labels from fixed sets. No log text, instance
# ID, infra ID, cluster identifier, host name, address, account number or credential is
# copied into it.
#
# EC2 instance lifecycle and event data is not available to this step, and this change
# adds no way of obtaining it, so the artifact states that instead of leaving it out.
# "Not collected" is not evidence that the bootstrap instance was terminated and not
# evidence that no lifecycle event occurred.
BOOTSTRAP_EC2_TAG_PATTERN='CreateTags|error adding tags|error creating tags|failed to (add|create) tags'
BOOTSTRAP_EC2_NOT_FOUND_PATTERN='InvalidInstanceID\.NotFound'
BOOTSTRAP_EC2_CONTEXT_PATTERN='aws_instance\.bootstrap|module\.bootstrap|bootstrap (instance|machine|node)|[-_]bootstrap([^A-Za-z0-9]|$)'
# Only the tail of the install-log output is scanned, and only this many matching lines
# are compared with each other, so neither the work nor the artifact grows with the log.
BOOTSTRAP_EC2_SCAN_BYTES=4194304
BOOTSTRAP_EC2_LINE_CAP=10000

# Counters describing the most recent poll whose read matched, plus the few cross-poll
# facts the artifact reports separately.
bootstrap_ec2_polls_with_matches=0
bootstrap_ec2_first_seen_poll=0
bootstrap_ec2_last_seen_poll=0
bootstrap_ec2_first_seen_elapsed=""
bootstrap_ec2_first_tag_lines=0
bootstrap_ec2_first_not_found_lines=0
bootstrap_ec2_tag_lines=0
bootstrap_ec2_not_found_lines=0
bootstrap_ec2_combined_lines=0
bootstrap_ec2_repeated_lines=""
bootstrap_ec2_scope="none"
bootstrap_ec2_scan_truncated="no"
bootstrap_ec2_lines_capped="no"
bootstrap_ec2_evidence_saved="no"

# Echo ${1} when it is a non-negative integer, and JSON null otherwise, so a value this
# step could not establish is reported as unavailable rather than guessed.
bootstrap_ec2_number() {
    if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
        printf '%s' "${1}"
    else
        printf 'null'
    fi
}

# Echo the whole seconds from epoch second ${1} until now, or nothing when either end
# cannot be established. Read at the moment of the call, so the elapsed times in the
# artifact describe when this step read the install log.
bootstrap_ec2_elapsed() {
    local since="${1:-}" now
    now=$(date +%s 2>/dev/null || true)
    [[ "${now}" =~ ^[0-9]+$ && "${since}" =~ ^[0-9]+$ ]] || return 0
    (( now >= since )) || return 0
    printf '%s' $(( now - since ))
    return 0
}

# Update the Classic bootstrap EC2 counters from install-log output already read by the
# health check. Pure local text matching; never fails the caller. Every counter below
# describes the poll that set it, so the published record stays self-consistent.
observe_classic_bootstrap_ec2() {
    local fetch_output="${1:-}" poll="${2:-0}"
    local scanned signature_lines scope truncated capped
    local tag_lines not_found_lines combined_lines total_lines distinct_lines repeated_lines

    [[ "${HOSTED_CP}" != "true" ]] || return 0
    [[ -n "${fetch_output}" ]] || return 0

    scanned=$(tail -c "${BOOTSTRAP_EC2_SCAN_BYTES}" <<< "${fetch_output}" 2>/dev/null) || return 0
    [[ -n "${scanned}" ]] || return 0
    truncated="no"
    if (( ${#scanned} < ${#fetch_output} )); then
        truncated="yes"
    fi

    # -a keeps grep in text mode: a tail cut can split a multi-byte sequence, and binary
    # mode would replace the matching lines with a summary line and silently zero the
    # counts below.
    signature_lines=$(grep -aE "${BOOTSTRAP_EC2_TAG_PATTERN}|${BOOTSTRAP_EC2_NOT_FOUND_PATTERN}" <<< "${scanned}" 2>/dev/null || true)
    [[ -n "${signature_lines}" ]] || return 0

    # Match Classic bootstrap narrowly: an EC2 tagging signature alone is not enough. It
    # is recorded only when the matching line itself names the bootstrap resource, or,
    # more weakly, when the scanned output does. The artifact says which of the two held.
    if grep -qaE "${BOOTSTRAP_EC2_CONTEXT_PATTERN}" <<< "${signature_lines}" 2>/dev/null; then
        scope="signature-line"
    elif grep -qaE "${BOOTSTRAP_EC2_CONTEXT_PATTERN}" <<< "${scanned}" 2>/dev/null; then
        scope="log-context"
    else
        return 0
    fi

    capped="no"
    total_lines=$(wc -l <<< "${signature_lines}" 2>/dev/null || true)
    total_lines="${total_lines//[[:space:]]/}"
    [[ "${total_lines}" =~ ^[0-9]+$ ]] || total_lines=0
    if (( total_lines > BOOTSTRAP_EC2_LINE_CAP )); then
        capped="yes"
        signature_lines=$(head -n "${BOOTSTRAP_EC2_LINE_CAP}" <<< "${signature_lines}" 2>/dev/null || true)
        total_lines=${BOOTSTRAP_EC2_LINE_CAP}
    fi
    [[ -n "${signature_lines}" ]] || return 0

    tag_lines=$(grep -caE "${BOOTSTRAP_EC2_TAG_PATTERN}" <<< "${signature_lines}" 2>/dev/null || true)
    [[ "${tag_lines}" =~ ^[0-9]+$ ]] || tag_lines=0
    not_found_lines=$(grep -caE "${BOOTSTRAP_EC2_NOT_FOUND_PATTERN}" <<< "${signature_lines}" 2>/dev/null || true)
    [[ "${not_found_lines}" =~ ^[0-9]+$ ]] || not_found_lines=0
    combined_lines=$(grep -aE "${BOOTSTRAP_EC2_TAG_PATTERN}" <<< "${signature_lines}" 2>/dev/null \
        | grep -caE "${BOOTSTRAP_EC2_NOT_FOUND_PATTERN}" 2>/dev/null || true)
    [[ "${combined_lines}" =~ ^[0-9]+$ ]] || combined_lines=0

    # A cumulative install log is re-read on every poll, so identical matching lines are
    # counted here to tell a repeated read of one error from several distinct ones. Lines
    # that differ only by their timestamp are distinct, so this undercounts repeats; it
    # never claims more repetition than the text shows.
    repeated_lines=""
    distinct_lines=$(sort -u <<< "${signature_lines}" 2>/dev/null | wc -l 2>/dev/null || true)
    distinct_lines="${distinct_lines//[[:space:]]/}"
    if [[ "${distinct_lines}" =~ ^[0-9]+$ ]] && (( distinct_lines > 0 )) && (( distinct_lines <= total_lines )); then
        repeated_lines=$(( total_lines - distinct_lines ))
    fi

    if (( bootstrap_ec2_polls_with_matches == 0 )); then
        bootstrap_ec2_first_seen_poll=${poll}
        bootstrap_ec2_first_seen_elapsed=$(bootstrap_ec2_elapsed "${start_time:-}")
        bootstrap_ec2_first_tag_lines=${tag_lines}
        bootstrap_ec2_first_not_found_lines=${not_found_lines}
    fi
    bootstrap_ec2_polls_with_matches=$(( bootstrap_ec2_polls_with_matches + 1 ))
    bootstrap_ec2_last_seen_poll=${poll}
    bootstrap_ec2_tag_lines=${tag_lines}
    bootstrap_ec2_not_found_lines=${not_found_lines}
    bootstrap_ec2_combined_lines=${combined_lines}
    bootstrap_ec2_repeated_lines=${repeated_lines}
    bootstrap_ec2_scope="${scope}"
    bootstrap_ec2_scan_truncated="${truncated}"
    bootstrap_ec2_lines_capped="${capped}"
    return 0
}

# Write the allowlisted observations collected above, once, before the failure path
# re-fetches the install log. Never fails the caller and never leaves a partial file.
record_classic_bootstrap_ec2_evidence() {
    local cluster_state="${1:-unknown}" poll="${2:-0}" reason="${3:-}"
    local artifact tmp observed_at state_label

    [[ "${bootstrap_ec2_evidence_saved}" == "no" ]] || return 0
    [[ "${HOSTED_CP}" != "true" ]] || return 0
    (( bootstrap_ec2_polls_with_matches > 0 )) || return 0
    [[ -n "${ARTIFACT_DIR:-}" && -d "${ARTIFACT_DIR}" ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0

    # The cluster state and the reason are reduced to known labels so no free-form text
    # can reach the artifact through them. Any state this step does not act on, including
    # one this script does not know, is reported as "other" rather than guessed.
    case "${cluster_state}" in
        pending|installing|ready|error|waiting|validating|uninstalling)
            state_label="${cluster_state}" ;;
        *)
            state_label="other" ;;
    esac
    case "${reason}" in
        install-log-health-check-fatal|wait-ended-in-failure) ;;
        *) reason="unspecified" ;;
    esac

    observed_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)
    [[ -n "${observed_at}" ]] || observed_at="unavailable"

    artifact="${ARTIFACT_DIR}/classic-bootstrap-ec2-evidence.json"
    # Written beside the artifact and renamed into place, so a reader never sees a partial
    # file. The name is hidden and random; a kill between the two leaves no readable
    # fragment behind, only an unreferenced dot file.
    tmp=$(mktemp "${ARTIFACT_DIR}/.classic-bootstrap-ec2-evidence.json.XXXXXX" 2>/dev/null) || return 0

    if ! jq -n \
        --arg schema "rosa-classic-bootstrap-ec2-evidence/v1" \
        --arg observed_at "${observed_at}" \
        --arg observed_by "rosa-cluster-wait-ready-cluster, install-log health check" \
        --arg record_reason "${reason}" \
        --arg cluster_state "${state_label}" \
        --arg scope "${bootstrap_ec2_scope}" \
        --arg scan_truncated "${bootstrap_ec2_scan_truncated}" \
        --arg lines_capped "${bootstrap_ec2_lines_capped}" \
        --argjson scan_tail_bytes "${BOOTSTRAP_EC2_SCAN_BYTES}" \
        --argjson line_cap "${BOOTSTRAP_EC2_LINE_CAP}" \
        --argjson poll "$(bootstrap_ec2_number "${poll}")" \
        --argjson first_seen_poll "$(bootstrap_ec2_number "${bootstrap_ec2_first_seen_poll}")" \
        --argjson last_seen_poll "$(bootstrap_ec2_number "${bootstrap_ec2_last_seen_poll}")" \
        --argjson polls_with_matches "$(bootstrap_ec2_number "${bootstrap_ec2_polls_with_matches}")" \
        --argjson tag_lines "$(bootstrap_ec2_number "${bootstrap_ec2_tag_lines}")" \
        --argjson tag_lines_first "$(bootstrap_ec2_number "${bootstrap_ec2_first_tag_lines}")" \
        --argjson not_found_lines "$(bootstrap_ec2_number "${bootstrap_ec2_not_found_lines}")" \
        --argjson not_found_lines_first "$(bootstrap_ec2_number "${bootstrap_ec2_first_not_found_lines}")" \
        --argjson combined_lines "$(bootstrap_ec2_number "${bootstrap_ec2_combined_lines}")" \
        --argjson repeated_lines "$(bootstrap_ec2_number "${bootstrap_ec2_repeated_lines}")" \
        --argjson since_start "$(bootstrap_ec2_number "$(bootstrap_ec2_elapsed "${start_time:-}")")" \
        --argjson since_state "$(bootstrap_ec2_number "$(bootstrap_ec2_elapsed "${dyn_start_time:-}")")" \
        --argjson first_seen_elapsed "$(bootstrap_ec2_number "${bootstrap_ec2_first_seen_elapsed}")" \
        '{
            schema: $schema,
            cluster_topology: "classic",
            observed_at: $observed_at,
            observed_by: $observed_by,
            record_reason: $record_reason,
            record_reason_meaning: "install-log-health-check-fatal: the health check classified this install as fatally failed; wait-ended-in-failure: the wait ended in failure by another path and these observations had not been written yet",
            cluster_state: $cluster_state,
            match: {
                scope: $scope,
                scope_meaning: "signature-line: a matching line named the bootstrap resource; log-context: only the surrounding output did",
                poll: $poll,
                first_seen_poll: $first_seen_poll,
                last_seen_poll: $last_seen_poll,
                polls_with_matches: $polls_with_matches,
                note: "every count below describes the last poll whose read matched, which is the poll reported as last_seen_poll and need not be the poll reported above"
            },
            signatures: {
                ec2_create_tags: { lines: $tag_lines, lines_when_first_seen: $tag_lines_first },
                ec2_instance_id_not_found: { lines: $not_found_lines, lines_when_first_seen: $not_found_lines_first },
                both_on_one_line: { lines: $combined_lines }
            },
            repetition: {
                identical_matching_lines: $repeated_lines,
                note: "the install log is cumulative and re-read on every poll, so unchanged counts across polls mean the same error was read again, not that it recurred; lines differing only by timestamp are counted as distinct"
            },
            timing: {
                seconds_since_step_start: $since_start,
                seconds_in_current_cluster_state: $since_state,
                seconds_since_step_start_when_first_seen: $first_seen_elapsed,
                note: "elapsed times are measured by this CI step pod when it read the install log, not when the events in the log occurred; null means this step could not establish the value"
            },
            scan: {
                source: "install-log output this step had already read for its health check",
                tail_bytes: $scan_tail_bytes,
                truncated_to_tail: ($scan_truncated == "yes"),
                matching_line_cap: $line_cap,
                matching_lines_capped: ($lines_capped == "yes")
            },
            instance_lifecycle: {
                availability: "not-collected",
                reason: "this step has no authorized source for EC2 instance lifecycle, state-change or event data, and does not query one",
                interpretation: "absence of lifecycle data here is not evidence that the bootstrap instance was terminated, and not evidence that zero lifecycle events occurred"
            },
            redaction: "counts, poll numbers, elapsed seconds and fixed labels only; no log text, instance or cluster identifier, host name, address, account number or credential is recorded",
            unchanged_behaviour: "this record does not affect the fatal classification, the timeouts, the wait, the cleanup or the exit status of this step"
        }' > "${tmp}" 2>/dev/null; then
        rm -f "${tmp}"
        return 0
    fi

    # mktemp creates the file unreadable to the artifact collector's group and others.
    chmod 0644 "${tmp}" 2>/dev/null || true
    if ! mv "${tmp}" "${artifact}" 2>/dev/null; then
        rm -f "${tmp}"
        return 0
    fi

    bootstrap_ec2_evidence_saved="yes"
    log "Classic bootstrap EC2 tagging errors seen in install-log output; summary saved to ${artifact}"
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
start_time=$(date +"%s")
dyn_start_time=${start_time}
CLUSTER_PREVIOUS_STATE="claim"
record_cluster "timers" "status" "claim"
loop_count=0
install_complete_seen_at=0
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
        install_log_output=$(retry_cmd 3 10 timeout 60 rosa logs install -c "${CLUSTER_ID}" 2>&1 || true)
        # Record the first DNS error from the output just read, before any later fetch
        # can lose it. Changes nothing about this step.
        record_first_dns_error "${install_log_output}" "${CLUSTER_STATE}" "${loop_count}" || true
        # Count the Classic bootstrap EC2 tagging errors in the output just read, so a
        # later record can tell a repeated read of one error from several distinct ones.
        observe_classic_bootstrap_ec2 "${install_log_output}" "${loop_count}" || true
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
          # Preserve the Classic bootstrap EC2 observations from the output just read,
          # before the failure path below re-fetches an install log that may no longer
          # show them. Best effort: it cannot change the classification decided above.
          record_classic_bootstrap_ec2_evidence "${CLUSTER_STATE}" "${loop_count}" \
            "install-log-health-check-fatal" || true
          record_cluster "timers" "status" "${CLUSTER_STATE}"
          FAILED_INSTALL="yes"
          break
        fi

        # Provisioner launch detection: for Classic clusters, check if Hive ever started
        if [[ "${HOSTED_CP}" != "true" ]] && [[ "${CLUSTER_STATE}" == "installing" ]]; then
          infra_id_check=$(jq -r '.infra_id' "${cluster_info_json}")
          installing_elapsed=$(( current_time - dyn_start_time ))

          if [[ "${infra_id_check}" == "null" ]] && (( installing_elapsed >= PROVISIONER_LAUNCH_TIMEOUT )); then
            install_log_check=$(retry_cmd 3 10 timeout 60 rosa logs install -c "${CLUSTER_ID}" 2>&1 || true)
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
  # The wait can also end in failure without reaching the install-log health check's
  # fatal branch, for example when OCM reports the error state first. Save any Classic
  # bootstrap EC2 observations already collected before the diagnostics below re-fetch an
  # install log that may no longer show them. A no-op when they were already saved.
  record_classic_bootstrap_ec2_evidence "${CLUSTER_STATE}" "${loop_count}" \
    "wait-ended-in-failure" || true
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
  fi
  # Save machinepool/NodePool status for HCP clusters.
  if [[ "${HOSTED_CP}" == "true" ]]; then
    log "Saving HCP machinepool status..."
    rosa list machinepools -c "${CLUSTER_ID}" -o json > "${ARTIFACT_DIR}/machinepools.json" 2> "${ARTIFACT_DIR}/machinepools.json.stderr" || true
    rosa describe machinepool -c "${CLUSTER_ID}" --machinepool workers -o json > "${ARTIFACT_DIR}/machinepool-workers-describe.json" 2> "${ARTIFACT_DIR}/machinepool-workers-describe.json.stderr" || true
  fi
  # DNS diagnostics: when the failure involves DNS resolution errors ("no such host" or
  # "dial tcp: lookup"), record the hostname this step was waiting on and the outcome of
  # one lookup of it from this pod, so a reader can tell what failed to resolve without
  # reproducing the run. Nothing is queried from a cloud API here.
  dns_pattern_found="no"
  if [[ -f "${ARTIFACT_DIR}/.install.log" ]] && grep -qE "${DNS_ERROR_PATTERN}" "${ARTIFACT_DIR}/.install.log" 2>/dev/null; then
    dns_pattern_found="yes"
  elif echo "${status_desc}" | grep -qE "${DNS_ERROR_PATTERN}" 2>/dev/null; then
    dns_pattern_found="yes"
  fi
  if [[ "${dns_pattern_found}" == "yes" ]]; then
    log "DNS-related error detected, capturing DNS diagnostics..."
    {
      echo "=== DNS Diagnostics ==="
      echo "Captured at: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
      echo "Cluster ID: ${CLUSTER_ID}"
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
    } > "${ARTIFACT_DIR}/dns-diagnostics.txt" 2>&1
    log "DNS diagnostics saved to ${ARTIFACT_DIR}/dns-diagnostics.txt"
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
