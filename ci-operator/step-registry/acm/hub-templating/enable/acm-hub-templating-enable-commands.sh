#!/bin/bash
set -euxo pipefail
shopt -s inherit_errexit # xtrace matching sibling acm scripts

# Enable governance-standalone-hub-templating on all managed clusters.
# The add-on has installStrategy Manual with no default config, so spokes
# receiving hub-templated policies ({{hub ...}} functions) need explicit
# ManagedClusterAddOn resources. Without this, hub templating fails to
# propagate and secrets like admission-control-tls remain undelivered.
# See INTEROP-9787: templating add-on missing on cluster opp-aws-1796358249600.

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
if [[ -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
  # proxy-conf.sh may export HTTP_PROXY with embedded credentials.
  # shellcheck disable=SC1091
  set +x
  source "${SHARED_DIR}/proxy-conf.sh"
  set -x
fi

echo "Enabling governance-standalone-hub-templating on managed clusters"

# Enumerate managed clusters (local-cluster is always present in OPP single-cluster)
clusters=$(oc get managedclusters -o jsonpath='{.items[*].metadata.name}') || {
  echo "Failed to list managed clusters: ${clusters}" >&2
  exit 1
}
if [[ -z "${clusters}" ]]; then
  echo "No managed clusters found" >&2
  exit 1
fi

echo "Found managed clusters: ${clusters}"

for cluster in ${clusters}; do
  echo "Enabling governance-standalone-hub-templating on cluster ${cluster}"
  oc apply -f - <<EOF
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: ManagedClusterAddOn
metadata:
  name: governance-standalone-hub-templating
  namespace: ${cluster}
spec:
  installNamespace: open-cluster-management-agent-addon
EOF
done

# Wait for add-ons to become available (2m timeout per cluster)
failed_clusters=""
for cluster in ${clusters}; do
  echo "Waiting for governance-standalone-hub-templating on ${cluster}"
  if ! oc wait --for=condition=Available --timeout=2m -n "${cluster}" ManagedClusterAddOn/governance-standalone-hub-templating 2>&1; then
    echo "ERROR: governance-standalone-hub-templating not Available on ${cluster} within 2m" >&2
    oc get ManagedClusterAddOn -n "${cluster}" governance-standalone-hub-templating -o yaml >&2 || true
    failed_clusters="${failed_clusters} ${cluster}"
  fi
done

if [[ -n "${failed_clusters}" ]]; then
  failed_clusters="${failed_clusters# }"
  echo "ERROR: governance-standalone-hub-templating failed to become Available on cluster(s): ${failed_clusters}" >&2
  exit 1
fi

echo "hub-templating enablement complete for clusters: ${clusters}"
