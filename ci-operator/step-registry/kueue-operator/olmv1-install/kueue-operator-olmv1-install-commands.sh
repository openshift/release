#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Install the Kueue operator via OLMv1 (ClusterExtension) from the ClusterCatalog
# created by kueue-operator-enable-clustercatalog-art, or from the released
# redhat-operators catalog. Waits for the ClusterExtension to report Installed=True
# and verifies operator pods are Running.

OO_INSTALL_NAMESPACE=openshift-kueue-operator
PACKAGE=kueue-operator

SOURCE=${KUEUE_OPERATOR_SOURCE}

# Wait for the ClusterExtension CRD to be available (OLMv1 must be enabled on the cluster).
echo "Waiting for ClusterExtension CRD to be available..."
for i in {1..30}; do
    if oc get crd clusterextensions.olm.operatorframework.io >/dev/null 2>&1; then
        echo "ClusterExtension CRD is available"
        break
    fi
    if [[ $i -eq 30 ]]; then
        echo "!!! ClusterExtension CRD not found — OLMv1 may not be enabled on this cluster"
        exit 1
    fi
    echo "Attempt $i: ClusterExtension CRD not yet available. Waiting 10s..."
    sleep 10
done

oc create namespace "${OO_INSTALL_NAMESPACE}" 2>/dev/null || true
oc label namespace "${OO_INSTALL_NAMESPACE}" openshift.io/cluster-monitoring=true --overwrite

# Create the ClusterExtension to install Kueue via OLMv1.
cat <<EOF | oc apply -f -
apiVersion: olm.operatorframework.io/v1
kind: ClusterExtension
metadata:
  name: ${PACKAGE}
spec:
  namespace: ${OO_INSTALL_NAMESPACE}
  source:
    sourceType: Catalog
    catalog:
      packageName: ${PACKAGE}
      name: ${SOURCE}
EOF

echo "Waiting for ClusterExtension ${PACKAGE} to be installed..."
for i in {1..90}; do
    INSTALLED=$(oc get clusterextension "${PACKAGE}" -o jsonpath='{.status.conditions[?(@.type=="Installed")].status}' 2>/dev/null || true)
    if [[ "${INSTALLED}" == "True" ]]; then
        echo "ClusterExtension ${PACKAGE} is Installed"

        # Also check Progressing=Succeeded for full readiness
        PROGRESSING=$(oc get clusterextension "${PACKAGE}" -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}' 2>/dev/null || true)
        if [[ "${PROGRESSING}" == "Succeeded" ]]; then
            echo "ClusterExtension ${PACKAGE} Progressing=Succeeded"
        fi

        # Export the must-gather image pinned in the installed bundle's relatedImages
        # so the post chain gathers diagnostics with the image matching the tested
        # build. Try getting it from the resolved bundle metadata or fall back to
        # checking the CSV in the install namespace.
        MG=""
        # Try to get must-gather from the CSV that OLMv1 installs
        CSV=$(oc -n "${OO_INSTALL_NAMESPACE}" get csv -o name 2>/dev/null | head -1 || true)
        if [[ -n "${CSV}" ]]; then
            MG=$(oc -n "${OO_INSTALL_NAMESPACE}" get "${CSV}" -o json 2>/dev/null \
                | jq -r '.spec.relatedImages[]? | select(.image | test("must-gather")) | .image' \
                | head -1 || true)
        fi
        if [[ -n "${MG}" ]]; then
            echo "export KUEUE_MUST_GATHER_IMAGE=${MG}" >> "${SHARED_DIR}/env"
            echo "Exported KUEUE_MUST_GATHER_IMAGE=${MG}"
        else
            echo "WARNING: no must-gather entry found; the post chain will fall back to Konflux resolution" >&2
        fi

        # Wait for the controller-manager deployment to be fully available
        echo "Waiting for controller-manager deployment to be available..."
        DEPLOY_NAME=$(oc get deployments -n "${OO_INSTALL_NAMESPACE}" -l control-plane=controller-manager -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
        if [ -n "${DEPLOY_NAME}" ]; then
            echo "Found deployment: ${DEPLOY_NAME}"
            oc wait deployment/"${DEPLOY_NAME}" -n "${OO_INSTALL_NAMESPACE}" \
              --for=condition=Available=True --timeout=120s
            echo "Kueue controller-manager deployment is ready"
        else
            echo "WARNING: No deployment with label control-plane=controller-manager found"
            echo "Listing all deployments in namespace:"
            oc get deployments -n "${OO_INSTALL_NAMESPACE}"
        fi

        # Verify operator pods are Running
        echo "Verifying operator pods in ${OO_INSTALL_NAMESPACE}..."
        oc get pods -n "${OO_INSTALL_NAMESPACE}" -l control-plane=controller-manager
        exit 0
    fi

    # Check for blocked/terminal failure conditions via Progressing
    PROGRESSING=$(oc get clusterextension "${PACKAGE}" -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}' 2>/dev/null || true)
    if [ "${PROGRESSING}" == "Blocked" ]; then
        echo "ERROR: ClusterExtension is blocked: $(oc get clusterextension "${PACKAGE}" -o jsonpath='{.status.conditions[?(@.type=="Progressing")].message}')"
        oc get clusterextension "${PACKAGE}" -o yaml
        exit 1
    fi
    sleep 10
done
echo "Timed out waiting for ClusterExtension to become Installed"
oc get clusterextension "${PACKAGE}" -o yaml
exit 1
