#!/bin/bash
set -euo pipefail

wait_for_pools() {
  # The pools start rolling out shortly after the patch; then every node reboots.
  oc wait mcp --all --for=condition=Updating=True --timeout=10m || true
  oc wait mcp --all --for=condition=Updated=True --timeout=90m
  oc get mcp
}

current=$(oc get network.config cluster -o jsonpath='{.status.clusterNetworkMTU}')
echo "Cluster network MTU: ${current}, wanted: ${DPF_SIM_CLUSTER_MTU}"
if (( current <= DPF_SIM_CLUSTER_MTU )); then
  echo "Nothing to do"
  exit 0
fi

# The nodes' own links keep their MTU: the migration only needs it named.
machine_mtu=$(( current + 100 ))
echo "Migrating the cluster network MTU from ${current} to ${DPF_SIM_CLUSTER_MTU} (machine MTU ${machine_mtu})"
oc patch network.operator.openshift.io cluster --type=merge --patch \
  "{\"spec\":{\"migration\":{\"mtu\":{\"network\":{\"from\":${current},\"to\":${DPF_SIM_CLUSTER_MTU}},\"machine\":{\"to\":${machine_mtu}}}}}}"
wait_for_pools

echo "Finishing the migration"
oc patch network.operator.openshift.io cluster --type=merge --patch \
  "{\"spec\":{\"migration\":null,\"defaultNetwork\":{\"ovnKubernetesConfig\":{\"mtu\":${DPF_SIM_CLUSTER_MTU}}}}}"
wait_for_pools

oc wait co --all --for=condition=Progressing=False --timeout=30m
oc wait co --all --for=condition=Available=True --timeout=10m
now=$(oc get network.config cluster -o jsonpath='{.status.clusterNetworkMTU}')
echo "Cluster network MTU is now ${now}"
[[ "${now}" == "${DPF_SIM_CLUSTER_MTU}" ]]
