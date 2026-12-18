#!/bin/bash

set -o errexit
set -o nounset
set -o pipefail

# Installs hyperfleet-operator via OLM v1 (ClusterExtension) from the
# CI-built FBC catalog handed off by openshift-hyperfleet-catalog-build.
#
# Inputs supplied by ci-operator and the step registry:
#   SHARED_DIR    Required: reads hyperfleet-catalog-image from the build step.
#   PACKAGE_NAME  Optional: defaults to hyperfleet-operator.
#   CATALOG_NAME  Optional: defaults to hyperfleet-catalog.
#   INSTALL_NAMESPACE        Optional: defaults to hyperfleet.
#   INSTALL_TIMEOUT_MINUTES  Optional: defaults to 10.

: "${SHARED_DIR:?ci-operator must provide SHARED_DIR}"
catalog_ref="$(cat "${SHARED_DIR}/hyperfleet-catalog-image")"
: "${catalog_ref:?openshift-hyperfleet-catalog-build must write ${SHARED_DIR}/hyperfleet-catalog-image}"

PACKAGE_NAME="${PACKAGE_NAME:-hyperfleet-operator}"
CATALOG_NAME="${CATALOG_NAME:-hyperfleet-catalog}"
INSTALL_NAMESPACE="${INSTALL_NAMESPACE:-hyperfleet}"
TIMEOUT="${INSTALL_TIMEOUT_MINUTES:-10}m"

if ! oc get crd clustercatalogs.olm.operatorframework.io >/dev/null 2>&1; then
  echo "ERROR: ClusterCatalog CRD not found - OLM v1 is not available on this cluster." >&2
  echo "Verify the claimed payload enables OLM v1 (claim version / feature set)." >&2
  exit 1
fi

echo "==> Creating ClusterCatalog ${CATALOG_NAME} (${catalog_ref})"
cat <<EOF | oc apply -f -
apiVersion: olm.operatorframework.io/v1
kind: ClusterCatalog
metadata:
  name: ${CATALOG_NAME}
spec:
  source:
    type: Image
    image:
      ref: ${catalog_ref}
EOF

echo "==> Waiting up to ${TIMEOUT} for ClusterCatalog ${CATALOG_NAME} to serve"
if ! oc wait --for=condition=Serving "clustercatalog/${CATALOG_NAME}" --timeout="${TIMEOUT}"; then
  echo "ERROR: ClusterCatalog did not reach Serving condition" >&2
  oc describe clustercatalog "${CATALOG_NAME}" >&2
  oc get events --field-selector "involvedObject.name=${CATALOG_NAME},involvedObject.kind=ClusterCatalog" >&2
  exit 1
fi
oc get clustercatalog "${CATALOG_NAME}"

echo "==> Creating namespace ${INSTALL_NAMESPACE}"
oc create namespace "${INSTALL_NAMESPACE}" 2>/dev/null || true
oc label namespace "${INSTALL_NAMESPACE}" openshift.io/cluster-monitoring=true --overwrite=true

echo "==> Creating install ServiceAccount and RBAC"
cat <<EOF | oc apply -f -
apiVersion: v1
kind: ServiceAccount
metadata:
  name: hyperfleet-operator-installer
  namespace: ${INSTALL_NAMESPACE}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: hyperfleet-operator-installer-binding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
- kind: ServiceAccount
  name: hyperfleet-operator-installer
  namespace: ${INSTALL_NAMESPACE}
EOF

echo "==> Creating ClusterExtension for ${PACKAGE_NAME}"
cat <<EOF | oc apply -f -
apiVersion: olm.operatorframework.io/v1
kind: ClusterExtension
metadata:
  name: ${PACKAGE_NAME}
spec:
  namespace: ${INSTALL_NAMESPACE}
  serviceAccount:
    name: hyperfleet-operator-installer
  source:
    sourceType: Catalog
    catalog:
      packageName: ${PACKAGE_NAME}
EOF

echo "==> Waiting up to ${TIMEOUT} for ClusterExtension ${PACKAGE_NAME} to be installed"
if ! oc wait --for=condition=Installed "clusterextension/${PACKAGE_NAME}" --timeout="${TIMEOUT}"; then
  oc get clusterextension "${PACKAGE_NAME}" -o yaml
  oc get all -n "${INSTALL_NAMESPACE}"
  exit 1
fi
oc get clusterextension "${PACKAGE_NAME}"

echo "==> Waiting for the operator deployment to become available"
oc wait --for=condition=Available -n "${INSTALL_NAMESPACE}" \
  deployment -l app.kubernetes.io/name=hyperfleet-operator --timeout="${TIMEOUT}"

echo "Success!"
oc get deployment -n "${INSTALL_NAMESPACE}"
oc get pods -n "${INSTALL_NAMESPACE}"
