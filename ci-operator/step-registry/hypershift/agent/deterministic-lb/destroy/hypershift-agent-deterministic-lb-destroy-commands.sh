#!/bin/bash
set -euo pipefail

if [[ ! -s "${SHARED_DIR}/kubeconfig" ]]; then
    echo 'No management cluster kubeconfig was produced; OFCIR still handles host release.'
    exit 0
fi

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
cluster_name=$(printf '%s' "${PROW_JOB_ID:?}" | sha256sum | cut -c1-20)
namespace=agent-deterministic-lb
owner_selector="hypershift.openshift.io/e2e-run=${cluster_name}"

owns_namespace() {
    local owner
    owner=$(oc get "namespace/$1" --ignore-not-found -o jsonpath='{.metadata.labels.hypershift\.openshift\.io/e2e-run}') || return 2
    if [[ -z "${owner}" ]]; then
        # A namespace with a missing owner is different from a missing namespace.
        local name
        name=$(oc get "namespace/$1" --ignore-not-found -o name) || return 2
        [[ -z "${name}" ]] && return 1
    fi
    if [[ "${owner}" != "${cluster_name}" ]]; then
        echo "Refusing to delete namespace $1: it is not owned by this run." >&2
        return 2
    fi
}

cleanup_status=0
guest_namespace_owned=false
if owns_namespace "${namespace}"; then
    guest_namespace_owned=true
    if guest=$(oc -n "${namespace}" get "hostedcluster/${cluster_name}" --ignore-not-found -o name); then
        if [[ -n "${guest}" ]]; then
            /hypershift/bin/hypershift destroy cluster agent --name="${cluster_name}" --namespace="${namespace}" --cluster-grace-period=25m || cleanup_status=1
        fi
    else
        cleanup_status=1
    fi
elif [[ $? != 1 ]]; then
    exit 1
fi

# The destroy command can fail after deletion has started. Check the actual
# state before removing workers or withdrawing the VIP they may still need.
if ! oc wait --for=delete "namespace/${namespace}-${cluster_name}" --timeout=5m ||
    { [[ "${guest_namespace_owned}" == true ]] &&
        ! oc -n "${namespace}" wait --for=delete "hostedcluster/${cluster_name}" --timeout=5m; }; then
    echo 'Could not confirm guest deletion; keeping its workers and MetalLB configuration until OFCIR releases the host.' >&2
    exit 1
fi
if [[ "${guest_namespace_owned}" == true ]]; then
    oc delete "namespace/${namespace}" --ignore-not-found --timeout=5m || cleanup_status=1
fi

if owns_namespace "${AGENT_NAMESPACE}"; then
    # Keep the BMC credentials available until Metal3 finishes deprovisioning.
    if oc -n "${AGENT_NAMESPACE}" delete baremetalhosts --all --ignore-not-found --timeout=15m; then
        oc delete "namespace/${AGENT_NAMESPACE}" --ignore-not-found --timeout=5m || cleanup_status=1
    else
        cleanup_status=1
    fi
elif [[ $? != 1 ]]; then
    cleanup_status=1
fi

for resource in l2advertisements.metallb.io ipaddresspools.metallb.io metallbs.metallb.io; do
    if crd=$(oc get "crd/${resource}" --ignore-not-found -o name); then
        if [[ -n "${crd}" ]]; then
            oc -n metallb-system delete "${resource}" --selector="${owner_selector}" --ignore-not-found --timeout=2m || cleanup_status=1
            if ! remaining=$(oc -n metallb-system get "${resource}" --selector="${owner_selector}" -o name) || [[ -n "${remaining}" ]]; then
                printf 'Could not confirm removal of %s for this run.\n' "${resource}" >&2
                cleanup_status=1
            fi
        fi
    else
        cleanup_status=1
    fi
done

if (( cleanup_status != 0 )); then
    echo 'Agent MetalLB cleanup is incomplete; the leased OFCIR host must still be released.' >&2
fi
exit "${cleanup_status}"
