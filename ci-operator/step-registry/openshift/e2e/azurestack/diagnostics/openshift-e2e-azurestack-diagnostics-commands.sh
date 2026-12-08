#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

export KUBECONFIG="${KUBECONFIG:-${SHARED_DIR}/kubeconfig}"
mkdir -p "${ARTIFACT_DIR}"
diagnostics_file="${ARTIFACT_DIR}/ash-diagnostics.log"
exec > >(tee -a "${diagnostics_file}") 2>&1

function probe_dns() {
    local label="$1"
    local host="$2"
    local result status exit_code
    if [[ -z "${host}" ]]; then
        printf 'dns probe=%s skipped=hostname-unavailable\n' "${label}"
        return 0
    fi

    if result="$(timeout 8s getent ahosts "${host}" 2>&1)"; then
        status=ok
        exit_code=0
    else
        exit_code=$?
        status=failed
    fi
    printf 'dns probe=%s host=%s status=%s exit=%s detail=%s\n' \
        "${label}" "${host}" "${status}" "${exit_code}" \
        "$(printf '%s' "${result}" | tr '\n' ' ' | cut -c1-300)"
}

function probe_https() {
    local label="$1"
    local host="$2"
    local result status exit_code http_status
    if [[ -z "${host}" ]]; then
        printf 'https probe=%s skipped=hostname-unavailable\n' "${label}"
        return 0
    fi

    if result="$(timeout 12s curl --silent --show-error --connect-timeout 5 --max-time 10 \
        --output /dev/null \
        --write-out 'http_code=%{http_code} dns_time=%{time_namelookup} connect_time=%{time_connect} total_time=%{time_total}' \
        "https://${host}/" 2>&1)"; then
        status=ok
        exit_code=0
    else
        exit_code=$?
        status=failed
    fi
    http_status="$(printf '%s\n' "${result}" | sed -n 's/.*http_code=\([0-9][0-9][0-9]\).*/\1/p' | tail -n 1)"
    printf 'https probe=%s transport=%s exit=%s http_status=%s detail=%s\n' \
        "${label}" "${status}" "${exit_code}" "${http_status:-unknown}" \
        "$(printf '%s' "${result}" | tr '\n' ' ' | cut -c1-300)"
}

function bounded_oc() {
    local description="$1"
    shift
    echo "--- ${description} ---"
    timeout 20s oc "$@" 2>&1 || true
}

echo "ASH post-test diagnostics captured at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "resolver=$(awk '$1 == "nameserver" { printf "%s%s", separator, $2; separator="," }' /etc/resolv.conf 2>/dev/null)"

api_server="$(timeout 10s oc config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"
api_host="${api_server#*://}"
api_host="${api_host%%/*}"
api_host="${api_host%%:*}"
console_route="$(timeout 15s oc get route console -n openshift-console -o jsonpath='{.spec.host}' 2>/dev/null || true)"
image_registry_route="$(timeout 15s oc get routes -n openshift-image-registry \
    -o custom-columns=NAME:.metadata.name,HOST:.spec.host --no-headers 2>/dev/null \
    | awk '$1 ~ /^test-disruption-/ { print $2; exit }' || true)"

echo "api_host=${api_host:-unavailable}"
echo "console_route=${console_route:-unavailable}"
echo "image_registry_route=${image_registry_route:-unavailable}"
probe_dns api "${api_host}"
probe_dns console-route "${console_route}"
probe_dns image-registry-route "${image_registry_route}"
probe_dns external example.com
probe_https console-route "${console_route}"
probe_https image-registry-route "${image_registry_route}"

echo "--- API request ---"
if api_result="$(timeout 15s oc --request-timeout=10s get nodes -o name 2>&1 >/dev/null)"; then
    echo "api probe=status-ok"
else
    api_exit=$?
    printf 'api probe=status-failed exit=%s detail=%s\n' "${api_exit}" \
        "$(printf '%s' "${api_result}" | tr '\n' ' ' | cut -c1-300)"
fi

bounded_oc "Cluster operators" get clusteroperators
bounded_oc "Network configuration" get network.config.openshift.io cluster -o yaml
bounded_oc "Nodes and zone labels" get nodes -o wide -L topology.kubernetes.io/zone,failure-domain.beta.kubernetes.io/zone
bounded_oc "DNS pods" get pods -n openshift-dns -o wide
bounded_oc "OVN Kubernetes pods" get pods -n openshift-ovn-kubernetes -o wide
bounded_oc "Ingress pods" get pods -n openshift-ingress -o wide
bounded_oc "Azure CSI driver pods" get pods -n openshift-cluster-csi-drivers -o wide
bounded_oc "CSI drivers" get csidrivers
bounded_oc "CSI node topology" get csinodes -o yaml
bounded_oc "Storage classes" get storageclass

echo "--- Recent Azure storage and volume events ---"
if event_output="$(timeout 20s oc get events -A --sort-by=.lastTimestamp 2>&1)"; then
    matching_events="$(printf '%s\n' "${event_output}" \
        | grep -Ei 'azure-file|azure-disk|file\.csi\.azure\.com|disk\.csi\.azure\.com|PersistentVolume|ExternalProvisioning|FailedMount|FailedAttachVolume|ProvisioningFailed' \
        | tail -n 80 || true)"
    if [[ -n "${matching_events}" ]]; then
        printf '%s\n' "${matching_events}"
    else
        echo "No matching Azure storage or volume events found."
    fi
else
    event_exit=$?
    printf 'event query failed exit=%s detail=%s\n' "${event_exit}" \
        "$(printf '%s' "${event_output}" | tr '\n' ' ' | cut -c1-300)"
fi

echo "ASH diagnostics saved to ${diagnostics_file}"
