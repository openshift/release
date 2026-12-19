#!/bin/bash
set -euxo pipefail
shopt -s inherit_errexit # xtrace matching sibling acm scripts

# Enable governance-standalone-hub-templating on all managed clusters.
# The add-on has installStrategy Manual with no default config, so managed
# clusters need explicit ManagedClusterAddOn resources to resolve the
# templates that render on the cluster; without it, affected policies report
# hub-templates-error ("must be enabled to resolve hub templates on the
# managed cluster").
# Hub-side secret resolution is a separate failure this step does not fix:
# {{hub fromSecret ... hub}} lookups resolve on the hub during propagation,
# and a lookup the hub cannot resolve (for example admission-control-tls in
# the policies namespace) surfaces as a template-error violation in the
# delivered policy's status on the cluster, with the referenced Secrets
# undelivered; spoke-side lookups (for example sensor-tls) are a separate
# case and can fail after it.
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
