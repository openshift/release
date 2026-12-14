#!/bin/bash

set -x
set +e

# Target management cluster kubeconfig
if [[ -f "${SHARED_DIR}/mgmt_kubeconfig" ]]; then
  export KUBECONFIG="${SHARED_DIR}/mgmt_kubeconfig"
elif [[ -f "${SHARED_DIR}/kubeconfig" ]]; then
  export KUBECONFIG="${SHARED_DIR}/kubeconfig"
fi

if [[ -f "${SHARED_DIR}/cluster-name" ]]; then
  HC_NAME="$(cat "${SHARED_DIR}/cluster-name")"
else
  HC_NAME="${HC_NAME:-$(printf "${PROW_JOB_ID}" | sha256sum | cut -c-20)}"
fi

if [[ -f "${SHARED_DIR}/cluster-namespace" ]]; then
  HC_NS="$(cat "${SHARED_DIR}/cluster-namespace")"
else
  HC_NS="${HC_NS:-hcpagent-oz-ci-0-ns}"
fi

export HC_NAME
export HC_NS
hcp_ns="${HC_NS}-${HC_NAME}"
export hcp_ns

echo "$(date) Destroying Hosted Cluster ${HC_NAME} in namespace ${HC_NS} (agent namespace: ${hcp_ns})"

# 1. Unpause HostedCluster if paused so controllers can reconcile teardown
echo "$(date) Unpausing HostedCluster ${HC_NAME} if paused"
oc patch hostedcluster "${HC_NAME}" -n "${HC_NS}" --type=merge -p '{"spec":{"pausedUntil":null}}' || true

# 2. Scale down NodePool to 0 and delete NodePool
echo "$(date) Scaling down and deleting nodepool ${HC_NAME} in namespace ${HC_NS}"
oc -n "${HC_NS}" scale nodepool "${HC_NAME}" --replicas 0 || true
oc -n "${HC_NS}" delete nodepool "${HC_NAME}" --timeout=2m || true
oc -n "${HC_NS}" patch nodepool "${HC_NAME}" -p '{"metadata":{"finalizers":null}}' --type=merge || true

# 3. Delete agents from the control plane namespace
echo "$(date) Deleting agents from namespace ${hcp_ns}"
oc delete agents --all -n "${hcp_ns}" --timeout=2m || true

# 4. Remove finalizers from CAPI machines, machinedeployments, and clusters
for res in machines.cluster.x-k8s.io machinedeployments.cluster.x-k8s.io clusters.cluster.x-k8s.io; do
  items=$(oc get "${res}" -n "${hcp_ns}" --no-headers 2>/dev/null | awk '{print $1}' || true)
  if [[ -n "${items}" ]]; then
    echo "$(date) Removing finalizers from ${res} in ${hcp_ns}: ${items}"
    for item in ${items}; do
      oc patch "${res}" "${item}" -n "${hcp_ns}" -p '{"metadata":{"finalizers":null}}' --type=merge || true
    done
  fi
done

# 5. Install hcp CLI if not present
HYPERSHIFT_CLI_NAME=hcp
if ! command -v ${HYPERSHIFT_CLI_NAME} >/dev/null 2>&1; then
  echo "$(date) Installing ${HYPERSHIFT_CLI_NAME} CLI"
  mkdir -p /tmp/${HYPERSHIFT_CLI_NAME}_cli
  downloadURL=$(oc get ConsoleCLIDownload ${HYPERSHIFT_CLI_NAME}-cli-download -o json 2>/dev/null | jq -r '.spec.links[] | select(.text | test("Linux for x86_64")).href' || true)
  if [[ -n "${downloadURL}" && "${downloadURL}" != "null" ]]; then
    curl -k --output /tmp/${HYPERSHIFT_CLI_NAME}.tar.gz "${downloadURL}"
    tar -xvf /tmp/${HYPERSHIFT_CLI_NAME}.tar.gz -C /tmp/${HYPERSHIFT_CLI_NAME}_cli
    chmod +x /tmp/${HYPERSHIFT_CLI_NAME}_cli/${HYPERSHIFT_CLI_NAME}
    export PATH=$PATH:/tmp/${HYPERSHIFT_CLI_NAME}_cli
  fi
fi

# 6. Destroy the Hosted Cluster using hcp CLI or oc fallback
if command -v ${HYPERSHIFT_CLI_NAME} >/dev/null 2>&1; then
  echo "$(date) Triggering hosted cluster ${HC_NAME} deletion with ${HYPERSHIFT_CLI_NAME} CLI"
  ${HYPERSHIFT_CLI_NAME} destroy cluster agent --name "${HC_NAME}" --namespace "${HC_NS}" || true
else
  echo "$(date) Triggering hosted cluster ${HC_NAME} deletion with oc"
  oc delete hostedcluster "${HC_NAME}" -n "${HC_NS}" --timeout=2m || true
fi

# 7. Forcefully remove finalizers from HostedCluster if still present
if oc get hostedcluster "${HC_NAME}" -n "${HC_NS}" &>/dev/null; then
  echo "$(date) HostedCluster ${HC_NAME} still present, removing finalizers"
  oc patch hostedcluster "${HC_NAME}" -n "${HC_NS}" -p '{"metadata":{"finalizers":null}}' --type=merge || true
fi

# 8. Clean up namespaces
echo "$(date) Deleting control plane namespace ${hcp_ns} and hosted cluster namespace ${HC_NS}"
oc delete ns "${hcp_ns}" --timeout=2m || true
oc delete ns "${HC_NS}" --timeout=2m || true

echo "$(date) Hosted cluster ${HC_NAME} deletion completed successfully"
exit 0
