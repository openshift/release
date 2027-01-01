#!/bin/bash
set -o nounset
set -o errexit
set -o pipefail

echo "Enabling ConfigurablePKI and ConfigurablePKIWithMLDSA feature gates..."

cat << EOF | oc replace -f -
apiVersion: config.openshift.io/v1
kind: FeatureGate
metadata:
  name: cluster
spec:
  featureSet: CustomNoUpgrade
  customNoUpgrade:
    enabled:
    - ConfigurablePKI
    - ConfigurablePKIWithMLDSA
EOF

echo "Waiting for feature gates to be applied..."
oc adm wait-for-stable-cluster --timeout=30m

echo "Creating PKI CR with ML-DSA parameter set: ${MLDSA_PARAMETER_SET}..."

cat << EOF | oc replace -f -
apiVersion: config.openshift.io/v1alpha1
kind: PKI
metadata:
  name: cluster
spec:
  certificates:
    defaults:
      key:
        algorithm: MLDSA
        mldsa:
          parameterSet: ${MLDSA_PARAMETER_SET}
EOF

echo "Waiting for cluster to stabilize after PKI configuration..."
oc adm wait-for-stable-cluster --timeout=3h
