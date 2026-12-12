#!/bin/bash
# Proxy configuration may contain credentials.
set +x
set -euo pipefail

if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
  # shellcheck disable=SC1090
  source "${SHARED_DIR}/proxy-conf.sh"
fi

fail() {
  echo "ERROR: $*" >&2
  oc --request-timeout=15s get co network || true
  oc --request-timeout=15s get deployment,daemonset,pods -n openshift-nmstate || true
  oc --request-timeout=15s get daemonset,pods -n openshift-multus || true
  exit 1
}

network_type=$(oc get network.config.openshift.io cluster -o jsonpath='{.status.networkType}')
[[ "${network_type}" == "OVNKubernetes" ]] || fail "The MNP localnet workload requires OVNKubernetes."
oc get network.operator.openshift.io cluster -o json | jq -e '.spec.disableMultiNetwork != true' >/dev/null \
  || fail "Secondary networking is disabled on this cluster."

for crd in nmstates.nmstate.io nodenetworkconfigurationpolicies.nmstate.io nodenetworkstates.nmstate.io; do
  oc wait --for=condition=Established "crd/${crd}" --timeout=10m \
    || fail "NMState API ${crd} is not ready; run the NMState installation step first."
done

# The workload's NNCPs have no node selector, so handlers must also cover control-plane nodes.
oc patch nmstate.nmstate.io nmstate --type=json \
  -p '[{"op":"add","path":"/spec/nodeSelector","value":{"kubernetes.io/os":"linux"}}]'
node_names=$(oc get nodes -l kubernetes.io/os=linux -o jsonpath='{.items[*].metadata.name}')
read -r -a nodes <<< "${node_names}"
(( ${#nodes[@]} > 0 )) || fail "No Linux nodes found."
oc wait daemonset/nmstate-handler -n openshift-nmstate \
  --for="jsonpath={.status.desiredNumberScheduled}=${#nodes[@]}" --timeout=10m \
  || fail "NMState handlers do not cover all nodes targeted by the workload's NNCPs."
oc rollout status daemonset/nmstate-handler -n openshift-nmstate --timeout=10m \
  || fail "NMState handlers are not ready."
oc wait --for=create deployment/nmstate-webhook -n openshift-nmstate --timeout=10m \
  || fail "NMState webhook deployment was not created."
oc rollout status deployment/nmstate-webhook -n openshift-nmstate --timeout=10m \
  || fail "NMState webhook is not ready."

nns_resources=()
for node in "${nodes[@]}"; do
  nns_resources+=("nodenetworkstate/${node}")
done
oc wait --for=create "${nns_resources[@]}" --timeout=10m \
  || fail "NMState did not report network state for all target nodes."
oc wait "${nns_resources[@]}" \
  --for='jsonpath={.status.currentState.interfaces[?(@.name=="br-ex")].state}=up' --timeout=10m \
  || fail "br-ex is not up on every node targeted by the workload's NNCPs."

oc patch network.operator.openshift.io cluster --type=merge \
  -p '{"spec":{"useMultiNetworkPolicy":true}}'
# CRD existence and establishment are separate waits because CNO creates it asynchronously.
oc wait --for=create crd/multi-networkpolicies.k8s.cni.cncf.io --timeout=10m \
  || fail "CNO did not create the MultiNetworkPolicy CRD."
oc wait --for=condition=Established crd/multi-networkpolicies.k8s.cni.cncf.io --timeout=10m \
  || fail "The MultiNetworkPolicy CRD is not established."
oc wait --for=create daemonset/multus-networkpolicy -n openshift-multus --timeout=10m \
  || fail "CNO did not create the MultiNetworkPolicy DaemonSet."
oc rollout status daemonset/multus-networkpolicy -n openshift-multus --timeout=10m \
  || fail "The MultiNetworkPolicy DaemonSet is not ready."
oc get daemonset/multus-networkpolicy -n openshift-multus -o json \
  | jq -e '.status.desiredNumberScheduled > 0 and .status.numberReady == .status.desiredNumberScheduled' >/dev/null \
  || fail "The MultiNetworkPolicy DaemonSet has no ready node coverage."
for condition in Available=True Progressing=False Degraded=False; do
  oc wait co/network --for="condition=${condition}" --timeout=10m \
    || fail "The network operator did not reach ${condition}."
done

echo "NMState and MultiNetworkPolicy prerequisites are ready."
