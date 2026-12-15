#!/bin/bash

set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/managed-cluster-kubeconfig"
if [[ ! -r "${KUBECONFIG}" ]]; then
  echo "Managed cluster kubeconfig is not readable: ${KUBECONFIG}" >&2
  exit 1
fi

KMM_NAMESPACE="${KMM_NAMESPACE:-openshift-kmm}"
KMM_SUBSCRIPTION_NAME="${KMM_SUBSCRIPTION_NAME:-kernel-module-management-subscription}"
KMM_PACKAGE_NAME="${KMM_PACKAGE_NAME:-kernel-module-management}"
KMM_CATALOG_SOURCE="${KMM_CATALOG_SOURCE:-redhat-operators}"
KMM_CATALOG_NAMESPACE="${KMM_CATALOG_NAMESPACE:-openshift-marketplace}"

if ! KMM_CHANNEL="${KMM_CHANNEL:-release-2.7}" \
  KMM_NAMESPACE="${KMM_NAMESPACE}" \
  KMM_SUBSCRIPTION_NAME="${KMM_SUBSCRIPTION_NAME}" \
  KMM_PACKAGE_NAME="${KMM_PACKAGE_NAME}" \
  KMM_CATALOG_SOURCE="${KMM_CATALOG_SOURCE}" \
  KMM_CATALOG_NAMESPACE="${KMM_CATALOG_NAMESPACE}" \
  KMM_CATALOG_PULL_SECRET_PATH="${KMM_CATALOG_PULL_SECRET_PATH:-}" \
  make cluster-operators; then
  echo "KMM installation failed on the managed spoke" >&2
  oc get subscription,csv,installplan,operatorgroup,all -n "${KMM_NAMESPACE}" -o yaml || true
  oc get events -n "${KMM_NAMESPACE}" --sort-by='.lastTimestamp' || true
  exit 1
fi

oc -n "${KMM_NAMESPACE}" patch subscription "${KMM_SUBSCRIPTION_NAME}" \
  --type=merge \
  --patch '{"spec":{"config":{"env":[{"name":"KMM_MANAGED","value":"1"}]}}}'

echo "Waiting for OLM to apply KMM_MANAGED=1 to the controller Deployment."
managed_deadline=$((SECONDS + KMM_MANAGED_MODE_TIMEOUT_MINUTES * 60))
managed_deployment_ready=false
while (( SECONDS < managed_deadline )); do
  if oc -n "${KMM_NAMESPACE}" get deployment/kmm-operator-controller -o json 2>/dev/null \
    | jq -e 'any(.spec.template.spec.containers[]?.env[]?; .name == "KMM_MANAGED" and .value == "1")' \
    >/dev/null; then
    managed_deployment_ready=true
    break
  fi
  sleep 10
done
if [[ "${managed_deployment_ready}" != "true" ]]; then
  echo "KMM_MANAGED=1 did not reach the controller Deployment within ${KMM_MANAGED_MODE_TIMEOUT_MINUTES} minutes." >&2
  oc get deployment/kmm-operator-controller -n "${KMM_NAMESPACE}" -o yaml || true
  exit 1
fi
oc -n "${KMM_NAMESPACE}" rollout status deployment/kmm-operator-controller --timeout=10m
