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

# OCM account-lookup DNS evidence
#
# The account lookup further down is the one OCM API call whose standard error this
# step inspects. (The login before it is left exactly as it is, so a failure there is
# still reported the way it always was.) When the lookup fails because a name could not
# be resolved within the resolver's timeout, the step ends before any existing gather
# can say whether name resolution worked in this pod at all, and the install log those
# gathers publish has nothing to say about it either.
#
# When, and only when, that one lookup fails with a resolver I/O timeout, the
# allowlisted facts below are collected once, from this pod, into
# ${ARTIFACT_DIR}/ocm-account-dns.json, before the existing failure gather runs.
#
# Everything here is bounded and best effort. The whole collection shares the budget in
# OCM_ACCOUNT_DNS_BUDGET_SECONDS, each probe is additionally clamped to the budget left,
# and a missing tool or an exhausted budget is recorded as a skip rather than an error.
# Nothing here changes the step: the lookup is not retried, its exit status is re-raised
# unchanged, and the ERR cleanup trap, the readiness criteria and the step's result are
# untouched.
#
# The artifact carries fixed outcome labels, counts, resolver option values, boolean
# flags, durations and one UTC timestamp, and nothing else. Probe targets appear as
# fixed aliases. No resolver address, search domain, host name, command output,
# standard error, credential or other identifying value is written to it, and none of
# those is echoed to the step log either.
OCM_ACCOUNT_DNS_IO_TIMEOUT_PATTERN='lookup[[:space:]].*i/o timeout'
# Neither of the next two values is a declared parameter of this step, so ci-operator
# never sets either of them and in CI the budget is always 12 seconds and the file is
# always the pod's own resolv.conf. They are written as overridable only so that the
# collection can be exercised offline against a fixture file and a short budget.
OCM_ACCOUNT_DNS_BUDGET_SECONDS=${OCM_ACCOUNT_DNS_BUDGET_SECONDS:-12}
[[ "${OCM_ACCOUNT_DNS_BUDGET_SECONDS}" =~ ^[1-9][0-9]*$ ]] || OCM_ACCOUNT_DNS_BUDGET_SECONDS=12
OCM_ACCOUNT_DNS_RESOLV_CONF=${OCM_ACCOUNT_DNS_RESOLV_CONF:-/etc/resolv.conf}
# A name every Kubernetes pod resolves the same way, used as the control that separates
# a resolver failing for everything from one failing only for the OCM API. It is fixed
# and says nothing about this cluster or this job.
OCM_ACCOUNT_DNS_CONTROL_NAME="kubernetes.default.svc.cluster.local"
OCM_ACCOUNT_DNS_DEADLINE_MS=0
# Collection state. It is declared here and reset again when a collection starts, so
# the collection is self-contained rather than dependent on being reached only once.
ocm_account_dns_probes=()
# True once a probe has been skipped because the shared budget ran out, which is what
# tells a reader that the collection is incomplete rather than simply quick.
ocm_account_dns_budget_exhausted="false"

# Milliseconds since the epoch, falling back to whole seconds where %N is unsupported.
ocm_account_dns_now_ms() {
    local now
    now=$(date +%s%3N 2>/dev/null) || now=""
    if [[ "${now}" =~ ^[0-9]+$ ]]; then
        echo "${now}"
        return 0
    fi
    now=$(date +%s 2>/dev/null) || now=""
    [[ "${now}" =~ ^[0-9]+$ ]] || now=0
    echo $(( now * 1000 ))
}

# Seconds the next probe may take: what it asked for, or whatever is left of the shared
# budget, whichever is smaller. Zero means the budget is gone and the probe is skipped.
ocm_account_dns_probe_seconds() {
    local wanted="${1}" now_ms left_ms allowed
    now_ms=$(ocm_account_dns_now_ms)
    left_ms=$(( OCM_ACCOUNT_DNS_DEADLINE_MS - now_ms ))
    if (( left_ms <= 0 )); then
        echo 0
        return 0
    fi
    allowed=$(( left_ms / 1000 ))
    (( allowed <= wanted )) || allowed=${wanted}
    echo "${allowed}"
}

# Append one probe result. Every argument is a literal from this file apart from the
# duration, which is checked to be a number, so the JSON below cannot carry anything
# that was read from the environment.
ocm_account_dns_record_probe() {
    local target="${1}" method="${2}" outcome="${3}" duration_ms="${4}"
    [[ "${duration_ms}" =~ ^[0-9]+$ ]] || duration_ms=0
    [[ "${outcome}" != "skipped-budget-exhausted" ]] || ocm_account_dns_budget_exhausted="true"
    ocm_account_dns_probes+=("$(printf '    {"target": "%s", "method": "%s", "outcome": "%s", "duration_ms": %s}' \
        "${target}" "${method}" "${outcome}" "${duration_ms}")")
}

# The first nameserver this pod is configured with. It is used only as an argument to
# the probes below and is never printed or published; the only thing derived from it
# that reaches the artifact is whether there was one at all.
ocm_account_dns_resolver_address() {
    local resolver=""
    if [[ -r "${OCM_ACCOUNT_DNS_RESOLV_CONF}" ]]; then
        resolver=$(awk '$1 == "nameserver" && NF >= 2 { print $2; exit }' "${OCM_ACCOUNT_DNS_RESOLV_CONF}" 2>/dev/null) || resolver=""
    fi
    # Accept only a literal address, so that reaching the resolver can never itself
    # depend on a name lookup.
    [[ "${resolver}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ \
        || "${resolver}" =~ ^[0-9A-Fa-f]{0,4}(:[0-9A-Fa-f]{0,4}){2,7}$ ]] || resolver=""
    echo "${resolver}"
}

# Summarise the configured resolv.conf as counts and known option values. Addresses and
# search domains are counted, never copied; an option this function does not know, or
# cannot parse, is counted in "other_option_count" and its text is dropped. The search
# count is every entry the file lists, which is not necessarily the list a resolver
# would end up using, because resolv.conf takes the last "search" or "domain" line.
ocm_account_dns_resolv_conf_json() {
    local present="false" nameservers=0 searches=0 ndots="null" query_timeout="null" attempts="null"
    local rotate="false" single_request="false" use_vc="false" edns0="false" trust_ad="false"
    local other_options=0 option value
    local -a fields

    if [[ -r "${OCM_ACCOUNT_DNS_RESOLV_CONF}" ]]; then
        present="true"
        # The "|| (( ${#fields[@]} > 0 ))" keeps a final line that has no trailing
        # newline, which plain "read" would otherwise discard.
        while read -r -a fields || (( ${#fields[@]} > 0 )); do
            (( ${#fields[@]} > 0 )) || continue
            case "${fields[0]}" in
            '#'*|';'*)
                ;;
            nameserver)
                (( ${#fields[@]} < 2 )) || nameservers=$(( nameservers + 1 ))
                ;;
            search)
                searches=$(( searches + ${#fields[@]} - 1 ))
                ;;
            domain)
                (( ${#fields[@]} < 2 )) || searches=$(( searches + 1 ))
                ;;
            options)
                for option in "${fields[@]:1}"; do
                    value="${option#*:}"
                    case "${option}" in
                    ndots:*)
                        if [[ "${value}" =~ ^[0-9]+$ ]]; then ndots="${value}"; else other_options=$(( other_options + 1 )); fi
                        ;;
                    timeout:*)
                        if [[ "${value}" =~ ^[0-9]+$ ]]; then query_timeout="${value}"; else other_options=$(( other_options + 1 )); fi
                        ;;
                    attempts:*)
                        if [[ "${value}" =~ ^[0-9]+$ ]]; then attempts="${value}"; else other_options=$(( other_options + 1 )); fi
                        ;;
                    rotate)
                        rotate="true"
                        ;;
                    single-request|single-request-reopen)
                        single_request="true"
                        ;;
                    use-vc)
                        use_vc="true"
                        ;;
                    edns0)
                        edns0="true"
                        ;;
                    trust-ad)
                        trust_ad="true"
                        ;;
                    *)
                        other_options=$(( other_options + 1 ))
                        ;;
                    esac
                done
                ;;
            *)
                ;;
            esac
        done < "${OCM_ACCOUNT_DNS_RESOLV_CONF}"
    fi

    printf '{"present": %s, "nameserver_count": %s, "search_domain_count": %s, "ndots": %s, "timeout": %s, "attempts": %s, "rotate": %s, "single_request": %s, "use_vc": %s, "edns0": %s, "trust_ad": %s, "other_option_count": %s}' \
        "${present}" "${nameservers}" "${searches}" "${ndots}" "${query_timeout}" "${attempts}" \
        "${rotate}" "${single_request}" "${use_vc}" "${edns0}" "${trust_ad}" "${other_options}"
}

# The OCM API host this step logs in to, mapped from OCM_LOGIN_ENV the same way the
# rosa-sts-oidc-config-create step already maps it. The value is only ever a probe
# argument; the artifact calls it "ocm-api".
ocm_account_dns_target_host() {
    case "${OCM_LOGIN_ENV:-staging}" in
    production|prod)
        echo "api.openshift.com"
        ;;
    integration|int)
        echo "api.integration.openshift.com"
        ;;
    staging|stage)
        echo "api.stage.openshift.com"
        ;;
    # Staging is this step's default environment, so it is also the fallback here.
    *)
        echo "api.stage.openshift.com"
        ;;
    esac
}

# Resolve ${2} through the system (glibc/NSS) resolver and record one allowlisted
# outcome. The lookup's output and its standard error are discarded unread. Note that
# the client that failed is a Go binary, which normally uses Go's own resolver, so
# "resolved" here does not establish that that client would have resolved the name.
ocm_account_dns_system_probe() {
    local alias_name="${1}" host="${2}" wanted="${3}"
    local allowed started_ms status=0 outcome
    allowed=$(ocm_account_dns_probe_seconds "${wanted}")
    started_ms=$(ocm_account_dns_now_ms)
    if (( allowed <= 0 )); then
        outcome="skipped-budget-exhausted"
    elif ! command -v getent >/dev/null 2>&1 || ! command -v timeout >/dev/null 2>&1; then
        outcome="skipped-no-tool"
    else
        timeout -k 1 "${allowed}" getent ahosts "${host}" >/dev/null 2>&1 || status=$?
        case "${status}" in
        0)        outcome="resolved" ;;
        2)        outcome="not-resolved" ;;
        124|137)  outcome="lookup-timed-out" ;;
        *)        outcome="lookup-failed" ;;
        esac
    fi
    ocm_account_dns_record_probe "${alias_name}" "system-lookup" "${outcome}" \
        "$(( $(ocm_account_dns_now_ms) - started_ms ))"
}

# Query ${4} explicitly over ${3} for ${2}, so that a resolver that answers over TCP but
# not over UDP can be told apart from one that does not answer at all. The resolver
# address, the query and the answer stay inside this function.
ocm_account_dns_resolver_probe() {
    local alias_name="${1}" host="${2}" transport="${3}" resolver="${4}" wanted="${5}"
    local allowed started_ms status=0 answer outcome
    local -a dig_args
    allowed=$(ocm_account_dns_probe_seconds "${wanted}")
    started_ms=$(ocm_account_dns_now_ms)
    if (( allowed <= 0 )); then
        outcome="skipped-budget-exhausted"
    elif [[ -z "${resolver}" ]]; then
        outcome="skipped-no-resolver-address"
    elif ! command -v dig >/dev/null 2>&1 || ! command -v timeout >/dev/null 2>&1; then
        outcome="skipped-no-tool"
    else
        dig_args=("+time=${allowed}" "+tries=1" "+short")
        [[ "${transport}" != "tcp" ]] || dig_args+=("+tcp")
        answer=$(timeout -k 1 "${allowed}" dig "${dig_args[@]}" "@${resolver}" "${host}" 2>/dev/null) || status=$?
        if (( status == 124 || status == 137 )); then
            outcome="lookup-timed-out"
        elif (( status != 0 )); then
            outcome="lookup-failed"
        elif [[ -n "${answer}" ]]; then
            outcome="resolved"
        else
            outcome="not-resolved"
        fi
    fi
    ocm_account_dns_record_probe "${alias_name}" "resolver-${transport}" "${outcome}" \
        "$(( $(ocm_account_dns_now_ms) - started_ms ))"
}

# Control: can this pod route to the resolver it is configured with at all? Only whether
# a route was found is recorded, never the route or the address.
ocm_account_dns_route_probe() {
    local resolver="${1}" wanted="${2}"
    local allowed started_ms status=0 outcome
    allowed=$(ocm_account_dns_probe_seconds "${wanted}")
    started_ms=$(ocm_account_dns_now_ms)
    if (( allowed <= 0 )); then
        outcome="skipped-budget-exhausted"
    elif [[ -z "${resolver}" ]]; then
        outcome="skipped-no-resolver-address"
    elif ! command -v ip >/dev/null 2>&1 || ! command -v timeout >/dev/null 2>&1; then
        outcome="skipped-no-tool"
    else
        timeout -k 1 "${allowed}" ip route get "${resolver}" >/dev/null 2>&1 || status=$?
        case "${status}" in
        0)        outcome="route-present" ;;
        2)        outcome="no-route" ;;
        124|137)  outcome="route-timed-out" ;;
        *)        outcome="route-failed" ;;
        esac
    fi
    ocm_account_dns_record_probe "configured-resolver" "route-lookup" "${outcome}" \
        "$(( $(ocm_account_dns_now_ms) - started_ms ))"
}

# Control: is the pod's network usable when no name has to be resolved? The target is
# taken from the in-cluster API environment and is used only if it is already a literal
# address, which both keeps the probe free of DNS and keeps a name out of this code.
ocm_account_dns_tcp_probe() {
    local alias_name="${1}" address="${2}" port="${3}" wanted="${4}"
    local allowed started_ms status=0 outcome
    allowed=$(ocm_account_dns_probe_seconds "${wanted}")
    started_ms=$(ocm_account_dns_now_ms)
    if (( allowed <= 0 )); then
        outcome="skipped-budget-exhausted"
    elif [[ ! "${port}" =~ ^[0-9]+$ ]]; then
        outcome="skipped-no-target"
    elif [[ ! "${address}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ \
        && ! "${address}" =~ ^[0-9A-Fa-f]{0,4}(:[0-9A-Fa-f]{0,4}){2,7}$ ]]; then
        outcome="skipped-no-target"
    elif ! command -v timeout >/dev/null 2>&1; then
        outcome="skipped-no-tool"
    else
        # Defence in depth: the child turns tracing off as its first command, so an
        # inherited SHELLOPTS cannot echo even the bare "exec" of the connection. The
        # address is a redirection word, which bash does not trace today, and the
        # child's own connection diagnostic is discarded below.
        timeout -k 1 "${allowed}" bash -c 'set +x; exec 3<>/dev/tcp/"${1}"/"${2}"' \
            _ "${address}" "${port}" >/dev/null 2>&1 || status=$?
        case "${status}" in
        0)        outcome="connected" ;;
        124|137)  outcome="connect-timed-out" ;;
        # Refused, unreachable, or a shell built without network redirections.
        *)        outcome="connect-failed" ;;
        esac
    fi
    ocm_account_dns_record_probe "${alias_name}" "tcp-connect-no-dns" "${outcome}" \
        "$(( $(ocm_account_dns_now_ms) - started_ms ))"
}

# Write ${ARTIFACT_DIR}/ocm-account-dns.json when ${1} holds a resolver I/O timeout from
# the account lookup. Any other failure, and any success, is left entirely alone. Call
# this in a context where a failure inside it cannot fail the step.
ocm_account_dns_collect_evidence() {
    local stderr_file="${1:-}"
    local started_ms elapsed_ms resolver resolv_conf_json target_host
    local index last

    # Disable tracing for everything this function reaches. The probes below take the
    # configured resolver address, the OCM API host and the in-cluster API address as
    # command arguments, and under "set -x" the shell would echo each of them into the
    # step log however carefully the artifact is written. "local -" makes the option
    # change local to this function, so bash restores the caller's tracing state on
    # whichever of the returns below is taken, and the nested helpers stay covered
    # whether or not the caller also enabled functrace. Tracing is therefore back on
    # for the ERR cleanup trap and the gather it runs.
    local -
    set +x

    [[ -n "${ARTIFACT_DIR:-}" && -d "${ARTIFACT_DIR}" ]] || return 0
    [[ -n "${stderr_file}" && -f "${stderr_file}" ]] || return 0
    grep -qE "${OCM_ACCOUNT_DNS_IO_TIMEOUT_PATTERN}" "${stderr_file}" 2>/dev/null || return 0

    log "OCM account lookup failed to resolve a name within the resolver timeout; collecting bounded DNS evidence."

    ocm_account_dns_probes=()
    ocm_account_dns_budget_exhausted="false"
    started_ms=$(ocm_account_dns_now_ms)
    OCM_ACCOUNT_DNS_DEADLINE_MS=$(( started_ms + OCM_ACCOUNT_DNS_BUDGET_SECONDS * 1000 ))
    resolver=$(ocm_account_dns_resolver_address)
    resolv_conf_json=$(ocm_account_dns_resolv_conf_json)
    target_host=$(ocm_account_dns_target_host)

    # The requested seconds below add up to the 12-second budget used in CI; whichever
    # probes are reached first get the time, and the rest record a skip.
    ocm_account_dns_system_probe   "ocm-api"        "${target_host}" 3
    ocm_account_dns_resolver_probe "ocm-api"        "${target_host}" udp "${resolver}" 2
    ocm_account_dns_resolver_probe "ocm-api"        "${target_host}" tcp "${resolver}" 2
    ocm_account_dns_system_probe   "in-cluster-dns" "${OCM_ACCOUNT_DNS_CONTROL_NAME}" 2
    ocm_account_dns_resolver_probe "in-cluster-dns" "${OCM_ACCOUNT_DNS_CONTROL_NAME}" udp "${resolver}" 1
    ocm_account_dns_route_probe    "${resolver}" 1
    ocm_account_dns_tcp_probe      "in-cluster-api" "${KUBERNETES_SERVICE_HOST:-}" "${KUBERNETES_SERVICE_PORT:-}" 1

    elapsed_ms=$(( $(ocm_account_dns_now_ms) - started_ms ))
    (( elapsed_ms >= 0 )) || elapsed_ms=0

    {
        echo '{'
        echo '  "schema": "rosa-cluster-wait-ready-cluster/ocm-account-dns/v1",'
        printf '  "collected_at": "%s",\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)"
        echo '  "collected_by": "rosa-cluster-wait-ready-cluster, OCM account lookup",'
        echo '  "trigger": "account-lookup-dns-io-timeout",'
        printf '  "budget_seconds": %s,\n' "${OCM_ACCOUNT_DNS_BUDGET_SECONDS}"
        printf '  "elapsed_ms": %s,\n' "${elapsed_ms}"
        printf '  "budget_exhausted": %s,\n' "${ocm_account_dns_budget_exhausted}"
        echo '  "disclosure": "Fixed outcome labels, counts, resolver option values, flags and durations only. Probe targets are aliases; no host name, resolver address, search domain, command output, standard error or identifier is recorded here.",'
        echo '  "targets": {'
        echo '    "ocm-api": "the OCM API endpoint this step logs in to",'
        echo '    "in-cluster-dns": "a fixed in-cluster name, as a control for the resolver itself",'
        echo '    "configured-resolver": "the first nameserver configured for this pod",'
        echo '    "in-cluster-api": "the in-cluster API address from the pod environment, reached without DNS"'
        echo '  },'
        printf '  "resolv_conf": %s,\n' "${resolv_conf_json}"
        echo '  "probes": ['
        last=$(( ${#ocm_account_dns_probes[@]} - 1 ))
        for index in "${!ocm_account_dns_probes[@]}"; do
            if (( index < last )); then
                printf '%s,\n' "${ocm_account_dns_probes[index]}"
            else
                printf '%s\n' "${ocm_account_dns_probes[index]}"
            fi
        done
        echo '  ]'
        echo '}'
    } > "${ARTIFACT_DIR}/ocm-account-dns.json" 2>/dev/null || return 0

    log "Bounded OCM account DNS evidence saved to ${ARTIFACT_DIR}/ocm-account-dns.json"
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
# The account lookup is unchanged: the same single read-only call, the same pipeline,
# still no retry, and still the only thing that decides whether this step continues.
# Its standard error is captured so that a resolver I/O timeout can be recognised, then
# re-emitted to this step's standard error, and is never written to an artifact.
#
# None of the lines added here takes a host name, an address or a credential as an
# argument, so under "set -x" they echo a temporary path and an exit status and nothing
# more. Every value that must never be echoed is handled inside the collection, which
# turns tracing off for itself and hands it straight back; see its definition above.
ocm_account_lookup_stderr=$(mktemp)
ocm_account_lookup_status=0
AWS_ACCOUNT_ID=$(rosa whoami --output json 2>"${ocm_account_lookup_stderr}" | jq -r '."AWS Account ID"') \
  || ocm_account_lookup_status=$?
cat "${ocm_account_lookup_stderr}" >&2 || true
if (( ocm_account_lookup_status != 0 )); then
  # Collected before the ERR trap's gather runs, and only for a resolver I/O timeout.
  # A failure in here cannot fail the step.
  ocm_account_dns_collect_evidence "${ocm_account_lookup_stderr}" || true
  rm -f "${ocm_account_lookup_stderr}"
  # Re-raise the lookup's own exit status, so errexit, the ERR cleanup trap and this
  # step's exit code behave exactly as they did before the evidence collection existed.
  ( exit "${ocm_account_lookup_status}" )
fi
rm -f "${ocm_account_lookup_stderr}"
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
