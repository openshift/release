#!/bin/bash
set -euo pipefail

if [[ ! -s "${SHARED_DIR}/kubeconfig" ]]; then
    echo 'No management kubeconfig was produced; OFCIR still handles host release.'
    exit 0
fi

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
cluster_name=$(printf '%s' "${PROW_JOB_ID:?}" | sha256sum | cut -c1-20)
namespace=cilium-ipam-e2e
owner_selector="hypershift.openshift.io/e2e-run=${cluster_name}"
cleanup_status=0

owns_namespace() {
    local candidate
    candidate=$(oc get "namespace/$1" --ignore-not-found -o json) || return 2
    [[ -n "${candidate}" ]] || return 1
    if ! jq -e --arg run "${cluster_name}" '.metadata.labels["hypershift.openshift.io/e2e-run"] == $run' <<< "${candidate}" >/dev/null; then
        echo "Refusing to delete namespace $1: it is not owned by this run." >&2
        return 2
    fi
}

confirm_absent() {
    local description=$1 remaining
    shift
    if ! remaining=$(oc get "$@" -o name --request-timeout=30s) || [[ -n "${remaining}" ]]; then
        printf 'Could not confirm removal of %s for run %s.\n' "${description}" "${cluster_name}" >&2
        if [[ -n "${remaining}" ]]; then
            printf '%s\n' "${remaining}" >&2
        fi
        return 1
    fi
}

guest_namespace_owned=false
if owns_namespace "${namespace}"; then
    guest_namespace_owned=true
    if guest=$(oc -n "${namespace}" get "hostedcluster/${cluster_name}" --ignore-not-found -o json); then
        if [[ -n "${guest}" ]]; then
            if ! jq -e --arg run "${cluster_name}" '.metadata.labels["hypershift.openshift.io/e2e-run"] == $run' <<< "${guest}" >/dev/null; then
                echo 'Refusing to delete a HostedCluster that is not owned by this run.' >&2
                exit 1
            fi
            /hypershift/bin/hypershift destroy cluster agent --name="${cluster_name}" --namespace="${namespace}" --cluster-grace-period=25m || cleanup_status=1
        fi
    else
        cleanup_status=1
    fi
elif [[ $? != 1 ]]; then
    exit 1
fi

if ! oc wait --for=delete "namespace/${namespace}-${cluster_name}" --timeout=5m ||
    { [[ "${guest_namespace_owned}" == true ]] &&
        ! oc -n "${namespace}" wait --for=delete "hostedcluster/${cluster_name}" --timeout=5m; }; then
    echo 'Guest deletion is unconfirmed; keeping its workers and VIP until OFCIR releases the host.' >&2
    exit 1
fi
if [[ "${guest_namespace_owned}" == true ]]; then
    oc delete "namespace/${namespace}" --ignore-not-found --timeout=5m || cleanup_status=1
    confirm_absent "the guest namespace" "namespace/${namespace}" --ignore-not-found || cleanup_status=1
fi

if owns_namespace "${AGENT_NAMESPACE}"; then
    # Keep BMC Secrets until Metal3 finishes deprovisioning the hosts.
    if oc -n "${AGENT_NAMESPACE}" delete baremetalhosts --selector="${owner_selector}" --ignore-not-found --timeout=15m &&
        confirm_absent "BareMetalHosts in the Agent namespace" -n "${AGENT_NAMESPACE}" baremetalhosts; then
        oc delete "namespace/${AGENT_NAMESPACE}" --ignore-not-found --timeout=5m || cleanup_status=1
        confirm_absent "the Agent namespace" "namespace/${AGENT_NAMESPACE}" --ignore-not-found || cleanup_status=1
    else
        cleanup_status=1
    fi
elif [[ $? != 1 ]]; then
    cleanup_status=1
fi

for resource in ciliuml2announcementpolicies.cilium.io ciliumloadbalancerippools.cilium.io; do
    if crd=$(oc get "crd/${resource}" --ignore-not-found -o name); then
        if [[ -n "${crd}" ]]; then
            oc delete "${resource}" --selector="${owner_selector}" --ignore-not-found --timeout=2m || cleanup_status=1
            confirm_absent "${resource}" "${resource}" --selector="${owner_selector}" || cleanup_status=1
            confirm_absent "the named ${resource}" "${resource}/deterministic-kas-ip-${cluster_name}" --ignore-not-found || cleanup_status=1
        fi
    else
        cleanup_status=1
    fi
done
if (( cleanup_status == 0 )); then
    printf 'Kubernetes cleanup verified for run %s; OFCIR release follows in its own post step.\n' "${cluster_name}"
fi
exit "${cleanup_status}"
