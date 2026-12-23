#!/bin/bash
set -o nounset
set -o errexit
set -o pipefail

# NMState metrics allowance: per-run additive NetworkPolicy for 8443
NAMESPACE="openshift-nmstate"
POLICY_FILE="${SHARED_DIR}/nmstate-policy-name"

# Generate per-run unique name (avoid adopting existing)
suffix="$(date +%s)-$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n' 2>/dev/null || printf '%04x' $RANDOM)"
if [[ -n "${BUILD_ID:-}" ]]; then
  suffix="${BUILD_ID}-${suffix}"
fi
POLICY_NAME="ci-nmstate-metrics-allow-8443-${suffix}"
POLICY_NAME="${POLICY_NAME,,}"
POLICY_NAME="${POLICY_NAME//_/-}"
POLICY_NAME="${POLICY_NAME:0:253}"
if ! [[ "${POLICY_NAME}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
  echo "Invalid generated NetworkPolicy name ${POLICY_NAME}" >&2; exit 1
fi

echo "Creating per-run NetworkPolicy ${POLICY_NAME} in ${NAMESPACE}..."
create_output=$(cat <<YAML | oc create -f - -o name 2>&1
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${POLICY_NAME}
  namespace: ${NAMESPACE}
  labels:
    ci.openshift.io/owned: nmstate-policy
    ci.openshift.io/build-id: "${BUILD_ID:-unknown}"
spec:
  podSelector:
    matchLabels:
      app: kubernetes-nmstate
      component: kubernetes-nmstate-metrics
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: tls-scanner
      podSelector:
        matchLabels:
          app: tls-scanner
    ports:
    - port: 8443
      protocol: TCP
  policyTypes:
  - Ingress
YAML
)
create_exit=$?
echo "${create_output}"
if [[ ${create_exit} -ne 0 ]]; then
  echo "Failed to create NetworkPolicy ${POLICY_NAME}: ${create_output}" >&2
  exit 1
fi
# Verify returned name matches requested (or is the generated one)
created_name=$(echo "${create_output}" | sed -n 's|networkpolicy.networking.k8s.io/\(.*\) created|\1|p' | tr -d ' \n')
if [[ -z "${created_name}" ]]; then
  created_name=$(echo "${create_output}" | awk -F'/' '{print $2}' | awk '{print $1}')
fi
if [[ -z "${created_name}" ]]; then
  echo "Failed to parse created policy name from: ${create_output}" >&2
  exit 1
fi
# Use the API-returned name (should equal POLICY_NAME, but trust API)
POLICY_NAME="${created_name}"
echo "${POLICY_NAME}" > "${POLICY_FILE}"
echo "Policy ${POLICY_NAME} created, recorded to ${POLICY_FILE}"

# Verify selectors (for validation)
echo "Rendered selectors: podSelector app=kubernetes-nmstate, component=kubernetes-nmstate-metrics; ingress from namespaceSelector tls-scanner + podSelector app=tls-scanner in same peer, port 8443/TCP"
