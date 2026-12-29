#!/bin/bash
set -euo pipefail

: "${OVERRIDE_KARPENTER_OPERATOR_IMAGE:?Karpenter Operator image dependency is required}"

export KUBECONFIG="${SHARED_DIR}/management_cluster_kubeconfig"
if [[ ! -s "${KUBECONFIG}" ]]; then
  echo "Management cluster kubeconfig is missing or empty" >&2
  exit 1
fi

if ! timeout 90s oc image info --registry-config=/etc/registry-pull-credentials/.dockerconfigjson \
  "${OVERRIDE_KARPENTER_OPERATOR_IMAGE}" >/dev/null; then
  echo "Cannot inspect the resolved Karpenter Operator image" >&2
  exit 1
fi

oc -n hypershift set env deployment/operator --containers=operator \
  KARPENTER_OPERATOR_IMAGE_OVERRIDE="${OVERRIDE_KARPENTER_OPERATOR_IMAGE}"
oc -n hypershift rollout status deployment/operator --timeout=5m
