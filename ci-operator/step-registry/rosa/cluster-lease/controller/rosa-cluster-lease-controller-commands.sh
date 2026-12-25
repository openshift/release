#!/bin/bash

set +x
set -o nounset
set -o errexit
set -o pipefail

log(){
    echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

ocm_login() {
    local target_env="$1" attempt exit_code
    local -a credentials
    if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
        credentials=(--client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}")
    elif [[ -n "${OCM_TOKEN}" ]]; then
        credentials=(--token "${OCM_TOKEN}")
    else
        return 1
    fi

    for attempt in 1 2 3; do
        if ocm login --url "${target_env}" "${credentials[@]}" > /dev/null 2>&1; then
            CURRENT_OCM_ENV="${target_env}"
            return 0
        else
            exit_code=$?
        fi
        if [[ "${attempt}" -eq 3 ]]; then
            return "${exit_code}"
        fi
        sleep 10
    done
}

ocm_authenticate() {
    SSO_CLIENT_ID=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-id" 2>/dev/null || true)
    SSO_CLIENT_SECRET=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-secret" 2>/dev/null || true)
    OCM_TOKEN=$(cat "${CLUSTER_PROFILE_DIR}/ocm-token" 2>/dev/null || true)
    CURRENT_OCM_ENV=""
    ocm_login "${OCM_LOGIN_ENV}"
}

ocm_ensure_env() {
    local target_env="$1"
    if [[ "${CURRENT_OCM_ENV}" == "${target_env}" ]]; then
        return 0
    fi
    ocm_login "${target_env}"
}

# Seconds elapsed since an RFC3339 error-at stamp, measured against the clock at
# call time. Health checking earlier in the same reconcile stamps error-at with
# the clock at that moment, which on a long run is well after NOW_EPOCH was
# captured. Ageing such a stamp against the reconciliation start time reports a
# negative age ("in error for -93m, threshold is 60m") and leaves the comparison
# below meaningless. An unparseable stamp keeps the established fall-through to
# epoch 0, which ages the cluster out immediately.
error_age_seconds() {
    local error_at="$1" error_epoch
    error_epoch=$(date -d "${error_at}" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "${error_at}" +%s 2>/dev/null || echo "0")
    echo "$(( $(date +%s) - error_epoch ))"
}

if [[ "${BASH_SOURCE[0]:-$0}" != "$0" ]]; then
    return 0
fi

PROVISION_STATE=unknown
PROVISION_ATTEMPT=0
PROVISION_LOOKUP=not_attempted
PROVISION_STARTED=${SECONDS}

record_provisioning_outcome() {
    local outcome="$1"
    if [[ -n "${ARTIFACT_DIR:-}" ]]; then
        printf '{"outcome":"%s","state":"%s","attempts":%d,"elapsed_seconds":%d,"lookup":"%s"}\n' \
            "${outcome}" "${PROVISION_STATE}" "${PROVISION_ATTEMPT}" \
            "$((SECONDS - PROVISION_STARTED))" "${PROVISION_LOOKUP}" \
            2>/dev/null >> "${ARTIFACT_DIR}/provisioning-outcomes.jsonl" || true
    fi
}

cancel_provisioning() {
    trap '' TERM INT
    printf 'Controller cancelled; no further operations will be started.\n' >&2 || true
    record_provisioning_outcome cancelled
    exit "$1"
}

trap 'cancel_provisioning 143' TERM
trap 'cancel_provisioning 130' INT

LEASE_NAMESPACE="${LEASE_NAMESPACE:-rosa-cluster-lease}"
LEASE_HOST_KUBECONFIG="/etc/rosa-cluster-lease-manager/kubeconfig"
OCM_LOGIN_ENV="${OCM_LOGIN_ENV:-staging}"
AUTOSCALING_ENABLED="${AUTOSCALING_ENABLED:-}"
METRICS_URL="${METRICS_URL:-}"
STALE_LEASE_HOURS="${STALE_LEASE_HOURS:-1}"
ERROR_REPLACE_HOURS="${ERROR_REPLACE_HOURS:-1}"
MAX_CLUSTER_AGE_HOURS="${MAX_CLUSTER_AGE_HOURS:-0}"
REFRESH_DAY="${REFRESH_DAY:-6}"
MAX_REFRESH_PER_RUN="${MAX_REFRESH_PER_RUN:-2}"
DRY_RUN="${DRY_RUN:-false}"

# The managed operator ClusterPackages expected on every lease cluster. Used to
# detect a cluster that is ready but missing an expected package (the controller
# owns this check now that the health job is report-only). Overridable per run via
# the rosa-cluster-lease-config keys expected-clusterpackages-<type> or
# expected-clusterpackages.
CP_KNOWN_PACKAGES="configure-alertmanager-operator managed-node-metadata-operator managed-upgrade-operator ocm-agent-operator osd-metrics-exporter rbac-permissions-operator route-monitor-operator splunk-forwarder-operator"

if [[ ! -f "${LEASE_HOST_KUBECONFIG}" ]]; then
    log "ERROR: Lease host kubeconfig not found at ${LEASE_HOST_KUBECONFIG}"
    exit 1
fi

lease_oc() {
    oc --kubeconfig="${LEASE_HOST_KUBECONFIG}" "$@"
}

dry_run_guard() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        log "DRY RUN: $*"
        return 0
    fi
    return 1
}

# Admission: verify dedicated-admins RBAC is propagated before a cluster
# becomes available. Returns 0 if ready, 1 if not. Minimal check reused for
# newly provisioned leases and for provisioning promotion.
admit_cluster() {
    local cluster_id="$1" ocm_env="$2" admission_kubeconfig
    admission_kubeconfig=$(mktemp)
    trap 'rm -f "${admission_kubeconfig}"; trap - RETURN' RETURN
    if ! ocm get "/api/clusters_mgmt/v1/clusters/${cluster_id}/credentials" 2>/dev/null \
        | jq -r '.kubeconfig // empty' > "${admission_kubeconfig}" 2>/dev/null \
        || [[ ! -s "${admission_kubeconfig}" ]]; then
        return 1
    fi
    if ! oc auth can-i create configmaps --as=dedicated-admin-check --as-group=dedicated-admins \
        -n dedicated-admin --request-timeout=15s --kubeconfig="${admission_kubeconfig}" 2>/dev/null | grep -qx "yes"; then
        return 1
    fi
    return 0
}

# Transition a lease ConfigMap's status with optimistic concurrency. The caller
# passes the full updated object, built from the ConfigMap it inspected, so it
# still carries that object's resourceVersion. `oc replace` then fails if a
# concurrent checkout (which also uses replace) claimed the lease after we read
# it, cancelling the transition instead of silently overwriting an active
# checkout. Returns non-zero on conflict or error without changing anything.
cas_replace_lease() {
    echo "$1" | lease_oc replace -n "${LEASE_NAMESPACE}" -f - >/dev/null 2>&1
}

yaml_item_to_json() {
    (( $# == 0 )) && return
    jq -cn --args '
        $ARGS.positional as $fields
        | reduce range(0; $fields | length; 2) as $index
            ({}; . + {($fields[$index]): $fields[$index + 1]})
    ' -- "$@"
}

parse_yaml_list() {
    local line key value have_item=false
    local -a fields=()

    while IFS= read -r line || [[ -n "${line}" ]]; do
        # Ignore blank lines and full-line comments.
        value="${line#"${line%%[![:space:]]*}"}"
        [[ -z "${value}" || "${value}" == \#* ]] && continue

        if [[ "${line}" =~ ^[[:space:]]*-[[:space:]]+([[:alnum:]_][[:alnum:]_-]*):[[:space:]]*(.*)$ ]]; then
            if [[ "${have_item}" == "true" ]]; then
                if ! yaml_item_to_json "${fields[@]}"; then
                    return 1
                fi
            fi
            fields=()
            have_item=true
            key="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
        elif [[ "${have_item}" == "true" && "${line}" =~ ^[[:space:]]+([[:alnum:]_][[:alnum:]_-]*):[[:space:]]*(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
        else
            echo "ERROR: Unexpected autoscaling configuration line: ${line}" >&2
            return 1
        fi

        # These ConfigMap values intentionally support only scalar strings.
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        if (( ${#value} >= 2 )) && [[ "${value:0:1}" == '"' && "${value: -1}" == '"' ]]; then
            value="${value:1:${#value}-2}"
        fi
        fields+=("${key}" "${value}")
    done

    if [[ "${have_item}" == "true" ]]; then
        if ! yaml_item_to_json "${fields[@]}"; then
            return 1
        fi
    fi
}

METRICS_TOKEN=""
METRICS_AVAILABLE=""

init_metrics_client() {
    local thanos_host trusted_metrics_origin

    if ! thanos_host=$(lease_oc get route thanos-querier -n openshift-monitoring -o jsonpath='{.spec.host}' 2>/dev/null) \
        || [[ -z "${thanos_host}" ]]; then
        log "ERROR: Cannot discover the hosted-mgmt thanos-querier route"
        return 1
    fi
    trusted_metrics_origin="https://${thanos_host}"

    if [[ -z "${METRICS_URL}" ]]; then
        METRICS_URL="https://${thanos_host}/api/v1/query"
    elif [[ "${METRICS_URL}" != "${trusted_metrics_origin}"/* ]]; then
        log "ERROR: METRICS_URL must use the discovered hosted-mgmt Thanos HTTPS origin"
        return 1
    fi

    if ! METRICS_TOKEN=$(lease_oc whoami -t 2>/dev/null) || [[ -z "${METRICS_TOKEN}" ]]; then
        log "ERROR: Cannot obtain the lease manager token for metrics queries"
        return 1
    fi
}

# One-shot probe for the whole run: confirm the controller can reach Thanos and
# that the lease label series the scale signal depends on are actually exposed
# (kube-state-metrics must allowlist the rosa-cluster-lease configmap labels, the
# same series the Grafana dashboard reads). Sets METRICS_AVAILABLE. The scale
# decision degrades to local ConfigMap counts when this is false; a metrics
# outage never aborts the reconcile.
probe_metrics_available() {
    METRICS_AVAILABLE=false
    if ! init_metrics_client; then
        log "WARNING: metrics client unavailable; autoscaling will use local ConfigMap counts (no windowed utilization)"
        return
    fi
    # Only the exit status matters here -- a successful query proves the lease
    # label series are present; the count value itself is unused.
    if ! prometheus_query "count(kube_configmap_labels{namespace=\"${LEASE_NAMESPACE}\", label_rosa_cluster_lease_managed=\"true\"})" >/dev/null 2>&1; then
        log "WARNING: lease label metrics are not queryable (kube-state-metrics allowlist?); autoscaling will use local ConfigMap counts"
        return
    fi
    METRICS_AVAILABLE=true
    log "Metrics available; autoscaling windowed utilization enabled"
}

prometheus_query() {
    local query="$1" response value

    if [[ -z "${METRICS_TOKEN}" ]]; then
        init_metrics_client || return 1
    fi

    # partial_response=false makes Thanos fail the request (rather than return a
    # partial "success") when a store is unavailable, so an incomplete result can
    # never slip through and authorize a destructive scale-down. --fail then turns
    # that into a non-zero curl exit here.
    if ! response=$(curl --fail --silent --show-error --retry 2 \
        --connect-timeout 10 --max-time 30 \
        --header "Authorization: Bearer ${METRICS_TOKEN}" \
        --get --data-urlencode "query=${query}" \
        --data-urlencode "partial_response=false" "${METRICS_URL}"); then
        log "ERROR: Metrics query failed"
        return 1
    fi

    # Second guard: reject any response carrying warnings. Thanos reports an
    # incomplete answer with a non-empty .warnings array even when .status is
    # "success", so treating a warned result as valid could under-count in-use
    # leases and wrongly authorize scale-down.
    if echo "${response}" | jq -e '(.warnings // []) | length > 0' >/dev/null 2>&1; then
        log "ERROR: Metrics query returned warnings (possible partial result); rejecting"
        return 1
    fi

    if ! value=$(echo "${response}" | jq -er '
        select(.status == "success")
        | .data.result
        | select(length == 1)
        | .[0].value[1]
        | select(test("^[0-9]+([.][0-9]+)?$"))
    '); then
        log "ERROR: Metrics query returned no single numeric result"
        return 1
    fi

    echo "${value}"
}

query_pool_utilization() {
    local type="$1" env="$2" window="$3" query

    query='max_over_time((100 * ((count by (label_rosa_cluster_lease_type, label_rosa_cluster_lease_env) (max by (configmap, label_rosa_cluster_lease_type, label_rosa_cluster_lease_env, label_rosa_cluster_lease_status) (kube_configmap_labels{namespace="'"${LEASE_NAMESPACE}"'", label_rosa_cluster_lease_managed="true", label_rosa_cluster_lease_type="'"${type}"'", label_rosa_cluster_lease_env="'"${env}"'", label_rosa_cluster_lease_status="in-use"}))) or (count by (label_rosa_cluster_lease_type, label_rosa_cluster_lease_env) (max by (configmap, label_rosa_cluster_lease_type, label_rosa_cluster_lease_env, label_rosa_cluster_lease_status) (kube_configmap_labels{namespace="'"${LEASE_NAMESPACE}"'", label_rosa_cluster_lease_managed="true", label_rosa_cluster_lease_type="'"${type}"'", label_rosa_cluster_lease_env="'"${env}"'", label_rosa_cluster_lease_status=~"available|in-use"})) * 0)) / count by (label_rosa_cluster_lease_type, label_rosa_cluster_lease_env) (max by (configmap, label_rosa_cluster_lease_type, label_rosa_cluster_lease_env, label_rosa_cluster_lease_status) (kube_configmap_labels{namespace="'"${LEASE_NAMESPACE}"'", label_rosa_cluster_lease_managed="true", label_rosa_cluster_lease_type="'"${type}"'", label_rosa_cluster_lease_env="'"${env}"'", label_rosa_cluster_lease_status=~"available|in-use"})) )['"${window}"':30s])'

    prometheus_query "${query}"
}

float_greater_or_equal() {
    awk -v left="$1" -v right="$2" 'BEGIN { exit !(left >= right) }'
}

float_less_or_equal() {
    awk -v left="$1" -v right="$2" 'BEGIN { exit !(left <= right) }'
}

float_max() {
    awk -v left="$1" -v right="$2" 'BEGIN { if (left > right) print left; else print right }'
}

is_supported_cluster_type() {
    case "$1" in
        classic-sts|osd-aws|osd-gcp) return 0 ;;
        *) return 1 ;;
    esac
}

report_pool_status() {
    local actual_cms="$1" rows type env total available in_use provisioning error_count maintenance retiring other

    if ! rows=$(echo "${actual_cms}" | jq -r '
        [.items[] | {
            type: (.metadata.labels["rosa-cluster-lease/type"] // "unknown"),
            env: (.metadata.labels["rosa-cluster-lease/env"] // "unknown"),
            status: (.metadata.labels["rosa-cluster-lease/status"] // "unknown")
        }]
        | group_by([.type, .env])[]
        | . as $pool
        | [
            $pool[0].type,
            $pool[0].env,
            ($pool | length),
            ([$pool[] | select(.status == "available")] | length),
            ([$pool[] | select(.status == "in-use")] | length),
            ([$pool[] | select(.status == "provisioning")] | length),
            ([$pool[] | select(.status == "error")] | length),
            ([$pool[] | select(.status == "maintenance")] | length),
            ([$pool[] | select(.status == "retiring")] | length),
            ([$pool[] | select(
                .status != "available"
                and .status != "in-use"
                and .status != "provisioning"
                and .status != "error"
                and .status != "maintenance"
                and .status != "retiring"
            )] | length)
        ]
        | @tsv
    '); then
        log "WARNING: Failed to summarize the current lease pool status"
        return 1
    fi

    echo "" >> "${REPORT}"
    echo "=== Current Pool Status ===" >> "${REPORT}"
    if [[ -z "${rows}" ]]; then
        log "POOL STATUS: no managed leases"
        echo "No managed leases" >> "${REPORT}"
        return
    fi

    while IFS=$'\t' read -r type env total available in_use provisioning error_count maintenance retiring other; do
        log "POOL STATUS: ${type}/${env} total=${total} available=${available} in-use=${in_use} provisioning=${provisioning} error=${error_count} maintenance=${maintenance} retiring=${retiring} other=${other}"
        printf '%s/%s total=%s available=%s in-use=%s provisioning=%s error=%s maintenance=%s retiring=%s other=%s\n' \
            "${type}" "${env}" "${total}" "${available}" "${in_use}" "${provisioning}" \
            "${error_count}" "${maintenance}" "${retiring}" "${other}" >> "${REPORT}"
    done <<< "${rows}"
}

# Validate the autoscaling pool policies without touching live inventory, so a
# malformed configuration is rejected in Phase 1, before any destructive phase
# runs. Only the capacity calculation (which needs live counts) is deferred to
# build_autoscaling_desired, which also calls this as a safeguard.
validate_autoscaling_pools() {
    local pools_jsonl="$1"
    local pool_json prefix type env region version machine_type
    local min_replicas max_replicas up_threshold down_threshold up_window down_window

    if ! echo "${pools_jsonl}" | jq -s -e '
        length > 0
        and all(.[];
            (. | type == "object")
            and (.type | type == "string")
            and (.env | type == "string")
            and (.["name-prefix"] | type == "string")
        )
    ' >/dev/null 2>&1; then
        log "ERROR: autoscaling-pools is empty or invalid"
        return 1
    fi

    if [[ $(echo "${pools_jsonl}" | jq -s '[group_by(.type + "\u0000" + .env)[] | select(length > 1)] | length') -ne 0 ]]; then
        log "ERROR: autoscaling-pools contains duplicate (type, env) entries"
        return 1
    fi
    if [[ $(echo "${pools_jsonl}" | jq -s '[group_by(.["name-prefix"])[] | select(length > 1)] | length') -ne 0 ]]; then
        log "ERROR: autoscaling-pools contains duplicate name-prefix values"
        return 1
    fi

    while IFS= read -r pool_json; do
        [[ -z "${pool_json}" ]] && continue

        prefix=$(echo "${pool_json}" | jq -r '.["name-prefix"] // ""')
        type=$(echo "${pool_json}" | jq -r '.type // ""')
        env=$(echo "${pool_json}" | jq -r '.env // ""')
        region=$(echo "${pool_json}" | jq -r '.region // ""')
        version=$(echo "${pool_json}" | jq -r '.version // ""')
        machine_type=$(echo "${pool_json}" | jq -r '.["machine-type"] // ""')
        min_replicas=$(echo "${pool_json}" | jq -r '.["min-replicas"] // ""')
        max_replicas=$(echo "${pool_json}" | jq -r '.["max-replicas"] // ""')
        up_threshold=$(echo "${pool_json}" | jq -r '.["scale-up-threshold"] // ""')
        down_threshold=$(echo "${pool_json}" | jq -r '.["scale-down-threshold"] // ""')
        up_window=$(echo "${pool_json}" | jq -r '.["scale-up-window"] // "30m"')
        down_window=$(echo "${pool_json}" | jq -r '.["scale-down-window"] // "6h"')

        if ! is_supported_cluster_type "${type}"; then
            log "ERROR: Unsupported autoscaling cluster type for ${prefix}: ${type}"
            return 1
        fi
        if [[ ! "${prefix}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || (( ${#prefix} > 59 )); then
            log "ERROR: Invalid autoscaling name-prefix: ${prefix}"
            return 1
        fi
        if [[ ! "${type}" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] \
            || [[ ! "${env}" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] \
            || [[ ! "${region}" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] \
            || [[ -z "${version}" || -z "${machine_type}" ]]; then
            log "ERROR: Invalid autoscaling pool identity or cluster settings for ${prefix}"
            return 1
        fi
        if [[ ! "${min_replicas}" =~ ^[1-9][0-9]?$ || ! "${max_replicas}" =~ ^[1-9][0-9]?$ ]] \
            || (( min_replicas > max_replicas )); then
            log "ERROR: Invalid min/max replicas for ${type}/${env}: ${min_replicas}/${max_replicas}"
            return 1
        fi
        if [[ ! "${up_threshold}" =~ ^([1-9][0-9]?|100)$ || ! "${down_threshold}" =~ ^(0|[1-9][0-9]?)$ ]] \
            || (( down_threshold >= up_threshold )); then
            log "ERROR: Invalid utilization thresholds for ${type}/${env}: down=${down_threshold}, up=${up_threshold}"
            return 1
        fi
        if [[ ! "${up_window}" =~ ^[1-9][0-9]*[smhdwy]$ || ! "${down_window}" =~ ^[1-9][0-9]*[smhdwy]$ ]]; then
            log "ERROR: Invalid autoscaling window for ${type}/${env}: ${up_window}/${down_window}"
            return 1
        fi
    done <<< "${pools_jsonl}"
}

build_autoscaling_desired() {
    local pools_jsonl="$1" actual_cms="$2"
    local pool_json prefix type env region version machine_type
    local min_replicas max_replicas up_threshold down_threshold up_window down_window
    local current provisioning in_use usable current_utilization target action
    local live_actual_cms live_current live_in_use live_usable live_utilization
    local up_utilization down_utilization up_source reason replica name removal_count additions
    local removal_status selected_removals
    local scale_down_by_utilization
    local -a pool_member_names removable_names desired_pool_names
    local -A used_names remove_names

    # Reject malformed configuration before calculating anything. Phase 1 already
    # ran this before the destructive phases; repeating it keeps this function
    # correct if it is ever called directly.
    validate_autoscaling_pools "${pools_jsonl}" || return 1

    while IFS= read -r pool_json; do
        [[ -z "${pool_json}" ]] && continue

        prefix=$(echo "${pool_json}" | jq -r '.["name-prefix"] // ""')
        type=$(echo "${pool_json}" | jq -r '.type // ""')
        env=$(echo "${pool_json}" | jq -r '.env // ""')
        region=$(echo "${pool_json}" | jq -r '.region // ""')
        version=$(echo "${pool_json}" | jq -r '.version // ""')
        machine_type=$(echo "${pool_json}" | jq -r '.["machine-type"] // ""')
        min_replicas=$(echo "${pool_json}" | jq -r '.["min-replicas"] // ""')
        max_replicas=$(echo "${pool_json}" | jq -r '.["max-replicas"] // ""')
        up_threshold=$(echo "${pool_json}" | jq -r '.["scale-up-threshold"] // ""')
        down_threshold=$(echo "${pool_json}" | jq -r '.["scale-down-threshold"] // ""')
        up_window=$(echo "${pool_json}" | jq -r '.["scale-up-window"] // "30m"')
        down_window=$(echo "${pool_json}" | jq -r '.["scale-down-window"] // "6h"')

        current=$(echo "${actual_cms}" | jq --arg type "${type}" --arg env "${env}" '
            [.items[] | select(
                .metadata.labels["rosa-cluster-lease/type"] == $type
                and .metadata.labels["rosa-cluster-lease/env"] == $env
                and .metadata.labels["rosa-cluster-lease/status"] != "retiring"
            )] | length
        ')
        provisioning=$(echo "${actual_cms}" | jq --arg type "${type}" --arg env "${env}" '
            [.items[] | select(
                .metadata.labels["rosa-cluster-lease/type"] == $type
                and .metadata.labels["rosa-cluster-lease/env"] == $env
                and .metadata.labels["rosa-cluster-lease/status"] == "provisioning"
            )] | length
        ')
        in_use=$(echo "${actual_cms}" | jq --arg type "${type}" --arg env "${env}" '
            [.items[] | select(
                .metadata.labels["rosa-cluster-lease/type"] == $type
                and .metadata.labels["rosa-cluster-lease/env"] == $env
                and .metadata.labels["rosa-cluster-lease/status"] == "in-use"
            )] | length
        ')
        usable=$(echo "${actual_cms}" | jq --arg type "${type}" --arg env "${env}" '
            [.items[] | select(
                .metadata.labels["rosa-cluster-lease/type"] == $type
                and .metadata.labels["rosa-cluster-lease/env"] == $env
                and (
                    .metadata.labels["rosa-cluster-lease/status"] == "available"
                    or .metadata.labels["rosa-cluster-lease/status"] == "in-use"
                )
            )] | length
        ')

        target=${current}
        reason="within thresholds"
        scale_down_by_utilization=false
        if (( current < min_replicas )); then
            target=${min_replicas}
            reason="below minimum"
        elif (( provisioning > 0 )); then
            reason="provisioning in progress"
        elif (( usable == 0 )); then
            reason="no usable capacity; holding until health reconciliation"
        elif (( current > max_replicas )); then
            target=$((current - 1))
            reason="above maximum"
        else
            current_utilization=$(awk -v used="${in_use}" -v capacity="${usable}" 'BEGIN { printf "%.6f", 100 * used / capacity }')
            # Scale-up signal: the windowed peak when metrics are available, else
            # the instantaneous utilization from live ConfigMap counts. Adding
            # capacity is non-destructive, so the local fallback is safe and keeps
            # scale-up working through a metrics outage.
            if [[ "${METRICS_AVAILABLE}" == "true" ]] && up_utilization=$(query_pool_utilization "${type}" "${env}" "${up_window}"); then
                up_utilization=$(float_max "${up_utilization}" "${current_utilization}")
                up_source="peak ${up_window}"
            else
                up_utilization=${current_utilization}
                up_source="instantaneous (metrics unavailable)"
            fi
            if float_greater_or_equal "${up_utilization}" "${up_threshold}"; then
                if (( current < max_replicas )); then
                    target=$((current + 1))
                    reason="${up_source} utilization ${up_utilization}% >= ${up_threshold}%"
                else
                    reason="scale-up threshold reached but pool is at maximum"
                fi
            elif (( current == min_replicas )); then
                reason="below scale-up threshold and pool is at minimum"
            elif [[ "${METRICS_AVAILABLE}" != "true" ]]; then
                # Scale-down destroys real clusters, so it requires the windowed
                # signal and fails closed when metrics are unavailable.
                reason="scale-down held; windowed utilization unavailable"
            else
                if ! down_utilization=$(query_pool_utilization "${type}" "${env}" "${down_window}"); then
                    reason="scale-down held; windowed utilization query failed"
                else
                    down_utilization=$(float_max "${down_utilization}" "${current_utilization}")
                    if float_less_or_equal "${down_utilization}" "${down_threshold}"; then
                        target=$((current - 1))
                        scale_down_by_utilization=true
                        reason="peak ${down_window} utilization ${down_utilization}% <= ${down_threshold}%"
                    fi
                fi
            fi
        fi

        if (( target < current )); then
            if ! live_actual_cms=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null); then
                log "ERROR: Cannot refresh lease inventory before scale-down for ${type}/${env}"
                return 1
            fi
            live_current=$(echo "${live_actual_cms}" | jq --arg type "${type}" --arg env "${env}" '
                [.items[] | select(
                    .metadata.labels["rosa-cluster-lease/type"] == $type
                    and .metadata.labels["rosa-cluster-lease/env"] == $env
                    and .metadata.labels["rosa-cluster-lease/status"] != "retiring"
                )] | length
            ')
            if (( live_current != current )); then
                log "ERROR: Pool membership changed while evaluating ${type}/${env}; refusing to scale down"
                return 1
            fi
            live_in_use=$(echo "${live_actual_cms}" | jq --arg type "${type}" --arg env "${env}" '
                [.items[] | select(
                    .metadata.labels["rosa-cluster-lease/type"] == $type
                    and .metadata.labels["rosa-cluster-lease/env"] == $env
                    and .metadata.labels["rosa-cluster-lease/status"] == "in-use"
                )] | length
            ')
            live_usable=$(echo "${live_actual_cms}" | jq --arg type "${type}" --arg env "${env}" '
                [.items[] | select(
                    .metadata.labels["rosa-cluster-lease/type"] == $type
                    and .metadata.labels["rosa-cluster-lease/env"] == $env
                    and (
                        .metadata.labels["rosa-cluster-lease/status"] == "available"
                        or .metadata.labels["rosa-cluster-lease/status"] == "in-use"
                    )
                )] | length
            ')
            actual_cms=${live_actual_cms}
            if (( live_usable == 0 )); then
                target=${current}
                reason="no usable capacity in refreshed inventory; holding until health reconciliation"
            elif [[ "${scale_down_by_utilization}" == "true" ]]; then
                live_utilization=$(awk -v used="${live_in_use}" -v capacity="${live_usable}" 'BEGIN { printf "%.6f", 100 * used / capacity }')
                if ! float_less_or_equal "${live_utilization}" "${down_threshold}"; then
                    target=${current}
                    reason="refreshed utilization ${live_utilization}% > ${down_threshold}%; scale-down deferred"
                fi
            fi
        fi

        pool_member_names=()
        while IFS= read -r name; do
            [[ -n "${name}" ]] && pool_member_names+=("${name}")
        done < <(echo "${actual_cms}" | jq -r --arg type "${type}" --arg env "${env}" '
            [.items[] | select(
                .metadata.labels["rosa-cluster-lease/type"] == $type
                and .metadata.labels["rosa-cluster-lease/env"] == $env
                and .metadata.labels["rosa-cluster-lease/status"] != "retiring"
            ) | .metadata.name]
            | sort[]
        ')

        used_names=()
        while IFS= read -r name; do
            [[ -n "${name}" ]] && used_names["${name}"]=1
        done < <(echo "${actual_cms}" | jq -r '.items[].metadata.name')

        remove_names=()
        if (( target < current )); then
            removal_count=$((current - target))
            removable_names=()
            while IFS= read -r name; do
                [[ -n "${name}" ]] && removable_names+=("${name}")
            done < <(echo "${actual_cms}" | jq -r --arg type "${type}" --arg env "${env}" '
                [.items[] | select(
                    .metadata.labels["rosa-cluster-lease/type"] == $type
                    and .metadata.labels["rosa-cluster-lease/env"] == $env
                ) | {
                    name: .metadata.name,
                    status: .metadata.labels["rosa-cluster-lease/status"]
                }] as $members
                | ([$members[] | select(.status == "error")] | sort_by(.name) | reverse)
                    + ([$members[] | select(.status == "available")] | sort_by(.name) | reverse)
                | .[].name
            ')
            selected_removals=0
            for name in "${removable_names[@]}"; do
                removal_status=$(echo "${actual_cms}" | jq -r --arg name "${name}" '
                    [.items[] | select(.metadata.name == $name)][0].metadata.labels["rosa-cluster-lease/status"] // ""
                ')
                if [[ "${removal_status}" == "available" ]] && (( live_usable <= 1 )); then
                    continue
                fi
                remove_names["${name}"]=1
                selected_removals=$((selected_removals + 1))
                if [[ "${removal_status}" == "available" ]]; then
                    live_usable=$((live_usable - 1))
                fi
                if (( selected_removals == removal_count )); then
                    break
                fi
            done
            if (( selected_removals < removal_count )); then
                target=$((current - selected_removals))
                reason="${reason}; reduction limited to preserve at least one usable lease"
            fi
        fi

        desired_pool_names=()
        for name in "${pool_member_names[@]}"; do
            if [[ -z "${remove_names["${name}"]+set}" ]]; then
                desired_pool_names+=("${name}")
            fi
        done

        if (( target > current )); then
            additions=$((target - current))
            for ((replica = 1; replica <= 99 && additions > 0; replica++)); do
                printf -v name '%s-%02d' "${prefix}" "${replica}"
                if [[ -n "${used_names["${name}"]+set}" ]]; then
                    continue
                fi
                desired_pool_names+=("${name}")
                used_names["${name}"]=1
                additions=$((additions - 1))
            done
            if (( additions > 0 )); then
                log "ERROR: Cannot allocate ${additions} unused lease name(s) for ${type}/${env} with prefix ${prefix}"
                return 1
            fi
        fi

        action="hold"
        if (( target > current )); then
            action="scale-up"
        elif (( target < current )); then
            action="scale-down"
        fi
        log "AUTOSCALE: ${type}/${env} current=${current} proposed=${target} action=${action} min=${min_replicas} max=${max_replicas}: ${reason}"

        for name in "${desired_pool_names[@]}"; do
            echo "${pool_json}" | jq -c \
                --arg name "${name}" \
                --argjson scale_down_by_utilization "${scale_down_by_utilization}" \
                --arg down_threshold "${down_threshold}" '
                {
                    name: $name,
                    env: .env,
                    region: .region,
                    type: .type,
                    version: .version,
                    "channel-group": (.["channel-group"] // "stable"),
                    "compute-nodes": (.["compute-nodes"] // "2"),
                    "machine-type": .["machine-type"],
                    "_autoscaling-scale-down-by-utilization": $scale_down_by_utilization,
                    "_autoscaling-down-threshold": $down_threshold
                }
                + (if has("oidc-config-id") then {"oidc-config-id": .["oidc-config-id"]} else {} end)
                + (if has("account-role-prefix") then {"account-role-prefix": .["account-role-prefix"]} else {} end)
            '
        done
    done <<< "${pools_jsonl}"
}

ocm_get_cluster() {
    local name="$1" response=""
    if ! response=$(ocm get /api/clusters_mgmt/v1/clusters --parameter search="name = '${name}'" 2>&1); then
        log "ERROR: OCM lookup failed"
        return 1
    fi
    echo "${response}" | jq '.items[0] // empty' 2>/dev/null
}

# Query OCM for a cluster by ID. Sets globals:
#   OCM_CHECK_RESULT: "unreachable", "not-found", or "ok"
#   OCM_CHECK_STATUS: cluster state (e.g. "ready", "installing") when result is "ok"
#   OCM_CHECK_RESPONSE: full JSON response when result is "ok"
ocm_check_cluster() {
    local cluster_id="$1" ocm_env="${2:-staging}"
    OCM_CHECK_RESULT="" OCM_CHECK_STATUS="" OCM_CHECK_RESPONSE=""
    ocm_ensure_env "${ocm_env}" || return $?
    local response rc
    if response=$(ocm get /api/clusters_mgmt/v1/clusters/"${cluster_id}" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    if [[ -z "${response}" ]]; then
        OCM_CHECK_RESULT="unreachable"
        return
    fi
    local ocm_id
    ocm_id=$(echo "${response}" | jq -r '.id // ""' 2>/dev/null || true)
    if [[ "${ocm_id}" == "404" ]]; then
        OCM_CHECK_RESULT="not-found"
        return
    fi
    if (( rc != 0 )) || [[ -z "${ocm_id}" ]]; then
        OCM_CHECK_RESULT="unreachable"
        return
    fi
    OCM_CHECK_RESULT="ok"
    OCM_CHECK_STATUS=$(echo "${response}" | jq -r '.status.state // "unknown"' 2>/dev/null || echo "unknown")
    OCM_CHECK_RESPONSE="${response}"
}

register_lease() {
    local name="$1" status="$2" cluster_id="$3" type="$4" env="$5" region="$6" version="$7"
    local api_url="${8:-}" actual_version="${9:-}"
    lease_oc apply -n "${LEASE_NAMESPACE}" -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${name}
  namespace: ${LEASE_NAMESPACE}
  labels:
    rosa-cluster-lease/managed: "true"
    rosa-cluster-lease/type: ${type}
    rosa-cluster-lease/env: ${env}
    rosa-cluster-lease/region: ${region}
    rosa-cluster-lease/version: "${version}"
    rosa-cluster-lease/status: ${status}
  annotations:
    rosa-cluster-lease/holder: ""
    rosa-cluster-lease/build-id: ""
    rosa-cluster-lease/acquired-at: ""
    rosa-cluster-lease/released-at: ""
    rosa-cluster-lease/registered-at: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
data:
  cluster-id: "${cluster_id}"
  cluster-name: "${name}"
  api-url: "${api_url}"
  region: "${region}"
  version: "${actual_version}"
  ocm-env: "${env}"
EOF
}

# Configure cloud credentials from cluster profile
AWSCRED="${CLUSTER_PROFILE_DIR}/.awscred"
if [[ -f "${AWSCRED}" ]]; then
    export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
fi
export AWS_REGION="${AWS_REGION:-us-east-1}"

GCP_CREDENTIALS_FILE="${GCP_CREDENTIALS_FILE:-/etc/rosa-e2e-gcp/osd-ccs-gcp.json}"
OSD_AWS_CREDENTIALS_DIR="${OSD_AWS_CREDENTIALS_DIR:-/etc/rosa-e2e-osd-aws}"

# Resolve the latest available version for a given cloud provider and version prefix
resolve_version() {
    local type="$1" version_prefix="$2" channel="${3:-stable}"
    # Full patch pins (e.g. 4.22.1) must match exactly; a minor pin (4.22) matches
    # any patch in that minor. Without this, a 4.22.1 request could pick 4.22.18,
    # be provisioned, then be considered mismatched forever.
    local is_patch_pin=false
    if [[ "${version_prefix}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        is_patch_pin=true
    fi
    case "${type}" in
        osd-gcp)
            if [[ "${is_patch_pin}" == "true" ]]; then
                ocm get /api/clusters_mgmt/v1/versions \
                    --parameter search="enabled = 'true' AND raw_id = '${version_prefix}' AND channel_group = '${channel}' AND gcp_marketplace_enabled = 'true'" \
                    --parameter size=100 2>/dev/null \
                    | jq -r '.items[].raw_id // empty' 2>/dev/null | head -n1
            else
                ocm get /api/clusters_mgmt/v1/versions \
                    --parameter search="enabled = 'true' AND raw_id like '${version_prefix}%' AND channel_group = '${channel}' AND gcp_marketplace_enabled = 'true'" \
                    --parameter size=100 2>/dev/null \
                    | jq -r '.items[].raw_id // empty' 2>/dev/null \
                    | sort -V | tail -n1
            fi
            ;;
        osd-aws)
            if [[ "${is_patch_pin}" == "true" ]]; then
                ocm get /api/clusters_mgmt/v1/versions \
                    --parameter search="enabled = 'true' AND raw_id = '${version_prefix}' AND channel_group = '${channel}'" \
                    --parameter size=100 2>/dev/null \
                    | jq -r '.items[].raw_id // empty' 2>/dev/null | head -n1
            else
                ocm get /api/clusters_mgmt/v1/versions \
                    --parameter search="enabled = 'true' AND raw_id like '${version_prefix}%' AND channel_group = '${channel}'" \
                    --parameter size=100 2>/dev/null \
                    | jq -r '.items[].raw_id // empty' 2>/dev/null \
                    | sort -V | tail -n1
            fi
            ;;
        classic-sts)
            if [[ "${is_patch_pin}" == "true" ]]; then
                rosa list versions --channel-group "${channel}" -o json 2>/dev/null \
                    | jq -r --arg v "${version_prefix}" '.[] | select(.enabled == true and .raw_id == $v) | .raw_id' | head -n1
            else
                rosa list versions --channel-group "${channel}" -o json 2>/dev/null \
                    | jq -r '.[] | select(.enabled == true) | select(.raw_id | startswith("'"${version_prefix}"'")) | .raw_id' \
                    | sort -V | tail -n1
            fi
            ;;
        *)
            log "ERROR: Unsupported cluster type: ${type}"
            return 1
            ;;
    esac
}

# Provision a cluster based on its type
provision_cluster() {
    local name="$1" type="$2" region="$3" version="$4" channel="$5"
    local compute_nodes="$6" machine_type="$7"
    local cluster_json="$8" desired_cm="$9"

    case "${type}" in
        osd-gcp)
            provision_gcp_cluster "${name}" "${region}" "${version}" "${channel}" "${compute_nodes}" "${machine_type}"
            ;;
        osd-aws)
            provision_osd_aws_cluster "${name}" "${region}" "${version}" "${channel}" "${compute_nodes}" "${machine_type}"
            ;;
        classic-sts)
            provision_sts_cluster "${name}" "${region}" "${version}" "${channel}" "${compute_nodes}" "${machine_type}" "${cluster_json}" "${desired_cm}"
            ;;
        *)
            log "ERROR: Unsupported cluster type: ${type}"
            return 1
            ;;
    esac
}

provision_gcp_cluster() {
    local name="$1" region="$2" version="$3" channel="$4"
    local compute_nodes="$5" machine_type="$6"

    if [[ ! -f "${GCP_CREDENTIALS_FILE}" ]]; then
        log "WARNING: GCP credentials not found at ${GCP_CREDENTIALS_FILE}. Skipping ${name}."
        return 1
    fi

    ocm create cluster "${name}" \
        --ccs \
        --provider gcp \
        --service-account-file "${GCP_CREDENTIALS_FILE}" \
        --region "${region}" \
        --version "${version}" \
        --channel-group "${channel}" \
        --compute-machine-type "${machine_type}" \
        --compute-nodes "${compute_nodes}" \
        || { log "ERROR: Failed to create GCP cluster ${name}"; return 1; }
}

provision_osd_aws_cluster() {
    local name="$1" region="$2" version="$3" channel="$4"
    local compute_nodes="$5" machine_type="$6"

    local cred_file="${OSD_AWS_CREDENTIALS_DIR}/credentials"
    if [[ ! -f "${cred_file}" ]]; then
        log "WARNING: OSD AWS CCS credentials not found at ${cred_file}. Skipping ${name}."
        return 1
    fi

    local aws_access_key_id aws_secret_access_key
    aws_access_key_id=$(grep -m1 'aws_access_key_id' "${cred_file}" | cut -d= -f2 | tr -d ' ')
    aws_secret_access_key=$(grep -m1 'aws_secret_access_key' "${cred_file}" | cut -d= -f2 | tr -d ' ')

    if [[ -z "${aws_access_key_id}" || -z "${aws_secret_access_key}" ]]; then
        log "WARNING: Could not parse AWS credentials from ${cred_file}. Skipping ${name}."
        return 1
    fi

    local aws_account_id
    aws_account_id=$(AWS_SHARED_CREDENTIALS_FILE="${cred_file}" aws sts get-caller-identity --query Account --output text 2>/dev/null || true)
    if [[ -z "${aws_account_id}" ]]; then
        log "WARNING: Cannot determine AWS account ID for osdCcsAdmin. Skipping ${name}."
        return 1
    fi

    ocm create cluster "${name}" \
        --ccs \
        --provider aws \
        --aws-account-id "${aws_account_id}" \
        --aws-access-key-id "${aws_access_key_id}" \
        --aws-secret-access-key "${aws_secret_access_key}" \
        --region "${region}" \
        --version "${version}" \
        --channel-group "${channel}" \
        --compute-machine-type "${machine_type}" \
        --compute-nodes "${compute_nodes}" \
        || { log "ERROR: Failed to create OSD AWS cluster ${name}"; return 1; }
}

provision_sts_cluster() {
    local name="$1" region="$2" version="$3" channel="$4"
    local compute_nodes="$5" machine_type="$6"
    local cluster_json="$7" desired_cm="$8"

    local oidc_config_id role_prefix aws_account_id

    oidc_config_id=$(echo "${cluster_json}" | jq -r '.["oidc-config-id"] // empty')
    if [[ -z "${oidc_config_id}" ]]; then
        oidc_config_id=$(echo "${desired_cm}" | jq -r '.data["oidc-config-id"] // empty')
    fi
    if [[ -z "${oidc_config_id}" ]]; then
        log "WARNING: No oidc-config-id for ${name}. Skipping."
        return 1
    fi

    role_prefix=$(echo "${cluster_json}" | jq -r '.["account-role-prefix"] // empty')
    if [[ -z "${role_prefix}" ]]; then
        role_prefix=$(echo "${desired_cm}" | jq -r '.data["account-role-prefix"] // "rosa-lease"')
    fi

    aws_account_id=$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)
    if [[ -z "${aws_account_id}" ]]; then
        log "WARNING: Cannot determine AWS account ID. Skipping ${name}."
        return 1
    fi

    if ! rosa delete operator-roles --prefix "${name}" -y --mode auto; then
        log "ERROR: Failed to delete stale operator roles for ${name}. Skipping cluster creation."
        return 1
    fi

    rosa create cluster -y \
        --cluster-name "${name}" \
        --sts \
        --mode auto \
        --region "${region}" \
        --version "${version}" \
        --channel-group "${channel}" \
        --compute-nodes "${compute_nodes}" \
        --compute-machine-type "${machine_type}" \
        --role-arn "arn:aws:iam::${aws_account_id}:role/${role_prefix}-Installer-Role" \
        --support-role-arn "arn:aws:iam::${aws_account_id}:role/${role_prefix}-Support-Role" \
        --worker-iam-role "arn:aws:iam::${aws_account_id}:role/${role_prefix}-Worker-Role" \
        --controlplane-iam-role "arn:aws:iam::${aws_account_id}:role/${role_prefix}-ControlPlane-Role" \
        --oidc-config-id "${oidc_config_id}" \
        --operator-roles-prefix "${name}" \
        --tags "rosa-cluster-lease:true,lease-managed:true" \
        || { log "ERROR: Failed to create cluster ${name}"; return 1; }
}

# Delete a cluster based on its type
delete_cluster() {
    local cluster_id="$1" type="$2"
    if [[ "${type}" == "osd-gcp" || "${type}" == "osd-aws" ]]; then
        ocm delete "/api/clusters_mgmt/v1/clusters/${cluster_id}"
    else
        local cluster_desc roles_prefix oidc_config_id describe_attempt
        for describe_attempt in $(seq 1 5); do
            if [[ "${describe_attempt}" -lt 5 ]]; then
                cluster_desc=$(rosa describe cluster -c "${cluster_id}" -o json 2>/dev/null || true)
            else
                local describe_err="/tmp/rosa-describe-err.$$"
                cluster_desc=$(rosa describe cluster -c "${cluster_id}" -o json 2>"${describe_err}" || true)
                if [[ -z "${cluster_desc}" && -s "${describe_err}" ]]; then
                    log "DEBUG: rosa describe cluster stderr: $(cat "${describe_err}")"
                fi
                rm -f "${describe_err}"
            fi
            if [[ -n "${cluster_desc}" ]]; then
                break
            fi
            log "WARNING: Failed to describe cluster ${cluster_id} (attempt ${describe_attempt}/5)"
            sleep 10
        done
        if [[ -z "${cluster_desc}" ]]; then
            log "ERROR: Failed to describe cluster ${cluster_id} after 5 attempts, skipping deletion"
            return 1
        fi
        roles_prefix=$(echo "${cluster_desc}" | jq -r '.aws.sts.operator_role_prefix // empty' 2>/dev/null || true)
        oidc_config_id=$(echo "${cluster_desc}" | jq -r '.aws.sts.oidc_config.id // empty' 2>/dev/null || true)

        rosa delete cluster -c "${cluster_id}" -y
        log "Waiting for cluster ${cluster_id} to be fully removed before cleaning up IAM resources..."
        local wait_attempt
        for wait_attempt in $(seq 1 60); do
            ocm_check_cluster "${cluster_id}" "${CURRENT_OCM_ENV}"
            if [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
                log "Cluster ${cluster_id} fully removed"
                break
            fi
            if [[ "${OCM_CHECK_RESULT}" == "unreachable" ]]; then
                log "WARNING: Unable to confirm removal of cluster ${cluster_id} (attempt ${wait_attempt}/60)"
            else
                log "  Cluster ${cluster_id} still being removed (attempt ${wait_attempt}/60)"
            fi
            sleep 60
        done
        if [[ "${OCM_CHECK_RESULT}" != "not-found" ]]; then
            log "ERROR: Cluster ${cluster_id} removal was not confirmed after 60 attempts, skipping IAM cleanup"
            return 1
        fi
        if [[ -n "${roles_prefix}" ]]; then
            rosa delete operator-roles --prefix "${roles_prefix}" -y --mode auto || true
        fi
        if [[ -n "${oidc_config_id}" ]]; then
            rosa delete oidc-provider --oidc-config-id "${oidc_config_id}" -y --mode auto || true
        fi
    fi
}

# Lease clusters are never upgraded in place. A cluster whose desired version
# changes is replaced (Phase 6): the idle cluster is deleted and the provisioning
# phase recreates it at the desired version. There is therefore no upgrade
# listing or scheduling helper here.

# Roll an acquired-but-unapproved retirement back to the status it had before
# acquisition, recorded in the retirement-original-status annotation. Used when
# the post-acquisition pool recheck rejects the retirement, and again on a later
# run if that rollback's write did not land (the lease is still retiring but was
# never approved). Clearing the approval and original-status annotations returns
# the lease to a normal state. Nothing else writes a retiring lease, so this
# replace does not conflict. Best-effort: on failure the lease stays
# retiring/pending and is retried, and complete_retirement refuses to delete it
# because it is not approved.
rollback_retirement() {
    local acquired_cm="$1" cm_name original_status rollback_cm
    cm_name=$(echo "${acquired_cm}" | jq -r '.metadata.name')
    original_status=$(echo "${acquired_cm}" | jq -r '.metadata.annotations["rosa-cluster-lease/retirement-original-status"] // "available"')
    if [[ "${original_status}" != "available" && "${original_status}" != "error" ]]; then
        original_status="available"
    fi
    rollback_cm=$(echo "${acquired_cm}" | jq --arg status "${original_status}" '
        .metadata.labels["rosa-cluster-lease/status"] = $status
        | del(.metadata.annotations["rosa-cluster-lease/retiring-at"])
        | del(.metadata.annotations["rosa-cluster-lease/retirement-approval"])
        | del(.metadata.annotations["rosa-cluster-lease/retirement-original-status"])
    ')
    if echo "${rollback_cm}" | lease_oc replace -n "${LEASE_NAMESPACE}" -f - >/dev/null 2>&1; then
        log "${cm_name}: rolled back unapproved retirement to ${original_status}"
        return 0
    fi
    log "ERROR: ${cm_name}: failed to roll back retirement; it stays retiring (unapproved) and will be retried"
    return 1
}

# Finish deletion for a lease that the caller has already confirmed is in the
# retiring state. Callers must apply the dry-run guard before invoking this.
# A retirement is deleted only once it is approved (retirement-approval=committed).
# Acquisition records approval separately -- committed immediately for a plainly
# undesired cluster, or after the post-acquisition recheck passes for an
# autoscaling scale-down -- so a lease that was acquired but whose rejection
# rollback failed is rolled back here instead of deleted. Safety against a
# concurrent checkout comes from the acquisition CAS (available -> retiring) plus
# that recheck.
complete_retirement() {
    local actual_cm="$1"
    local cm_name cluster_id cluster_ocm_env cluster_type approval

    cm_name=$(echo "${actual_cm}" | jq -r '.metadata.name')
    approval=$(echo "${actual_cm}" | jq -r '.metadata.annotations["rosa-cluster-lease/retirement-approval"] // "pending"')
    if [[ "${approval}" != "committed" ]]; then
        log "WARNING: ${cm_name}: retirement not approved (${approval}); rolling it back instead of deleting"
        rollback_retirement "${actual_cm}" || true
        return 1
    fi
    cluster_id=$(echo "${actual_cm}" | jq -r '.data["cluster-id"]')
    cluster_ocm_env=$(echo "${actual_cm}" | jq -r '.data["ocm-env"] // "staging"')
    cluster_type=$(echo "${actual_cm}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // "classic-sts"')

    echo "DECOMMISSION: ${cm_name}" >> "${REPORT}"
    ocm_ensure_env "${cluster_ocm_env}"
    ocm_check_cluster "${cluster_id}" "${cluster_ocm_env}"
    if [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
        log "${cm_name}: cluster ${cluster_id} is already absent from OCM; removing the lease only"
    elif ! delete_cluster "${cluster_id}" "${cluster_type}"; then
        log "WARNING: Failed to decommission ${cm_name}; leaving it in retiring state for retry"
        echo "DECOMMISSION PENDING: ${cm_name} (delete failed)" >> "${REPORT}"
        return 1
    fi
    if lease_oc delete configmap "${cm_name}" -n "${LEASE_NAMESPACE}"; then
        log "Decommissioned ${cm_name}"
    else
        log "WARNING: Cluster ${cm_name} was deleted but its retiring ConfigMap could not be removed"
        return 1
    fi
}

# Complete any lease already acquired for retirement by an earlier run, without
# acquiring new ones. Used on the error path where the desired state could not be
# built: in-flight retirements must still be finished so a lease is never left
# stuck in the retiring state.
complete_inflight_retirements() {
    local retiring_cms retiring_count actual_cm cm_name i

    if ! retiring_cms=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" \
        -l "rosa-cluster-lease/managed=true,rosa-cluster-lease/status=retiring" -o json 2>/dev/null); then
        log "ERROR: Cannot list in-flight retirements to complete"
        return 1
    fi
    retiring_count=$(echo "${retiring_cms}" | jq '.items | length')
    log "Completing ${retiring_count} in-flight retirement(s) without acquiring new ones"
    if (( retiring_count == 0 )); then
        return 0
    fi
    for i in $(seq 0 $((retiring_count - 1))); do
        actual_cm=$(echo "${retiring_cms}" | jq ".items[${i}]")
        cm_name=$(echo "${actual_cm}" | jq -r '.metadata.name')
        if dry_run_guard "Would retry decommission ${cm_name}"; then
            continue
        fi
        complete_retirement "${actual_cm}" || true
    done
}

ocm_authenticate || exit $?

# Reconciliation start time. Deliberately fixed for stamps written outside this
# run (acquired-at, operators, registered-at), so every cluster in one pass is
# judged against the same clock. Stamps this run may write itself, such as
# error-at, must use error_age_seconds instead.
NOW_EPOCH=$(date +%s)
STALE_THRESHOLD=$((STALE_LEASE_HOURS * 3600))
ERROR_THRESHOLD=$((ERROR_REPLACE_HOURS * 3600))
REPORT="${ARTIFACT_DIR}/controller-report.txt"
echo "Lease Controller Report - $(date -u)" > "${REPORT}"
echo "======================================" >> "${REPORT}"

# ---------------------------------------------------------------
# Phase 1: Read desired state
# ---------------------------------------------------------------
log "Phase 1: Reading desired state"

DESIRED_CM=$(lease_oc get configmap rosa-cluster-lease-config -n "${LEASE_NAMESPACE}" -o json 2>/dev/null || echo "")
if [[ -z "${DESIRED_CM}" ]]; then
    log "ERROR: rosa-cluster-lease-config ConfigMap not found in ${LEASE_NAMESPACE}"
    log "Create it with autoscaling-enabled and desired-clusters"
    exit 1
fi

CONFIG_AUTOSCALING_ENABLED=$(echo "${DESIRED_CM}" | jq -r '.data["autoscaling-enabled"] // "false"')
if [[ -z "${AUTOSCALING_ENABLED}" ]]; then
    AUTOSCALING_ENABLED=${CONFIG_AUTOSCALING_ENABLED}
fi
if [[ "${AUTOSCALING_ENABLED}" != "true" && "${AUTOSCALING_ENABLED}" != "false" ]]; then
    log "ERROR: AUTOSCALING_ENABLED must be true or false, got: ${AUTOSCALING_ENABLED}"
    exit 1
fi
# Separate validation from calculation: Phase 1 parses and fully validates the
# desired configuration (static names, or autoscaling pool policies) so a
# malformed config aborts the run here, before any destructive phase. Only the
# capacity calculation, which needs the post-reconciliation inventory, is
# deferred to the "Select desired state" phase below.
if [[ "${AUTOSCALING_ENABLED}" == "true" ]]; then
    log "Autoscaling mode enabled"
    AUTOSCALING_CM=$(lease_oc get configmap rosa-cluster-lease-autoscaling-config -n "${LEASE_NAMESPACE}" -o json 2>/dev/null || echo "")
    if [[ -z "${AUTOSCALING_CM}" ]]; then
        log "ERROR: rosa-cluster-lease-autoscaling-config ConfigMap not found in ${LEASE_NAMESPACE}"
        exit 1
    fi
    if ! AUTOSCALING_YAML=$(echo "${AUTOSCALING_CM}" | jq -er '.data["autoscaling-pools"]'); then
        log "ERROR: autoscaling-pools key missing from rosa-cluster-lease-autoscaling-config"
        exit 1
    fi
    if ! AUTOSCALING_POOLS=$(echo "${AUTOSCALING_YAML}" | parse_yaml_list); then
        log "ERROR: Failed to parse autoscaling-pools YAML"
        exit 1
    fi
    # Validate the pool policies now, before any destructive phase. Only the
    # capacity calculation that consumes them is deferred to Phase 5.5.
    if ! validate_autoscaling_pools "${AUTOSCALING_POOLS}"; then
        log "ERROR: Invalid autoscaling pool configuration; refusing to reconcile"
        exit 1
    fi
    probe_metrics_available
else
    log "Static mode enabled"
    if ! DESIRED_YAML=$(echo "${DESIRED_CM}" | jq -er '.data["desired-clusters"]'); then
        log "ERROR: desired-clusters key missing from rosa-cluster-lease-config"
        exit 1
    fi
    # The static desired list is inventory-independent, so parse, default, and
    # validate it now, before any destructive phase. The name checks below are a
    # safety requirement, not cosmetics: an entry with a missing, malformed, or
    # misspelled name (e.g. "nmae:") would drop the real cluster from the desired
    # set, and Phase 7 would then retire and delete it.
    if ! DESIRED_NAMES=$(echo "${DESIRED_YAML}" | parse_yaml_list); then
        log "ERROR: Failed to parse desired-clusters YAML"
        exit 1
    fi
    if ! DESIRED_NAMES=$(echo "${DESIRED_NAMES}" | jq -c '.type = (.type // "classic-sts")'); then
        log "ERROR: Failed to apply static desired-cluster defaults"
        exit 1
    fi
    DESIRED_COUNT=$(echo "${DESIRED_NAMES}" | jq -s 'length')
    if [[ "${DESIRED_COUNT}" -eq 0 ]]; then
        log "ERROR: Selected desired state is empty, refusing to reconcile (would decommission all clusters)"
        exit 1
    fi
    if ! echo "${DESIRED_NAMES}" | jq -s -e 'all(.[]; type == "object")' >/dev/null 2>&1; then
        log "ERROR: desired-clusters contains a non-object entry"
        exit 1
    fi
    # Every entry must carry a valid, DNS-label-shaped cluster name (the same
    # name shape the autoscaling name-prefix uses). A missing or non-string name
    # fails the type guard first, so test() is never evaluated on a non-string.
    if ! echo "${DESIRED_NAMES}" | jq -s -e '
        all(.[]; (.name | type == "string")
            and (.name | test("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$"))
            and (.name | length <= 59))
    ' >/dev/null 2>&1; then
        log "ERROR: desired-clusters has an entry with a missing or invalid name"
        exit 1
    fi
    if [[ $(echo "${DESIRED_NAMES}" | jq -s '[group_by(.name)[] | select(length > 1)] | length') -ne 0 ]]; then
        log "ERROR: desired-clusters contains duplicate names"
        exit 1
    fi
    if ! echo "${DESIRED_NAMES}" | jq -s -e '
        all(.[]; .type == "classic-sts" or .type == "osd-aws" or .type == "osd-gcp")
    ' >/dev/null; then
        log "ERROR: Selected desired state contains an unsupported cluster type"
        exit 1
    fi
    log "Static desired clusters: ${DESIRED_COUNT}"
fi

# ---------------------------------------------------------------
# Phase 2: Read actual state
# ---------------------------------------------------------------
log "Phase 2: Reading actual state"

if ! ACTUAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null); then
    log "ERROR: Cannot read the current lease inventory; refusing to provision from an empty fallback"
    exit 1
fi
ACTUAL_COUNT=$(echo "${ACTUAL_CMS}" | jq '.items | length')
log "Actual clusters: ${ACTUAL_COUNT}"
report_pool_status "${ACTUAL_CMS}" || true

# ---------------------------------------------------------------
# provision_missing_clusters: provision any desired cluster that has no lease
# ConfigMap yet (new pool members, and autoscaling scale-up). Defined here but
# invoked from the "Provision" phase, after the desired state is selected on the
# reconciled inventory.
# ---------------------------------------------------------------
provision_missing_clusters() {
while IFS= read -r cluster_json; do
    [[ -z "${cluster_json}" ]] && continue

    PROVISION_STATE=unknown
    PROVISION_ATTEMPT=0
    PROVISION_LOOKUP=not_attempted
    PROVISION_STARTED=${SECONDS}

    NAME=$(echo "${cluster_json}" | jq -r '.name')
    ENV=$(echo "${cluster_json}" | jq -r '.env // "staging"')
    REGION=$(echo "${cluster_json}" | jq -r '.region // "us-east-1"')
    TYPE=$(echo "${cluster_json}" | jq -r '.type // "classic-sts"')
    VERSION=$(echo "${cluster_json}" | jq -r '.version // "4.22"')
    CHANNEL=$(echo "${cluster_json}" | jq -r '.["channel-group"] // "stable"')
    COMPUTE_NODES=$(echo "${cluster_json}" | jq -r '.["compute-nodes"] // "2"')
    MACHINE_TYPE=$(echo "${cluster_json}" | jq -r '.["machine-type"] // "m5.xlarge"')

    # Check if cluster already tracked in lease inventory
    EXISTING=$(echo "${ACTUAL_CMS}" | jq -r --arg name "${NAME}" '.items[] | select(.metadata.name == $name) | .metadata.name' 2>/dev/null || true)
    if [[ -n "${EXISTING}" ]]; then
        continue
    fi

    # Log in to the right OCM environment for this cluster
    ocm_ensure_env "${ENV}"

    # Check if cluster already exists in OCM (e.g. previous run timed out before registering)
    if ! OCM_CLUSTER_JSON=$(ocm_get_cluster "${NAME}"); then
        log "WARNING: OCM lookup failed for ${NAME}, skipping to avoid duplicate provisioning"
        continue
    fi
    OCM_CLUSTER_ID=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.id // empty' 2>/dev/null || true)

    if [[ -n "${OCM_CLUSTER_ID}" ]]; then
        OCM_STATE=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.status.state // "unknown"' 2>/dev/null || echo "unknown")
        log "FOUND: ${NAME} already exists in OCM (id=${OCM_CLUSTER_ID}, state=${OCM_STATE})"

        if [[ "${OCM_STATE}" == "ready" ]]; then
            API_URL=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.api.url // ""')
            ACTUAL_VERSION=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.openshift_version // ""')
            VERSION_LABEL=$(echo "${ACTUAL_VERSION}" | cut -d. -f1,2)
            CLUSTER_HREF=$(echo "${OCM_CLUSTER_JSON}" | jq -r '.href // empty')
            # Admission gate for adopted ready clusters: don't expose before RBAC
            if ! admit_cluster "${OCM_CLUSTER_ID}" "${ENV}"; then
                log "ADMISSION PENDING: ${NAME} ready in OCM but RBAC not ready; registering as provisioning"
                if ! dry_run_guard "Would register ${NAME} as provisioning (admission pending)"; then
                    register_lease "${NAME}" "provisioning" "${OCM_CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION}"
                fi
                echo "PROVISIONING: ${NAME} (admission pending)" >> "${REPORT}"
                continue
            fi
            log "REGISTER: ${NAME} is ready, registering in lease inventory"
            if ! dry_run_guard "Would register ${NAME}"; then
                register_lease "${NAME}" "available" "${OCM_CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION_LABEL}" "${API_URL}" "${ACTUAL_VERSION}"
                log "Registered ${NAME} (${OCM_CLUSTER_ID}) in lease inventory"
                # Set expiration to +28 days to prevent OCM auto-deletion
                if [[ -n "${CLUSTER_HREF}" ]]; then
                    EXPIRATION=$(date -u -d "+28 days" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -v+28d '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)
                    if [[ -n "${EXPIRATION}" ]]; then
                        if echo "{\"expiration_timestamp\": \"${EXPIRATION}\"}" | ocm patch "${CLUSTER_HREF}" 2>/dev/null; then
                            log "Set expiration for ${NAME} to ${EXPIRATION}"
                        else
                            log "WARNING: Failed to set expiration for ${NAME} (org may need bypass_max_expiration capability)"
                        fi
                    fi
                fi
            fi
            echo "REGISTERED: ${NAME} (already ready in OCM)" >> "${REPORT}"
        elif [[ "${OCM_STATE}" == "installing" || "${OCM_STATE}" == "pending" || "${OCM_STATE}" == "waiting" ]]; then
            log "WAITING: ${NAME} is ${OCM_STATE}, registering as provisioning"
            if ! dry_run_guard "Would register ${NAME} as provisioning"; then
                register_lease "${NAME}" "provisioning" "${OCM_CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION}"
            fi
            echo "PROVISIONING: ${NAME} (already ${OCM_STATE} in OCM)" >> "${REPORT}"
        elif [[ "${OCM_STATE}" == "error" || "${OCM_STATE}" == "uninstalling" ]]; then
            log "ERROR: ${NAME} is in ${OCM_STATE} state, registering as error for replacement"
            if ! dry_run_guard "Would register ${NAME} as error"; then
                register_lease "${NAME}" "error" "${OCM_CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION}"
            fi
            echo "ERROR: ${NAME} state=${OCM_STATE}" >> "${REPORT}"
        else
            log "WARNING: ${NAME} exists in OCM with unexpected state ${OCM_STATE}"
            echo "UNEXPECTED: ${NAME} state=${OCM_STATE}" >> "${REPORT}"
        fi
        continue
    fi

    log "PROVISION: ${NAME} (${TYPE}, ${ENV}, ${REGION}, ${VERSION})"
    echo "PROVISION: ${NAME} env=${ENV} region=${REGION} version=${VERSION} type=${TYPE}" >> "${REPORT}"

    if dry_run_guard "Would provision ${NAME}"; then
        continue
    fi

    FULL_VERSION=$(resolve_version "${TYPE}" "${VERSION}" "${CHANNEL}")
    if [[ -z "${FULL_VERSION}" ]]; then
        log "WARNING: No available version matching ${VERSION} in ${CHANNEL} for ${TYPE}. Skipping ${NAME}."
        continue
    fi
    log "Resolved version: ${FULL_VERSION}"

    if ! provision_cluster "${NAME}" "${TYPE}" "${REGION}" "${FULL_VERSION}" "${CHANNEL}" \
        "${COMPUTE_NODES}" "${MACHINE_TYPE}" "${cluster_json}" "${DESIRED_CM}"; then
        continue
    fi

    # Register immediately as provisioning
    CLUSTER_ID=$(ocm_get_cluster "${NAME}" | jq -r '.id // empty' 2>/dev/null || true)
    if [[ -n "${CLUSTER_ID}" ]]; then
        register_lease "${NAME}" "provisioning" "${CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION}"
    fi

    # Wait for cluster to be ready (up to 60 min)
    log "Waiting for ${NAME} to be ready..."
    PROVISION_STARTED=${SECONDS}
    for attempt in $(seq 1 60); do
        PROVISION_ATTEMPT=${attempt}
        if POLL_CLUSTER_JSON=$(ocm_get_cluster "${NAME}"); then
            PROVISION_LOOKUP=ok
            STATE=$(echo "${POLL_CLUSTER_JSON}" | jq -r '.status.state // "unknown"' 2>/dev/null || echo "unknown")
        else
            PROVISION_LOOKUP=failed
            STATE=unknown
        fi
        case "${STATE}" in
            ready|error|installing|pending|waiting|uninstalling) ;;
            *) STATE=unknown ;;
        esac
        PROVISION_STATE=${STATE}
        if [[ "${STATE}" == "ready" ]]; then
            break
        fi
        if [[ "${STATE}" == "error" ]]; then
            log "ERROR: Cluster ${NAME} entered error state during provisioning"
            break
        fi
        log "  ${NAME}: state=${STATE} (attempt ${attempt}/60)"
        sleep 60
    done

    if [[ "${STATE}" != "ready" ]]; then
        if [[ "${STATE}" == "error" ]]; then
            record_provisioning_outcome error
        else
            record_provisioning_outcome exhausted
        fi
        log "WARNING: ${NAME} not ready after 60 min (state: ${STATE}). Will retry next reconcile."
        continue
    fi

    # Update lease to available with full cluster details
    if ! CLUSTER_JSON=$(ocm_get_cluster "${NAME}"); then
        log "WARNING: OCM lookup failed after cluster became ready. Will retry next reconcile."
        continue
    fi
    CLUSTER_ID=$(echo "${CLUSTER_JSON}" | jq -r '.id // empty')
    API_URL=$(echo "${CLUSTER_JSON}" | jq -r '.api.url // empty')
    ACTUAL_VERSION=$(echo "${CLUSTER_JSON}" | jq -r '.openshift_version // empty')
    VERSION_LABEL=$(echo "${ACTUAL_VERSION}" | cut -d. -f1,2)

    if [[ -z "${CLUSTER_ID}" || -z "${API_URL}" || -z "${ACTUAL_VERSION}" ]]; then
        log "WARNING: Incomplete cluster data for ${NAME} (id=${CLUSTER_ID}, api=${API_URL}, version=${ACTUAL_VERSION}). Will retry."
        continue
    fi

    # Newly provisioned cluster: require admission before exposing as available
    if ! admit_cluster "${CLUSTER_ID}" "${ENV}"; then
        log "ADMISSION PENDING: ${NAME} ready but RBAC not ready; registering as provisioning for next run"
        register_lease "${NAME}" "provisioning" "${CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION}"
        echo "PROVISIONING: ${NAME} (admission pending)" >> "${REPORT}"
        continue
    fi
    register_lease "${NAME}" "available" "${CLUSTER_ID}" "${TYPE}" "${ENV}" "${REGION}" "${VERSION_LABEL}" "${API_URL}" "${ACTUAL_VERSION}"
    log "Registered ${NAME} (${CLUSTER_ID}) in lease inventory"

    # Set expiration to +28 days to prevent OCM auto-deletion
    CLUSTER_HREF=$(echo "${CLUSTER_JSON}" | jq -r '.href // empty')
    if [[ -n "${CLUSTER_HREF}" ]]; then
        EXPIRATION=$(date -u -d "+28 days" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -v+28d '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)
        if [[ -n "${EXPIRATION}" ]]; then
            if echo "{\"expiration_timestamp\": \"${EXPIRATION}\"}" | ocm patch "${CLUSTER_HREF}" 2>/dev/null; then
                log "Set expiration for ${NAME} to ${EXPIRATION}"
            else
                log "WARNING: Failed to set expiration for ${NAME} (org may need bypass_max_expiration capability)"
            fi
        fi
    fi
done < <(echo "${DESIRED_NAMES}")
}

# ---------------------------------------------------------------
# Phase 4: Health check existing clusters
# ---------------------------------------------------------------
log "Phase 4: Health checking existing clusters"

# Re-read actual state so health acts on the current inventory. Health,
# refresh, and replacement run before the desired-state selection and
# provisioning, so this is the first phase to reconcile existing clusters.
ACTUAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null || echo '{"items":[]}')
ACTUAL_COUNT=$(echo "${ACTUAL_CMS}" | jq '.items | length')

# Summary counters:
#   HEALTHY       clusters the run leaves usable: available ones that passed
#                 every check below, in-use ones OCM reports ready, clusters
#                 that finished installing during the run, and clusters
#                 restored from error. Also maintenance clusters (being
#                 refreshed or replaced), unconditionally: they are not leasable,
#                 but folding them into HEALTHY is pre-existing behaviour this
#                 change does not alter.
#   PROVISIONING  clusters OCM is still building (pending/installing/waiting),
#                 counted apart from HEALTHY so in-flight capacity is not
#                 reported as usable.
#   UNHEALTHY     clusters the run found or left unusable: the ones it marks
#                 error, in-use ones with a bad OCM status (reported only, no
#                 action while a job holds them), provisioning ones that are
#                 gone from OCM, and clusters already in error whose restore
#                 this run defers.
#   RECOVERED     stale leases released back to the pool.
# Clusters left for the next reconcile are counted in none of these -- OCM
# unreachable, an unexpected OCM state, or a ready cluster whose data was
# incomplete or whose patch failed -- so the totals may be lower than the
# inventory.
HEALTHY=0
PROVISIONING=0
UNHEALTHY=0
RECOVERED=0
# Retry sleeps the whole run may spend waiting for dedicated-admins RBAC to
# propagate, shared by every cluster below. One propagation window is 12 probes
# 15s apart, so 11 sleeps, and the run gets one window in total rather than one
# per cluster -- that is what keeps the run inside its 15m cron period however
# many clusters are lagging. Every sleep is charged here whatever the cluster
# goes on to answer, so one that recovers on its last attempt costs the run as
# much as one that stays broken. What is left over carries forward: a later
# cluster retries only while the allowance holds out, getting a full window
# while it is untouched, fewer attempts once an earlier cluster has partly
# spent it, and a single probe once it is exhausted. A cluster that answers
# "yes" on its first probe never sleeps and so never charges the budget.
RBAC_RETRY_BUDGET_REMAINING=11

for i in $(seq 0 $((ACTUAL_COUNT - 1))); do
    CM=$(echo "${ACTUAL_CMS}" | jq ".items[${i}]")
    CM_NAME=$(echo "${CM}" | jq -r '.metadata.name')
    CLUSTER_ID=$(echo "${CM}" | jq -r '.data["cluster-id"]')
    STATUS=$(echo "${CM}" | jq -r '.metadata.labels["rosa-cluster-lease/status"]')
    HOLDER=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/holder"] // ""')
    ACQUIRED_AT=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/acquired-at"] // ""')

    # Stale lease recovery (per-operator and legacy)
    if [[ "${STATUS}" == "in-use" ]]; then
        OPERATORS_ANNOTATION=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/operators"] // ""')

        if [[ -n "${OPERATORS_ANNOTATION}" ]]; then
            # Per-operator mode: check each operator's timestamp for staleness
            STALE_OPS=""
            LIVE_OPS=""
            IFS=',' read -ra OP_LIST <<< "${OPERATORS_ANNOTATION}"
            for op_entry in "${OP_LIST[@]}"; do
                [[ -z "${op_entry}" ]] && continue
                OP_NAME=$(echo "${op_entry}" | cut -d: -f1)
                OP_EPOCH=$(echo "${op_entry}" | cut -d: -f2)
                OP_AGE=$(( NOW_EPOCH - OP_EPOCH ))
                if [[ ${OP_AGE} -gt ${STALE_THRESHOLD} ]]; then
                    OP_HOURS=$(( OP_AGE / 3600 ))
                    log "STALE OPERATOR: ${OP_NAME} on ${CM_NAME} for ${OP_HOURS}h"
                    STALE_OPS="${STALE_OPS:+${STALE_OPS},}${OP_NAME}"
                else
                    LIVE_OPS="${LIVE_OPS:+${LIVE_OPS},}${op_entry}"
                fi
            done

            if [[ -n "${STALE_OPS}" ]]; then
                if [[ -z "${LIVE_OPS}" ]]; then
                    # All operators stale, release the whole cluster
                    if ! dry_run_guard "Would release all stale operators on ${CM_NAME}"; then
                        RECOVERED_CM=$(echo "${CM}" | jq '
                            .metadata.labels["rosa-cluster-lease/status"] = "available" |
                            .metadata.annotations["rosa-cluster-lease/operators"] = "" |
                            .metadata.annotations["rosa-cluster-lease/holder"] = "" |
                            .metadata.annotations["rosa-cluster-lease/build-id"] = "" |
                            .metadata.annotations["rosa-cluster-lease/released-at"] = "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" |
                            .metadata.annotations["rosa-cluster-lease/recovered-by"] = "controller"
                        ')
                        echo "${RECOVERED_CM}" | lease_oc replace -n "${LEASE_NAMESPACE}" -f - || true
                    fi
                    echo "RECOVERED: ${CM_NAME} (all operators stale: ${STALE_OPS})" >> "${REPORT}"
                else
                    # Some operators stale, remove just those
                    if ! dry_run_guard "Would remove stale operators ${STALE_OPS} from ${CM_NAME}"; then
                        RECOVERED_CM=$(echo "${CM}" | jq '
                            .metadata.annotations["rosa-cluster-lease/operators"] = "'"${LIVE_OPS}"'" |
                            .metadata.annotations["rosa-cluster-lease/released-at"] = "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'" |
                            .metadata.annotations["rosa-cluster-lease/recovered-by"] = "controller"
                        ')
                        echo "${RECOVERED_CM}" | lease_oc replace -n "${LEASE_NAMESPACE}" -f - || true
                    fi
                    echo "RECOVERED: ${CM_NAME} (stale operators: ${STALE_OPS}, remaining: ${LIVE_OPS})" >> "${REPORT}"
                fi
                RECOVERED=$((RECOVERED + 1))
                continue
            fi
        elif [[ -n "${ACQUIRED_AT}" ]]; then
            # Legacy exclusive mode: check acquired-at timestamp
            ACQUIRED_EPOCH=$(date -d "${ACQUIRED_AT}" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "${ACQUIRED_AT}" +%s 2>/dev/null || echo "0")
            LEASE_AGE=$(( NOW_EPOCH - ACQUIRED_EPOCH ))

            if [[ ${LEASE_AGE} -gt ${STALE_THRESHOLD} ]]; then
                LEASE_HOURS=$(( LEASE_AGE / 3600 ))
                log "STALE LEASE: ${CM_NAME} held by ${HOLDER} for ${LEASE_HOURS}h"

                if ! dry_run_guard "Would release stale lease on ${CM_NAME}"; then
                    RELEASED_CM=$(echo "${CM}" | jq --arg released_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
                        .metadata.labels["rosa-cluster-lease/status"] = "available"
                        | .metadata.annotations["rosa-cluster-lease/holder"] = ""
                        | .metadata.annotations["rosa-cluster-lease/build-id"] = ""
                        | .metadata.annotations["rosa-cluster-lease/released-at"] = $released_at
                        | .metadata.annotations["rosa-cluster-lease/recovered-by"] = "controller"
                    ')
                    if ! cas_replace_lease "${RELEASED_CM}"; then
                        log "${CM_NAME}: stale-lease recovery conflicted with a newer lease update; skipping"
                        echo "SKIPPED: ${CM_NAME} (lease changed during stale recovery)" >> "${REPORT}"
                        continue
                    fi
                fi
                RECOVERED=$((RECOVERED + 1))
                echo "RECOVERED: ${CM_NAME} (stale ${LEASE_HOURS}h)" >> "${REPORT}"
                continue
            fi
        fi
    fi

    # Check OCM health for in-use clusters (report only, no action while job is running)
    if [[ "${STATUS}" == "in-use" ]]; then
        ocm_check_cluster "${CLUSTER_ID}" "$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')"
        if [[ "${OCM_CHECK_RESULT}" == "unreachable" ]]; then
            echo "IN-USE: ${CM_NAME} by ${HOLDER} (OCM unreachable)" >> "${REPORT}"
        elif [[ "${OCM_CHECK_RESULT}" == "not-found" || "${OCM_CHECK_STATUS}" != "ready" ]]; then
            log "WARNING: ${CM_NAME} in-use by ${HOLDER} but OCM status is ${OCM_CHECK_RESULT}/${OCM_CHECK_STATUS}"
            UNHEALTHY=$((UNHEALTHY + 1))
            echo "IN-USE WARNING: ${CM_NAME} by ${HOLDER} (OCM: ${OCM_CHECK_STATUS:-${OCM_CHECK_RESULT}})" >> "${REPORT}"
        else
            HEALTHY=$((HEALTHY + 1))
            echo "IN-USE: ${CM_NAME} by ${HOLDER} (OCM: ${OCM_CHECK_STATUS})" >> "${REPORT}"
        fi
        continue
    fi

    # Reconcile provisioning clusters from their current OCM state
    if [[ "${STATUS}" == "provisioning" ]]; then
        ocm_check_cluster "${CLUSTER_ID}" "$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')"
        if [[ "${OCM_CHECK_RESULT}" == "unreachable" ]]; then
            log "WARNING: ${CM_NAME} OCM unreachable, skipping provisioning check"
            echo "SKIPPED: ${CM_NAME} (OCM unreachable)" >> "${REPORT}"
        elif [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
            log "STALE PROVISIONING: ${CM_NAME} no longer exists in OCM, removing ConfigMap"
            if dry_run_guard "Would delete stale provisioning ConfigMap ${CM_NAME}"; then
                echo "DRY RUN: ${CM_NAME} (stale provisioning, would remove)" >> "${REPORT}"
            elif lease_oc delete configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}"; then
                echo "STALE PROVISIONING: ${CM_NAME} (removed, will reprovision next run)" >> "${REPORT}"
            else
                log "WARNING: Failed to delete stale ConfigMap ${CM_NAME}"
                echo "STALE PROVISIONING: ${CM_NAME} (delete failed)" >> "${REPORT}"
            fi
            UNHEALTHY=$((UNHEALTHY + 1))
        elif [[ "${OCM_CHECK_STATUS}" == "ready" ]]; then
            API_URL=$(echo "${OCM_CHECK_RESPONSE}" | jq -r '.api.url // empty')
            ACTUAL_VERSION=$(echo "${OCM_CHECK_RESPONSE}" | jq -r '.openshift_version // empty')
            VERSION_LABEL=$(echo "${ACTUAL_VERSION}" | cut -d. -f1,2)
            if [[ -z "${API_URL}" || -z "${ACTUAL_VERSION}" ]]; then
                log "WARNING: Incomplete cluster data for ${CM_NAME}, leaving provisioning for retry"
                echo "SKIPPED: ${CM_NAME} (ready, incomplete cluster data)" >> "${REPORT}"
                continue
            fi
            # Admission gate: don't expose to checkout before dedicated-admins
            # RBAC has propagated. A provisioning lease that is ready in OCM but
            # not yet admitted stays provisioning for next run.
            if ! admit_cluster "${CLUSTER_ID}" "$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')"; then
                log "ADMISSION PENDING: ${CM_NAME} ready in OCM but RBAC not yet propagated; keeping provisioning"
                echo "ADMISSION PENDING: ${CM_NAME} (RBAC not ready)" >> "${REPORT}"
                HEALTHY=$((HEALTHY + 1))
                continue
            fi
            if dry_run_guard "Would mark ${CM_NAME} as available"; then
                echo "DRY RUN: ${CM_NAME} (ready, would mark available)" >> "${REPORT}"
            elif lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p "$(jq -n \
                --arg api_url "${API_URL}" --arg version "${ACTUAL_VERSION}" --arg version_label "${VERSION_LABEL}" '{
                    metadata: {labels: {"rosa-cluster-lease/status": "available", "rosa-cluster-lease/version": $version_label}},
                    data: {"api-url": $api_url, version: $version}
                }')"; then
                log "PROVISIONED: ${CM_NAME} is ready, restored to available"
                echo "PROVISIONED: ${CM_NAME} (available)" >> "${REPORT}"
            else
                log "WARNING: Failed to mark ${CM_NAME} as available"
                echo "SKIPPED: ${CM_NAME} (ready, patch failed)" >> "${REPORT}"
                continue
            fi
            HEALTHY=$((HEALTHY + 1))
        elif [[ "${OCM_CHECK_STATUS}" == "error" || "${OCM_CHECK_STATUS}" == "uninstalling" ]]; then
            log "UNHEALTHY: ${CM_NAME} OCM status is ${OCM_CHECK_STATUS}"
            if dry_run_guard "Would mark ${CM_NAME} as error"; then
                echo "DRY RUN: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS}, would mark error)" >> "${REPORT}"
            elif lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p "$(jq -n \
                --arg reason "OCM status: ${OCM_CHECK_STATUS}" --arg error_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{
                    metadata: {
                        labels: {"rosa-cluster-lease/status": "error"},
                        annotations: {"rosa-cluster-lease/error-reason": $reason, "rosa-cluster-lease/error-at": $error_at}
                    }
                }')"; then
                echo "UNHEALTHY: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS})" >> "${REPORT}"
            else
                log "WARNING: Failed to mark ${CM_NAME} as error"
                echo "UNHEALTHY: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS}, patch failed)" >> "${REPORT}"
            fi
            UNHEALTHY=$((UNHEALTHY + 1))
        elif [[ "${OCM_CHECK_STATUS}" == "pending" || "${OCM_CHECK_STATUS}" == "installing" || "${OCM_CHECK_STATUS}" == "waiting" ]]; then
            # Still building in OCM: not an error, but not usable capacity either.
            echo "PROVISIONING: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS})" >> "${REPORT}"
            PROVISIONING=$((PROVISIONING + 1))
        else
            log "WARNING: ${CM_NAME} has unexpected OCM state ${OCM_CHECK_STATUS}, leaving provisioning for retry"
            echo "SKIPPED: ${CM_NAME} (unexpected OCM state: ${OCM_CHECK_STATUS})" >> "${REPORT}"
        fi
        continue
    fi

    # A cluster is only ever marked maintenance transiently, while this
    # controller deletes it for refresh or version replacement. A prior run may
    # have crashed mid-operation, so reconcile the lease against OCM:
    #   - ready       -> the cluster was never deleted; restore it to available.
    #   - not-found   -> the cluster was deleted but its ConfigMap was not;
    #                    remove the orphaned record so provisioning can recreate
    #                    it. Left in place it blocks provisioning (the name still
    #                    exists) and is picked up by neither version replacement
    #                    (acts on available) nor retirement (acquires
    #                    available/error).
    #   - unreachable or still uninstalling -> leave it for a later run.
    if [[ "${STATUS}" == "maintenance" ]]; then
        ocm_check_cluster "${CLUSTER_ID}" "$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')"
        if [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
            log "MAINTENANCE RECOVERY: ${CM_NAME} cluster is gone from OCM; removing the orphaned maintenance record"
            if dry_run_guard "Would delete orphaned maintenance ConfigMap ${CM_NAME}"; then
                echo "MAINTENANCE RECOVERY: ${CM_NAME} (orphaned, would remove)" >> "${REPORT}"
            elif lease_oc delete configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}"; then
                echo "MAINTENANCE RECOVERY: ${CM_NAME} (orphaned record removed, will reprovision)" >> "${REPORT}"
            else
                log "WARNING: Failed to delete orphaned maintenance ConfigMap ${CM_NAME}"
                echo "MAINTENANCE RECOVERY: ${CM_NAME} (orphaned, delete failed)" >> "${REPORT}"
            fi
        elif [[ "${OCM_CHECK_STATUS}" == "ready" ]]; then
            CURRENT_VERSION=$(echo "${OCM_CHECK_RESPONSE}" | jq -r '.openshift_version // ""' 2>/dev/null || true)
            VERSION_LABEL=$(echo "${CURRENT_VERSION}" | cut -d. -f1,2)
            log "MAINTENANCE RECOVERY: ${CM_NAME} is ready in OCM but stuck in maintenance, restoring to available"
            if ! dry_run_guard "Would restore ${CM_NAME} to available"; then
                if lease_oc patch configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}" --type merge -p '{
                    "metadata": {
                        "labels": { "rosa-cluster-lease/status": "available", "rosa-cluster-lease/version": "'"${VERSION_LABEL}"'" }
                    },
                    "data": { "version": "'"${CURRENT_VERSION}"'" }
                }'; then
                    echo "MAINTENANCE RECOVERY: ${CM_NAME} (restored to available)" >> "${REPORT}"
                else
                    log "ERROR: Failed to restore ${CM_NAME} to available after maintenance recovery"
                fi
            else
                echo "MAINTENANCE RECOVERY: ${CM_NAME} (would restore to available, dry-run)" >> "${REPORT}"
            fi
        fi
        HEALTHY=$((HEALTHY + 1))
        continue
    fi

    # Retirement is owned by Phase 7. Keep the lease unavailable and avoid
    # health reconciliation changing its status while deletion is retried.
    if [[ "${STATUS}" == "retiring" ]]; then
        echo "RETIRING: ${CM_NAME} (deletion pending)" >> "${REPORT}"
        continue
    fi

    # Check OCM cluster status (available/error clusters)
    ocm_check_cluster "${CLUSTER_ID}" "$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')"

    if [[ "${OCM_CHECK_RESULT}" == "unreachable" ]]; then
        log "WARNING: ${CM_NAME} OCM unreachable (connectivity issue), skipping health check"
        echo "SKIPPED: ${CM_NAME} (OCM unreachable)" >> "${REPORT}"
        continue
    fi

    if [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
        log "UNHEALTHY: ${CM_NAME} no longer exists in OCM (deleted or expired)"
        if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error"; then
            ERROR_CM=$(echo "${CM}" | jq --arg error_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
                .metadata.labels["rosa-cluster-lease/status"] = "error"
                | .metadata.annotations["rosa-cluster-lease/error-reason"] = "Cluster deleted from OCM"
                | .metadata.annotations["rosa-cluster-lease/error-at"] = $error_at
            ')
            if ! cas_replace_lease "${ERROR_CM}"; then
                log "${CM_NAME}: error transition conflicted with a newer lease update; leaving it unchanged"
            fi
        fi
        UNHEALTHY=$((UNHEALTHY + 1))
        echo "UNHEALTHY: ${CM_NAME} (deleted from OCM)" >> "${REPORT}"
        continue
    fi

    if [[ "${OCM_CHECK_STATUS}" != "ready" ]]; then
        log "UNHEALTHY: ${CM_NAME} OCM status is ${OCM_CHECK_STATUS}"
        if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error"; then
            ERROR_CM=$(echo "${CM}" | jq --arg reason "OCM status: ${OCM_CHECK_STATUS}" --arg error_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
                .metadata.labels["rosa-cluster-lease/status"] = "error"
                | .metadata.annotations["rosa-cluster-lease/error-reason"] = $reason
                | .metadata.annotations["rosa-cluster-lease/error-at"] = $error_at
            ')
            if ! cas_replace_lease "${ERROR_CM}"; then
                log "${CM_NAME}: error transition conflicted with a newer lease update; leaving it unchanged"
            fi
        fi
        UNHEALTHY=$((UNHEALTHY + 1))
        echo "UNHEALTHY: ${CM_NAME} (OCM: ${OCM_CHECK_STATUS})" >> "${REPORT}"
        continue
    fi

    # RBAC smoke test: verify dedicated-admins group permissions are propagated.
    # This catches broken rbac-permissions-operator before clusters are leased,
    # preventing e2e test timeouts waiting for permissions that never arrive.
    #
    # A freshly provisioned cluster can reach OCM "ready" before the SyncSet that
    # carries the dedicated-admins RBAC has landed, so a single "no" does not
    # prove the cluster is broken. Re-probe over the same propagation window the
    # rosa-cluster-validate-rbac step uses (12 attempts, 15s apart) before
    # classifying the cluster. A single probe is enough when the cluster is
    # already labelled error -- it is classified, so waiting buys the run
    # nothing, and one that recovered answers "yes" on the first probe.
    # Otherwise the cluster retries for as long as the run's shared sleep
    # allowance lasts, which is one more attempt than the sleeps still left in
    # it, down to a single probe once it is exhausted.
    RBAC_RETRY_INTERVAL=15
    if [[ "${STATUS}" == "error" ]]; then
        RBAC_MAX_ATTEMPTS=1
    else
        RBAC_MAX_ATTEMPTS=$((RBAC_RETRY_BUDGET_REMAINING + 1))
    fi
    RBAC_KUBECONFIG=$(mktemp)
    trap 'rm -f "${RBAC_KUBECONFIG}"' EXIT
    RBAC_CHECK_FAILED=false
    if ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/credentials" 2>/dev/null \
        | jq -r '.kubeconfig // empty' > "${RBAC_KUBECONFIG}" 2>/dev/null \
        && [[ -s "${RBAC_KUBECONFIG}" ]]; then
        RBAC_ATTEMPT=0
        RBAC_STARTED=${SECONDS}
        while true; do
            RBAC_ATTEMPT=$((RBAC_ATTEMPT + 1))
            RBAC_RESULT=$(oc auth can-i create configmaps \
                --as=dedicated-admin-check --as-group=dedicated-admins \
                -n dedicated-admin \
                --request-timeout=30s \
                --kubeconfig="${RBAC_KUBECONFIG}" 2>&1) || true
            if [[ "${RBAC_RESULT}" == "yes" ]]; then
                break
            fi
            if [[ "${RBAC_RESULT}" != "no" ]]; then
                log "WARNING: ${CM_NAME} RBAC check inconclusive (connectivity issue?), skipping"
                break
            fi
            if [[ "${RBAC_ATTEMPT}" -ge "${RBAC_MAX_ATTEMPTS}" ]]; then
                log "UNHEALTHY: ${CM_NAME} RBAC check failed - dedicated-admins cannot create configmaps after ${RBAC_ATTEMPT} attempt(s) over $((SECONDS - RBAC_STARTED))s"
                RBAC_CHECK_FAILED=true
                break
            fi
            log "${CM_NAME} RBAC check returned 'no' (attempt ${RBAC_ATTEMPT}/${RBAC_MAX_ATTEMPTS}), dedicated-admins RBAC may still be propagating, retrying in ${RBAC_RETRY_INTERVAL}s"
            RBAC_RETRY_BUDGET_REMAINING=$((RBAC_RETRY_BUDGET_REMAINING - 1))
            sleep "${RBAC_RETRY_INTERVAL}"
        done
    else
        log "WARNING: ${CM_NAME} could not retrieve cluster kubeconfig for RBAC check, skipping"
    fi
    rm -f "${RBAC_KUBECONFIG}"
    trap - EXIT

    if [[ "${RBAC_CHECK_FAILED}" == "true" ]]; then
        if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error (RBAC)"; then
            ERROR_CM=$(echo "${CM}" | jq --arg error_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
                .metadata.labels["rosa-cluster-lease/status"] = "error"
                | .metadata.annotations["rosa-cluster-lease/error-reason"] = "RBAC: dedicated-admins permissions not functional"
                | .metadata.annotations["rosa-cluster-lease/error-at"] = $error_at
            ')
            if ! cas_replace_lease "${ERROR_CM}"; then
                log "${CM_NAME}: RBAC error transition conflicted with a newer lease update; leaving it unchanged"
            fi
        fi
        UNHEALTHY=$((UNHEALTHY + 1))
        echo "UNHEALTHY: ${CM_NAME} (RBAC: dedicated-admins broken)" >> "${REPORT}"
        continue
    fi

    # PKO health check: detect ClusterPackages stuck on "refusing adoption"
    # and repair CRD ownership labels so PKO can re-adopt.
    PKO_KUBECONFIG=$(mktemp)
    trap 'rm -f "${PKO_KUBECONFIG}"' EXIT
    PKO_CHECK_FAILED=false
    # Whether this iteration actually observed ClusterPackage health. Only a
    # conclusive read may clear a ClusterPackage error in the restore branch.
    PKO_CHECK_CONCLUSIVE=false
    if ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/credentials" 2>/dev/null \
        | jq -r '.kubeconfig // empty' > "${PKO_KUBECONFIG}" 2>/dev/null \
        && [[ -s "${PKO_KUBECONFIG}" ]]; then
        STUCK_PKGS=$(oc get clusterpackage -l "hive.openshift.io/managed=true" \
            -o json --kubeconfig="${PKO_KUBECONFIG}" 2>/dev/null \
            | jq -r '.items[] | select(.status.conditions[]? | select(.type=="Progressing" and (.message // "" | contains("refusing adoption")))) | .metadata.name + "|" + (.status.conditions[] | select(.type=="Progressing") | .message)' 2>/dev/null) || true
        if [[ -n "${STUCK_PKGS}" ]]; then
            while IFS='|' read -r PKG_NAME PKG_MSG; do
                [[ -z "${PKG_NAME}" ]] && continue
                # Parse CRD name from message format: "object /<crd-name> kind:CustomResourceDefinition"
                CRD_NAME=$(echo "${PKG_MSG}" | sed -n 's|.*object /\([^ ]*\) kind:CustomResourceDefinition.*|\1|p')
                if [[ -z "${CRD_NAME}" ]]; then
                    log "WARNING: ${CM_NAME} could not parse CRD name from PKO error: ${PKG_MSG}"
                    continue
                fi
                # Check the CRD's instance label
                CRD_INSTANCE=$(oc get crd "${CRD_NAME}" \
                    -o jsonpath='{.metadata.labels.package-operator\.run/instance}' \
                    --kubeconfig="${PKO_KUBECONFIG}" 2>/dev/null || true)
                if [[ "${CRD_INSTANCE}" != "${PKG_NAME}" ]]; then
                    log "Repairing CRD ${CRD_NAME} ownership: instance=${CRD_INSTANCE:-<empty>} -> ${PKG_NAME}"
                    if dry_run_guard "Would repair CRD ${CRD_NAME} ownership for ${PKG_NAME}"; then continue; fi
                    if ! oc patch crd "${CRD_NAME}" --type merge \
                        -p '{"metadata":{"ownerReferences":[],"labels":{"package-operator.run/instance":"'"${PKG_NAME}"'"}}}' \
                        --kubeconfig="${PKO_KUBECONFIG}" 2>/dev/null; then
                        log "UNHEALTHY: ${CM_NAME} PKO CRD repair failed for ${CRD_NAME}"
                        PKO_CHECK_FAILED=true
                    else
                        log "Repaired CRD ${CRD_NAME} for ClusterPackage ${PKG_NAME}"
                    fi
                fi
            done <<< "${STUCK_PKGS}"
        fi

        # ClusterPackage check: a lease must carry the full expected managed
        # operator set, each Available. This enforces both the expected set
        # (missing packages) and health (present but not Available), taking over
        # the quarantine the report-only health job no longer performs. The error
        # reason uses the health job's "missing:<name> degraded:<name>" format.
        if [[ "${PKO_CHECK_FAILED}" != "true" ]] \
            && CP_LIST_JSON=$(oc get clusterpackage -l "hive.openshift.io/managed=true" \
                -o json --kubeconfig="${PKO_KUBECONFIG}" 2>/dev/null) \
            && [[ -n "${CP_LIST_JSON}" ]]; then
            # A successful list is proof ClusterPackage health was observed this
            # run, which is what lets the restore branch clear a ClusterPackage
            # error below.
            PKO_CHECK_CONCLUSIVE=true

            # Expected package set: per-type override, then generic override, then
            # the built-in default.
            CLUSTER_TYPE_LABEL=$(echo "${CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // "classic-sts"')
            # Resolve the expected set from the config snapshot already loaded in
            # Phase 1 (DESIRED_CM), not a fresh read: a transient reread failure
            # must not silently drop a configured override and fall back to the
            # built-in default, which could error a cluster for a package it was
            # configured not to need. Per-type override, then generic, then default.
            EXPECTED_CPS=$(echo "${DESIRED_CM}" | jq -r --arg key "expected-clusterpackages-${CLUSTER_TYPE_LABEL}" '.data[$key] // .data["expected-clusterpackages"] // ""')
            if [[ -z "${EXPECTED_CPS}" ]]; then
                EXPECTED_CPS="${CP_KNOWN_PACKAGES}"
            fi

            CP_ISSUES=""
            ACTUAL_CP_NAMES=$(echo "${CP_LIST_JSON}" | jq -r '.items[].metadata.name' 2>/dev/null | sort) || ACTUAL_CP_NAMES=""
            for expected_cp in ${EXPECTED_CPS}; do
                if ! echo "${ACTUAL_CP_NAMES}" | grep -qx "${expected_cp}"; then
                    CP_ISSUES="${CP_ISSUES}missing:${expected_cp} "
                fi
            done
            DEGRADED_CP=$(echo "${CP_LIST_JSON}" | jq -r '.items[] |
                    select(any(.status.conditions[]?;
                        .type == "Available" and .status == "True") | not) |
                    .metadata.name' 2>/dev/null | head -n1) || true
            if [[ -n "${DEGRADED_CP}" ]]; then
                CP_ISSUES="${CP_ISSUES}degraded:${DEGRADED_CP} "
            fi

            if [[ -n "${CP_ISSUES}" ]]; then
                CP_ISSUES="${CP_ISSUES% }"
                log "UNHEALTHY: ${CM_NAME} ClusterPackage issues: ${CP_ISSUES}"
                if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error (ClusterPackage)"; then
                    ERROR_CM=$(echo "${CM}" | jq --arg reason "ClusterPackage: ${CP_ISSUES}" --arg error_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
                        .metadata.labels["rosa-cluster-lease/status"] = "error"
                        | .metadata.annotations["rosa-cluster-lease/error-reason"] = $reason
                        | .metadata.annotations["rosa-cluster-lease/error-at"] = $error_at
                    ')
                    if ! cas_replace_lease "${ERROR_CM}"; then
                        log "${CM_NAME}: ClusterPackage error transition conflicted with a newer lease update; leaving it unchanged"
                    fi
                fi
                rm -f "${PKO_KUBECONFIG}"
                trap - EXIT
                UNHEALTHY=$((UNHEALTHY + 1))
                echo "UNHEALTHY: ${CM_NAME} (ClusterPackage: ${CP_ISSUES})" >> "${REPORT}"
                continue
            fi
        fi
    else
        log "WARNING: ${CM_NAME} could not retrieve cluster kubeconfig for PKO check, skipping"
    fi
    rm -f "${PKO_KUBECONFIG}"
    trap - EXIT

    if [[ "${PKO_CHECK_FAILED}" == "true" ]]; then
        if [[ "${STATUS}" != "error" ]] && ! dry_run_guard "Would mark ${CM_NAME} as error (PKO)"; then
            ERROR_CM=$(echo "${CM}" | jq --arg error_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
                .metadata.labels["rosa-cluster-lease/status"] = "error"
                | .metadata.annotations["rosa-cluster-lease/error-reason"] = "PKO: CRD ownership repair failed"
                | .metadata.annotations["rosa-cluster-lease/error-at"] = $error_at
            ')
            if ! cas_replace_lease "${ERROR_CM}"; then
                log "${CM_NAME}: PKO error transition conflicted with a newer lease update; leaving it unchanged"
            fi
        fi
        UNHEALTHY=$((UNHEALTHY + 1))
        echo "UNHEALTHY: ${CM_NAME} (PKO: CRD ownership repair failed)" >> "${REPORT}"
        continue
    fi

    # Restore clusters that recovered from error. The controller owns recovery
    # now (the health job is report-only), so ClusterPackage errors are restored
    # here too -- but only when this run's ClusterPackage read was conclusive and
    # found no degraded package. An inconclusive read (kubeconfig or list
    # unavailable) retains the error rather than handing a possibly-broken
    # cluster to checkout. The restore is a CAS replace so it cancels instead of
    # clobbering a concurrent lease update.
    if [[ "${STATUS}" == "error" ]]; then
        ERROR_REASON=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/error-reason"] // ""')
        if [[ "${ERROR_REASON}" == ClusterPackage:* && "${PKO_CHECK_CONCLUSIVE}" != "true" ]]; then
            log "SKIPPING RESTORE: ${CM_NAME} ClusterPackage recovery unconfirmed (inconclusive read), retaining error"
            echo "SKIPPED RESTORE: ${CM_NAME} (ClusterPackage read inconclusive)" >> "${REPORT}"
            UNHEALTHY=$((UNHEALTHY + 1))
            continue
        fi
        log "RESTORED: ${CM_NAME} is healthy again"
        if ! dry_run_guard "Would restore ${CM_NAME} to available"; then
            RESTORED_CM=$(echo "${CM}" | jq '
                .metadata.labels["rosa-cluster-lease/status"] = "available"
                | .metadata.annotations["rosa-cluster-lease/error-reason"] = ""
                | .metadata.annotations["rosa-cluster-lease/error-at"] = ""
            ')
            if ! cas_replace_lease "${RESTORED_CM}"; then
                log "${CM_NAME}: restore conflicted with a newer lease update; leaving it unchanged"
                echo "RESTORE SKIPPED: ${CM_NAME} (lease changed during restore)" >> "${REPORT}"
                UNHEALTHY=$((UNHEALTHY + 1))
                continue
            fi
        fi
        echo "RESTORED: ${CM_NAME}" >> "${REPORT}"
    fi

    HEALTHY=$((HEALTHY + 1))
done

# ---------------------------------------------------------------
# Phase 4.5: Cluster Refresh (age-based rotation)
# ---------------------------------------------------------------
if [[ "${MAX_CLUSTER_AGE_HOURS}" -eq 0 ]]; then
    log "Phase 4.5: Cluster refresh skipped (MAX_CLUSTER_AGE_HOURS=0)"
else
    log "Phase 4.5: Checking for clusters to refresh (max age: ${MAX_CLUSTER_AGE_HOURS}h)"

    CURRENT_DAY=$(date +%u)
    if [[ "${CURRENT_DAY}" != "${REFRESH_DAY}" ]]; then
        log "Phase 4.5: Skipping refresh (today=${CURRENT_DAY}, refresh day=${REFRESH_DAY})"
    else
        log "Phase 4.5: Refresh day matched (day=${CURRENT_DAY}), scanning available clusters"

        REFRESH_COUNT=0
        REFRESH_REMAINING=0

        AVAILABLE_CMS=$(lease_oc get configmaps -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true,rosa-cluster-lease/status=available" -o json 2>/dev/null || echo '{"items":[]}')
        AVAILABLE_COUNT=$(echo "${AVAILABLE_CMS}" | jq '.items | length')

        for i in $(seq 0 $((AVAILABLE_COUNT - 1))); do
            CM=$(echo "${AVAILABLE_CMS}" | jq ".items[${i}]")
            CM_NAME=$(echo "${CM}" | jq -r '.metadata.name')
            CLUSTER_ID=$(echo "${CM}" | jq -r '.data["cluster-id"]')
            REGISTERED_AT=$(echo "${CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/registered-at"] // ""')

            if [[ -z "${REGISTERED_AT}" ]]; then
                log "WARNING: ${CM_NAME} has no registered-at annotation, skipping refresh check"
                continue
            fi

            REGISTERED_EPOCH=$(date -d "${REGISTERED_AT}" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "${REGISTERED_AT}" +%s 2>/dev/null || true)
            if [[ -z "${REGISTERED_EPOCH}" || "${REGISTERED_EPOCH}" == "0" ]]; then
                log "WARNING: ${CM_NAME} has unparseable registered-at '${REGISTERED_AT}', skipping refresh check"
                continue
            fi
            AGE_SECONDS=$(( NOW_EPOCH - REGISTERED_EPOCH ))
            AGE_HOURS=$(( AGE_SECONDS / 3600 ))

            if [[ ${AGE_HOURS} -gt ${MAX_CLUSTER_AGE_HOURS} ]]; then
                if [[ ${REFRESH_COUNT} -ge ${MAX_REFRESH_PER_RUN} ]]; then
                    log "Stagger limit reached (${MAX_REFRESH_PER_RUN}), deferring remaining refreshes to next run"
                    REFRESH_REMAINING=$((REFRESH_REMAINING + 1))
                    continue
                fi

                log "REFRESH: Cluster ${CM_NAME} is ${AGE_HOURS}h old (max: ${MAX_CLUSTER_AGE_HOURS}), marking for replacement"
                echo "REFRESH: ${CM_NAME} (age: ${AGE_HOURS}h, max: ${MAX_CLUSTER_AGE_HOURS}h)" >> "${REPORT}"

                if dry_run_guard "Would refresh ${CM_NAME}"; then
                    REFRESH_COUNT=$((REFRESH_COUNT + 1))
                    continue
                fi

                CLUSTER_OCM_ENV=$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')
                CLUSTER_TYPE=$(echo "${CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // "classic-sts"')
                ocm_ensure_env "${CLUSTER_OCM_ENV}"

                # Acquire with CAS so a checkout that claimed this cluster after
                # the list wins and we never delete a cluster that is in use.
                MAINT_CM=$(echo "${CM}" | jq '.metadata.labels["rosa-cluster-lease/status"] = "maintenance"')
                if ! cas_replace_lease "${MAINT_CM}"; then
                    log "${CM_NAME}: refresh acquisition conflicted; leaving the current lease holder untouched"
                    continue
                fi
                if ! delete_cluster "${CLUSTER_ID}" "${CLUSTER_TYPE}"; then
                    # Deletion may have been submitted but not confirmed; leave the
                    # lease in maintenance so checkout cannot claim a cluster that is
                    # being deleted. The Phase 4 maintenance-recovery reconciles it
                    # next run (restore if still ready, remove the orphan if gone).
                    log "WARNING: ${CM_NAME}: delete_cluster did not confirm removal; leaving it in maintenance for reconciliation"
                    continue
                fi
                lease_oc delete configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}"

                REFRESH_COUNT=$((REFRESH_COUNT + 1))
                log "Deleted ${CM_NAME} for refresh. Replacement will be provisioned on next reconcile."
            fi
        done

        log "Refreshed ${REFRESH_COUNT} clusters, ${REFRESH_REMAINING} remaining for next run"
    fi
fi

# ---------------------------------------------------------------
# Phase 5: Replace unhealthy clusters
# ---------------------------------------------------------------
log "Phase 5: Checking for clusters to replace"

ACTUAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true,rosa-cluster-lease/status=error" -o json 2>/dev/null || echo '{"items":[]}')
ERROR_COUNT=$(echo "${ACTUAL_CMS}" | jq '.items | length')

for i in $(seq 0 $((ERROR_COUNT - 1))); do
    CM=$(echo "${ACTUAL_CMS}" | jq ".items[${i}]")
    CM_NAME=$(echo "${CM}" | jq -r '.metadata.name')
    CLUSTER_ID=$(echo "${CM}" | jq -r '.data["cluster-id"]')
    ERROR_AT=$(echo "${CM}" | jq -r '(.metadata.annotations["rosa-cluster-lease/error-at"] | select(. != "")) // .metadata.creationTimestamp // ""')

    if [[ -z "${ERROR_AT}" ]]; then
        continue
    fi

    ERROR_AGE=$(error_age_seconds "${ERROR_AT}")

    if [[ ${ERROR_AGE} -lt ${ERROR_THRESHOLD} ]]; then
        log "${CM_NAME}: in error for $((ERROR_AGE / 60))m, threshold is $((ERROR_THRESHOLD / 60))m. Waiting."
        continue
    fi

    log "REPLACE: ${CM_NAME} has been in error for $((ERROR_AGE / 3600))h, deleting"
    echo "REPLACE: ${CM_NAME} (error for $((ERROR_AGE / 3600))h)" >> "${REPORT}"

    if dry_run_guard "Would delete and replace ${CM_NAME}"; then
        continue
    fi

    CLUSTER_OCM_ENV=$(echo "${CM}" | jq -r '.data["ocm-env"] // "staging"')
    CLUSTER_TYPE=$(echo "${CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // "classic-sts"')
    ocm_ensure_env "${CLUSTER_OCM_ENV}"

    ocm_check_cluster "${CLUSTER_ID}" "${CLUSTER_OCM_ENV}"
    if [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
        log "${CM_NAME}: cluster already deleted from OCM, skipping delete_cluster"
    else
        if ! delete_cluster "${CLUSTER_ID}" "${CLUSTER_TYPE}"; then
            log "WARNING: delete_cluster failed for ${CM_NAME}, preserving ConfigMap"
            continue
        fi
    fi

    # Remove the ConfigMap (next reconcile will provision a replacement)
    lease_oc delete configmap "${CM_NAME}" -n "${LEASE_NAMESPACE}"
    log "Deleted ${CM_NAME}. Replacement will be provisioned on next reconcile."
done

# ---------------------------------------------------------------
# Phase 5.5: Calculate the desired state on the reconciled inventory
# ---------------------------------------------------------------
# Health, refresh, and replacement above have settled cluster statuses for this
# run. For autoscaling, compute the scale decision now, against a fresh snapshot,
# so usable capacity is counted after reconciliation instead of before it -- this
# keeps a soon-to-recover error cluster from being miscounted as lost capacity
# and triggering a spurious scale-up. The configuration was already parsed and
# validated in Phase 1 (static desired names are fully resolved there), so only
# the capacity calculation happens here.
log "Phase 5.5: Selecting desired state on the reconciled inventory"

if ! ACTUAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null); then
    log "ERROR: Cannot read the reconciled lease inventory; refusing to select desired state"
    exit 1
fi
ACTUAL_COUNT=$(echo "${ACTUAL_CMS}" | jq '.items | length')
log "Reconciled inventory: ${ACTUAL_COUNT} cluster(s)"

if [[ "${AUTOSCALING_ENABLED}" == "true" ]]; then
    if ! DESIRED_NAMES=$(build_autoscaling_desired "${AUTOSCALING_POOLS}" "${ACTUAL_CMS}"); then
        log "ERROR: Failed to build autoscaled desired state; refusing to acquire new retirements"
        if ! complete_inflight_retirements; then
            log "ERROR: Failed to complete in-flight retirements"
        fi
        exit 1
    fi
    DESIRED_COUNT=$(echo "${DESIRED_NAMES}" | jq -s 'length')
    if [[ "${DESIRED_COUNT}" -eq 0 ]]; then
        log "ERROR: Selected desired state is empty, refusing to reconcile (would decommission all clusters)"
        exit 1
    fi
    if ! echo "${DESIRED_NAMES}" | jq -s -e '
        all(.[]; .type == "classic-sts" or .type == "osd-aws" or .type == "osd-gcp")
    ' >/dev/null; then
        log "ERROR: Selected desired state contains an unsupported cluster type"
        exit 1
    fi
    log "Desired clusters: ${DESIRED_COUNT} (autoscaled)"
else
    # Static DESIRED_NAMES was parsed, defaulted, and validated in Phase 1.
    log "Desired clusters: ${DESIRED_COUNT} (static)"
fi

# ---------------------------------------------------------------
# Phase 5.6: Provision missing clusters / enact scale-up
# ---------------------------------------------------------------
log "Phase 5.6: Checking for missing clusters"
provision_missing_clusters

# ---------------------------------------------------------------
# Phase 6: Replace clusters whose desired version changed
# ---------------------------------------------------------------
# Lease clusters are never upgraded in place. When a desired cluster's minor
# version no longer matches the running cluster, the idle (available) cluster is
# deleted here so the provisioning phase recreates it at the desired version on
# the next reconcile. In-use clusters keep running and are replaced on a later
# run once they are released.
log "Phase 6: Checking for clusters to replace on version change"

# Bound how many clusters version replacement deletes per run (shared concept
# with refresh), so a pool whose idle leases are all on the old version is not
# emptied in a single reconcile.
VERSION_REPLACE_COUNT=0

while IFS= read -r cluster_json; do
    [[ -z "${cluster_json}" ]] && continue

    NAME=$(echo "${cluster_json}" | jq -r '.name')
    DESIRED_VERSION=$(echo "${cluster_json}" | jq -r '.version // ""')

    [[ -z "${DESIRED_VERSION}" ]] && continue

    # Get actual cluster info
    ACTUAL_CM=$(lease_oc get configmap "${NAME}" -n "${LEASE_NAMESPACE}" -o json 2>/dev/null || echo "")
    [[ -z "${ACTUAL_CM}" ]] && continue

    ACTUAL_VERSION=$(echo "${ACTUAL_CM}" | jq -r '.data.version // ""')
    STATUS=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/status"]')
    CLUSTER_ID=$(echo "${ACTUAL_CM}" | jq -r '.data["cluster-id"]')

    [[ -z "${ACTUAL_VERSION}" ]] && continue

    # Only replace idle (available) clusters; in-use ones are replaced after release.
    if [[ "${STATUS}" != "available" ]]; then
        continue
    fi

    # Replace only when the running version differs from the desired one. The
    # desired value is normally a minor ("4.22"), matched against the running
    # minor; it may also be pinned to a full patch version ("4.22.18"), so match
    # the full running version too. Otherwise a cluster already on that exact patch
    # would be needlessly deleted and recreated every run.
    ACTUAL_MINOR=$(echo "${ACTUAL_VERSION}" | cut -d. -f1,2)
    if [[ "${ACTUAL_MINOR}" == "${DESIRED_VERSION}" || "${ACTUAL_VERSION}" == "${DESIRED_VERSION}" ]]; then
        continue
    fi

    CHANNEL=$(echo "${cluster_json}" | jq -r '.["channel-group"] // "stable"')
    CLUSTER_OCM_ENV=$(echo "${ACTUAL_CM}" | jq -r '.data["ocm-env"] // "staging"')
    CLUSTER_TYPE=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // "classic-sts"')
    ocm_ensure_env "${CLUSTER_OCM_ENV}"

    # Confirm the desired version is actually provisionable -- with the same type,
    # channel, and OCM environment provisioning will use -- BEFORE deleting the
    # current cluster. A nonexistent desired version (a typo, or one not yet in
    # the channel) would otherwise delete a healthy lease that the next run cannot
    # recreate, leaving the pool permanently short.
    if [[ -z "$(resolve_version "${CLUSTER_TYPE}" "${DESIRED_VERSION}" "${CHANNEL}")" ]]; then
        log "WARNING: ${NAME}: desired version ${DESIRED_VERSION} (${CHANNEL}) is not provisionable for ${CLUSTER_TYPE}; keeping the current cluster available"
        echo "VERSION REPLACE DEFERRED: ${NAME} (${DESIRED_VERSION} not provisionable)" >> "${REPORT}"
        continue
    fi

    # Never empty a pool for version replacement: stagger deletions per run and
    # keep at least the pool floor usable (the autoscaling minimum, or 1 in static
    # mode). Provisioning only recreates missing names on a later reconcile, so
    # deleting every idle lease at once would fail checkouts until then.
    if (( VERSION_REPLACE_COUNT >= MAX_REFRESH_PER_RUN )); then
        log "${NAME}: version replacement deferred; per-run limit ${MAX_REFRESH_PER_RUN} reached"
        echo "VERSION REPLACE DEFERRED: ${NAME} (per-run limit)" >> "${REPORT}"
        continue
    fi
    POOL_ENV=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/env"] // ""')
    VERSION_REPLACE_FLOOR=1
    if [[ "${AUTOSCALING_ENABLED}" == "true" ]]; then
        VERSION_REPLACE_FLOOR=$(echo "${AUTOSCALING_POOLS}" | jq -sr --arg type "${CLUSTER_TYPE}" --arg env "${POOL_ENV}" '[.[] | select(.type == $type and .env == $env)][0]["min-replicas"] // "1"')
        [[ "${VERSION_REPLACE_FLOOR}" =~ ^[1-9][0-9]?$ ]] || VERSION_REPLACE_FLOOR=1
    fi
    if ! LIVE_POOL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null); then
        log "WARNING: ${NAME}: cannot refresh ${CLUSTER_TYPE}/${POOL_ENV} membership; deferring version replacement"
        continue
    fi
    LIVE_USABLE=$(echo "${LIVE_POOL_CMS}" | jq --arg type "${CLUSTER_TYPE}" --arg env "${POOL_ENV}" '
        [.items[] | select(
            .metadata.labels["rosa-cluster-lease/type"] == $type
            and .metadata.labels["rosa-cluster-lease/env"] == $env
            and (
                .metadata.labels["rosa-cluster-lease/status"] == "available"
                or .metadata.labels["rosa-cluster-lease/status"] == "in-use"
            )
        )] | length
    ')
    # Single-lease pools need progress: allow replacement even at floor (1->0
    # briefly) to avoid deadlock where provisioning skips existing name and
    # replacement is forever deferred. Next run provisions the new version.
    if (( LIVE_USABLE < VERSION_REPLACE_FLOOR )) || (( LIVE_USABLE == VERSION_REPLACE_FLOOR && LIVE_USABLE > 1 )); then
        log "${NAME}: version replacement deferred; ${CLUSTER_TYPE}/${POOL_ENV} has ${LIVE_USABLE} usable, floor ${VERSION_REPLACE_FLOOR}"
        echo "VERSION REPLACE DEFERRED: ${NAME} (would drop ${CLUSTER_TYPE}/${POOL_ENV} below ${VERSION_REPLACE_FLOOR} usable)" >> "${REPORT}"
        continue
    fi

    log "VERSION REPLACE: ${NAME} running ${ACTUAL_VERSION} (minor ${ACTUAL_MINOR}) != desired ${DESIRED_VERSION}, deleting for replacement"
    echo "VERSION REPLACE: ${NAME} ${ACTUAL_MINOR} -> ${DESIRED_VERSION}" >> "${REPORT}"

    if dry_run_guard "Would delete ${NAME} for version replacement"; then
        continue
    fi

    # Acquire with CAS so a checkout that claimed this cluster after we read it
    # wins and we never delete a cluster that is in use.
    MAINT_CM=$(echo "${ACTUAL_CM}" | jq '.metadata.labels["rosa-cluster-lease/status"] = "maintenance"')
    if ! cas_replace_lease "${MAINT_CM}"; then
        log "${NAME}: version-replacement acquisition conflicted; leaving the current lease holder untouched"
        continue
    fi

    ocm_check_cluster "${CLUSTER_ID}" "${CLUSTER_OCM_ENV}"
    if [[ "${OCM_CHECK_RESULT}" == "not-found" ]]; then
        log "${NAME}: cluster already deleted from OCM, skipping delete_cluster"
    elif ! delete_cluster "${CLUSTER_ID}" "${CLUSTER_TYPE}"; then
        # The deletion may have been submitted but not confirmed within the polling
        # budget. Leave the lease in maintenance rather than returning it to
        # available, so checkout cannot claim a cluster that is being deleted. The
        # Phase 4 maintenance-recovery reconciles it next run: restore it if OCM
        # still reports it ready, or remove the orphan once the cluster is gone.
        log "WARNING: ${NAME}: delete_cluster did not confirm removal; leaving it in maintenance for reconciliation"
        echo "VERSION REPLACE PENDING: ${NAME} (deletion unconfirmed)" >> "${REPORT}"
        continue
    fi

    lease_oc delete configmap "${NAME}" -n "${LEASE_NAMESPACE}"
    VERSION_REPLACE_COUNT=$((VERSION_REPLACE_COUNT + 1))
    log "Deleted ${NAME} for version replacement. Replacement will be provisioned on next reconcile."
done < <(echo "${DESIRED_NAMES}")

# ---------------------------------------------------------------
# Phase 7: Decommission unwanted clusters
# ---------------------------------------------------------------
log "Phase 7: Checking for clusters to decommission"

ACTUAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null || echo '{"items":[]}')
ACTUAL_COUNT=$(echo "${ACTUAL_CMS}" | jq '.items | length')

for i in $(seq 0 $((ACTUAL_COUNT - 1))); do
    ACTUAL_CM=$(echo "${ACTUAL_CMS}" | jq ".items[${i}]")
    CM_NAME=$(echo "${ACTUAL_CM}" | jq -r '.metadata.name')
    STATUS=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/status"]')

    # Check if this cluster is still desired
    IS_DESIRED=$(echo "${DESIRED_NAMES}" | jq -r --arg name "${CM_NAME}" 'select(.name == $name) | .name' 2>/dev/null || true)
    if [[ -n "${IS_DESIRED}" && "${STATUS}" != "retiring" ]]; then
        continue
    fi

    # Only acquire available/error clusters for retirement. A retiring cluster
    # was acquired by an earlier run whose deletion needs to be retried.
    if [[ "${STATUS}" != "available" && "${STATUS}" != "error" && "${STATUS}" != "retiring" ]]; then
        log "${CM_NAME}: not in desired state but status is ${STATUS}, waiting"
        continue
    fi

    # A refresh earlier in this run may have removed a member after the
    # autoscaling plan was built. Recount before acquiring a new retirement so
    # sequential retirements cannot reduce the live pool below its minimum.
    if [[ "${AUTOSCALING_ENABLED}" == "true" && "${STATUS}" != "retiring" ]]; then
        POOL_TYPE=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // ""')
        POOL_ENV=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/env"] // ""')
        POOL_MIN=$(echo "${AUTOSCALING_POOLS}" | jq -sr --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '
            [.[] | select(.type == $type and .env == $env)][0]["min-replicas"] // empty
        ')
        if [[ ! "${POOL_MIN}" =~ ^[1-9][0-9]?$ ]]; then
            log "WARNING: Cannot determine autoscaling minimum for ${POOL_TYPE}/${POOL_ENV}; deferring retirement of ${CM_NAME}"
            continue
        fi
        if ! LIVE_POOL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null); then
            log "WARNING: Cannot refresh ${POOL_TYPE}/${POOL_ENV} membership; deferring retirement of ${CM_NAME}"
            continue
        fi
        LIVE_POOL_COUNT=$(echo "${LIVE_POOL_CMS}" | jq --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '
            [.items[] | select(
                .metadata.labels["rosa-cluster-lease/type"] == $type
                and .metadata.labels["rosa-cluster-lease/env"] == $env
                and .metadata.labels["rosa-cluster-lease/status"] != "retiring"
            )] | length
        ')
        if (( LIVE_POOL_COUNT <= POOL_MIN )); then
            log "${CM_NAME}: retirement deferred; ${POOL_TYPE}/${POOL_ENV} has ${LIVE_POOL_COUNT} non-retiring member(s), minimum is ${POOL_MIN}"
            continue
        fi
        LIVE_USABLE_COUNT=$(echo "${LIVE_POOL_CMS}" | jq --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '
            [.items[] | select(
                .metadata.labels["rosa-cluster-lease/type"] == $type
                and .metadata.labels["rosa-cluster-lease/env"] == $env
                and (
                    .metadata.labels["rosa-cluster-lease/status"] == "available"
                    or .metadata.labels["rosa-cluster-lease/status"] == "in-use"
                )
            )] | length
        ')
        if (( LIVE_USABLE_COUNT == 0 )); then
            log "${CM_NAME}: retirement deferred; ${POOL_TYPE}/${POOL_ENV} has no usable members"
            continue
        fi
        if [[ "${STATUS}" == "available" ]] && (( LIVE_USABLE_COUNT <= 1 )); then
            log "${CM_NAME}: retirement deferred; it is the last usable member of ${POOL_TYPE}/${POOL_ENV}"
            continue
        fi

        POOL_SCALE_DOWN_BY_UTILIZATION=$(echo "${DESIRED_NAMES}" | jq -sr --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '
            [.[] | select(.type == $type and .env == $env)][0]["_autoscaling-scale-down-by-utilization"] // false
        ')
        POOL_DOWN_THRESHOLD=$(echo "${DESIRED_NAMES}" | jq -sr --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '
            [.[] | select(.type == $type and .env == $env)][0]["_autoscaling-down-threshold"] // empty
        ')
        if [[ "${POOL_SCALE_DOWN_BY_UTILIZATION}" == "true" ]]; then
            if [[ ! "${POOL_DOWN_THRESHOLD}" =~ ^(0|[1-9][0-9]?)$ ]]; then
                log "WARNING: Cannot determine the scale-down threshold for ${POOL_TYPE}/${POOL_ENV}; deferring retirement of ${CM_NAME}"
                continue
            fi
            LIVE_IN_USE_COUNT=$(echo "${LIVE_POOL_CMS}" | jq --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '
                [.items[] | select(
                    .metadata.labels["rosa-cluster-lease/type"] == $type
                    and .metadata.labels["rosa-cluster-lease/env"] == $env
                    and .metadata.labels["rosa-cluster-lease/status"] == "in-use"
                )] | length
            ')
            LIVE_UTILIZATION=$(awk -v used="${LIVE_IN_USE_COUNT}" -v capacity="${LIVE_USABLE_COUNT}" 'BEGIN { printf "%.6f", 100 * used / capacity }')
            if ! float_less_or_equal "${LIVE_UTILIZATION}" "${POOL_DOWN_THRESHOLD}"; then
                log "${CM_NAME}: utilization-based retirement deferred; refreshed utilization ${LIVE_UTILIZATION}% exceeds ${POOL_DOWN_THRESHOLD}%"
                continue
            fi
        fi
    elif [[ "${STATUS}" != "retiring" ]]; then
        # Static mode: still protect the last usable lease. Refresh may have
        # deleted an available lease earlier in this run; without this guard
        # Phase 7 could retire the last remaining available and empty the pool.
        POOL_TYPE=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // ""')
        POOL_ENV=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/env"] // ""')
        if ! LIVE_POOL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null); then
            log "WARNING: Cannot refresh ${POOL_TYPE}/${POOL_ENV} membership; deferring retirement of ${CM_NAME}"
            continue
        fi
        LIVE_USABLE_COUNT=$(echo "${LIVE_POOL_CMS}" | jq --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '
            [.items[] | select(
                .metadata.labels["rosa-cluster-lease/type"] == $type
                and .metadata.labels["rosa-cluster-lease/env"] == $env
                and (
                    .metadata.labels["rosa-cluster-lease/status"] == "available"
                    or .metadata.labels["rosa-cluster-lease/status"] == "in-use"
                )
            )] | length
        ')
        if (( LIVE_USABLE_COUNT == 0 )); then
            log "${CM_NAME}: retirement deferred; ${POOL_TYPE}/${POOL_ENV} has no usable members"
            continue
        fi
        if [[ "${STATUS}" == "available" ]] && (( LIVE_USABLE_COUNT <= 1 )); then
            log "${CM_NAME}: retirement deferred; it is the last usable member of ${POOL_TYPE}/${POOL_ENV}"
            continue
        fi
    else
        # Static mode (including retiring leases, which skip the autoscaling
        # branch): ensure we don't retire a substitute before the intended static
        # leases are present. This else must set its own pool vars — retiring
        # leases don't run the autoscaling branch that sets POOL_TYPE/ENV.
        POOL_TYPE=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // ""')
        POOL_ENV=$(echo "${ACTUAL_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/env"] // ""')
        if ! LIVE_POOL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null); then
            log "WARNING: Cannot refresh ${POOL_TYPE}/${POOL_ENV} membership; deferring retirement of ${CM_NAME}"
            continue
        fi
        DESIRED_POOL_SIZE=$(echo "${DESIRED_NAMES}" | jq -sr --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '[.[] | select(.type == $type and .env == $env)] | length')
        LIVE_POOL_SIZE=$(echo "${LIVE_POOL_CMS}" | jq --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '[.items[] | select(.metadata.labels["rosa-cluster-lease/type"] == $type and .metadata.labels["rosa-cluster-lease/env"] == $env and .metadata.labels["rosa-cluster-lease/status"] != "retiring")] | length')
        if (( LIVE_POOL_SIZE < DESIRED_POOL_SIZE )); then
            log "${CM_NAME}: retirement deferred; static ${POOL_TYPE}/${POOL_ENV} has ${LIVE_POOL_SIZE}/${DESIRED_POOL_SIZE} (need substitute until capacity restored)"
            continue
        fi
    fi

    CLUSTER_ID=$(echo "${ACTUAL_CM}" | jq -r '.data["cluster-id"]')
    log "DECOMMISSION CANDIDATE: ${CM_NAME} (${CLUSTER_ID}) no longer in desired state"

    if dry_run_guard "Would decommission ${CM_NAME}"; then
        continue
    fi

    if [[ "${STATUS}" != "retiring" ]]; then
        RETIRING_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        # Acquire the lease as retiring, recording approval to delete separately. A
        # plainly undesired cluster is approved immediately; an autoscaling
        # scale-down stays "pending" until the post-acquisition recheck approves
        # it. complete_retirement deletes only an approved (committed) lease, so a
        # pending lease left behind by a failed rollback is rolled back on a later
        # run rather than deleted. retirement-original-status lets a later run roll
        # back to the right state.
        if [[ "${AUTOSCALING_ENABLED}" == "true" ]]; then
            RETIRING_CM=$(echo "${ACTUAL_CM}" | jq --arg retiring_at "${RETIRING_AT}" --arg original_status "${STATUS}" '
                .metadata.labels["rosa-cluster-lease/status"] = "retiring"
                | .metadata.annotations["rosa-cluster-lease/retiring-at"] = $retiring_at
                | .metadata.annotations["rosa-cluster-lease/retirement-approval"] = "pending"
                | .metadata.annotations["rosa-cluster-lease/retirement-original-status"] = $original_status
            ')
        else
            RETIRING_CM=$(echo "${ACTUAL_CM}" | jq --arg retiring_at "${RETIRING_AT}" '
                .metadata.labels["rosa-cluster-lease/status"] = "retiring"
                | .metadata.annotations["rosa-cluster-lease/retiring-at"] = $retiring_at
                | .metadata.annotations["rosa-cluster-lease/retirement-approval"] = "committed"
            ')
        fi
        # replace uses the resourceVersion from ACTUAL_CM. If checkout claimed the
        # lease after our list, this conflicts and acquisition is skipped. This CAS
        # protects the candidate itself, but not the rest of the pool: the
        # pre-acquire counts were read before the CAS, and a checkout can claim a
        # *peer* in between. The post-acquisition recheck below re-reads the pool
        # once the candidate is out of it (retiring) and only approves the
        # retirement if shrinking is still safe.
        if ! ACTUAL_CM=$(echo "${RETIRING_CM}" | lease_oc replace -n "${LEASE_NAMESPACE}" -f - -o json 2>/dev/null); then
            log "${CM_NAME}: retirement acquisition conflicted; leaving the current lease holder untouched"
            continue
        fi

        if [[ "${AUTOSCALING_ENABLED}" == "true" ]]; then
            if ! POST_POOL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null); then
                log "WARNING: ${CM_NAME}: cannot recheck ${POOL_TYPE}/${POOL_ENV} after acquisition; rolling back"
                rollback_retirement "${ACTUAL_CM}" || true
                continue
            fi
            POST_USABLE_COUNT=$(echo "${POST_POOL_CMS}" | jq --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '
                [.items[] | select(
                    .metadata.labels["rosa-cluster-lease/type"] == $type
                    and .metadata.labels["rosa-cluster-lease/env"] == $env
                    and (
                        .metadata.labels["rosa-cluster-lease/status"] == "available"
                        or .metadata.labels["rosa-cluster-lease/status"] == "in-use"
                    )
                )] | length
            ')
            if (( POST_USABLE_COUNT == 0 )); then
                log "${CM_NAME}: retirement rolled back; ${POOL_TYPE}/${POOL_ENV} has no usable members after acquisition"
                rollback_retirement "${ACTUAL_CM}" || true
                continue
            fi
            if [[ "${POOL_SCALE_DOWN_BY_UTILIZATION}" == "true" ]]; then
                # Refresh the windowed peak that authorized the scale-down. A long
                # provisioning phase can stale that value; re-queried peak prevents
                # retiring when recent checkouts raised utilization.
                POOL_DOWN_WINDOW=$(echo "${AUTOSCALING_POOLS}" | jq -sr --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '[.[] | select(.type == $type and .env == $env)][0]["scale-down-window"] // "6h"')
                if peak=$(query_pool_utilization "${POOL_TYPE}" "${POOL_ENV}" "${POOL_DOWN_WINDOW}" 2>/dev/null); then
                    if ! float_less_or_equal "${peak}" "${POOL_DOWN_THRESHOLD}"; then
                        log "${CM_NAME}: retirement rolled back; windowed peak ${peak}% exceeds ${POOL_DOWN_THRESHOLD}% after acquisition"
                        rollback_retirement "${ACTUAL_CM}" || true
                        continue
                    fi
                else
                    log "WARNING: ${CM_NAME}: down-window peak unavailable; deferring retirement"
                    rollback_retirement "${ACTUAL_CM}" || true
                    continue
                fi
                POST_IN_USE_COUNT=$(echo "${POST_POOL_CMS}" | jq --arg type "${POOL_TYPE}" --arg env "${POOL_ENV}" '
                    [.items[] | select(
                        .metadata.labels["rosa-cluster-lease/type"] == $type
                        and .metadata.labels["rosa-cluster-lease/env"] == $env
                        and .metadata.labels["rosa-cluster-lease/status"] == "in-use"
                    )] | length
                ')
                POST_UTILIZATION=$(awk -v used="${POST_IN_USE_COUNT}" -v capacity="${POST_USABLE_COUNT}" 'BEGIN { printf "%.6f", 100 * used / capacity }')
                if ! float_less_or_equal "${POST_UTILIZATION}" "${POOL_DOWN_THRESHOLD}"; then
                    log "${CM_NAME}: retirement rolled back; utilization ${POST_UTILIZATION}% exceeds ${POOL_DOWN_THRESHOLD}% after acquisition"
                    rollback_retirement "${ACTUAL_CM}" || true
                    continue
                fi
            fi
            # Recheck passed: record approval durably before any cloud deletion, so
            # a crash between here and deletion resumes the approved deletion
            # instead of re-planning, and a rejected acquisition is never deleted.
            APPROVED_CM=$(echo "${ACTUAL_CM}" | jq '
                .metadata.annotations["rosa-cluster-lease/retirement-approval"] = "committed"
            ')
            if ! ACTUAL_CM=$(echo "${APPROVED_CM}" | lease_oc replace -n "${LEASE_NAMESPACE}" -f - -o json 2>/dev/null); then
                log "WARNING: ${CM_NAME}: could not record retirement approval; rolling back"
                rollback_retirement "${ACTUAL_CM}" || true
                continue
            fi
        fi
        log "${CM_NAME}: acquired for retirement"
    fi

    complete_retirement "${ACTUAL_CM}" || true
done

# ---------------------------------------------------------------
# Summary
# ---------------------------------------------------------------
echo "" >> "${REPORT}"
echo "=== Cluster Inventory ===" >> "${REPORT}"
FINAL_CMS=$(lease_oc get configmap -n "${LEASE_NAMESPACE}" -l "rosa-cluster-lease/managed=true" -o json 2>/dev/null || echo '{"items":[]}')
FINAL_COUNT=$(echo "${FINAL_CMS}" | jq '.items | length')
for i in $(seq 0 $((FINAL_COUNT - 1))); do
    F_CM=$(echo "${FINAL_CMS}" | jq ".items[${i}]")
    F_NAME=$(echo "${F_CM}" | jq -r '.metadata.name')
    F_STATUS=$(echo "${F_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/status"] // "unknown"')
    F_ENV=$(echo "${F_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/env"] // ""')
    F_TYPE=$(echo "${F_CM}" | jq -r '.metadata.labels["rosa-cluster-lease/type"] // ""')
    F_OPS=$(echo "${F_CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/operators"] // ""')
    F_HOLDER=$(echo "${F_CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/holder"] // ""')
    F_BUILD=$(echo "${F_CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/build-id"] // ""')
    F_ACQ=$(echo "${F_CM}" | jq -r '.metadata.annotations["rosa-cluster-lease/acquired-at"] // ""')
    printf "  %-40s status=%-12s env=%-10s type=%s\n" "${F_NAME}" "${F_STATUS}" "${F_ENV}" "${F_TYPE}" >> "${REPORT}"
    [[ -n "${F_OPS}" ]] && echo "    operators: ${F_OPS}" >> "${REPORT}"
    [[ -n "${F_HOLDER}" ]] && echo "    holder: ${F_HOLDER} build=${F_BUILD} acquired=${F_ACQ}" >> "${REPORT}"
done

echo "" >> "${REPORT}"
echo "Summary: ${HEALTHY} healthy, ${PROVISIONING} provisioning, ${UNHEALTHY} unhealthy, ${RECOVERED} recovered" >> "${REPORT}"

log "Controller reconcile complete: ${HEALTHY} healthy, ${PROVISIONING} provisioning, ${UNHEALTHY} unhealthy, ${RECOVERED} recovered"
cat "${REPORT}"
