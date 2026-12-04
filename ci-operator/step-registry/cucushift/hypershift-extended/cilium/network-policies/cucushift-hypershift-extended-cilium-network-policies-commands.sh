#!/bin/bash

set -euo pipefail

if [ -f "${SHARED_DIR}/proxy-conf.sh" ] ; then
  source "${SHARED_DIR}/proxy-conf.sh"
fi

set -x

if [[ -f "${SHARED_DIR}/nested_kubeconfig" ]]; then
    export KUBECONFIG="${SHARED_DIR}/nested_kubeconfig"
fi

OCP_VERSION=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' | cut -d. -f1-2)
OCP_MINOR=$(echo "$OCP_VERSION" | cut -d. -f2)
OCP_MAJOR=$(echo "$OCP_VERSION" | cut -d. -f1)
if [[ "$OCP_MAJOR" -eq 4 && "$OCP_MINOR" -le 21 ]]; then
    echo "OCP version ${OCP_VERSION}, skipping NetworkPolicy workarounds"
    exit 0
fi

# The API server advertises the resource after observing Established=True.
# Query cilium.io/v2 directly to check the resource oc apply needs and bypass
# the local discovery cache.
echo "Waiting for cilium.io/v2 CiliumNetworkPolicy in API discovery..."
timeout 30m bash <<'EOF'
until discovery=$(oc get --raw /apis/cilium.io/v2 2>/dev/null) &&
    [[ ${discovery} =~ \"name\"[[:space:]]*:[[:space:]]*\"ciliumnetworkpolicies\" ]]; do
    sleep 10
done
EOF

# Required for OCP 4.22: See https://redhat.atlassian.net/browse/OCPBUGS-85607
oc apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: dns-allow-kube-apiserver
  namespace: openshift-dns
spec:
  endpointSelector:
    matchLabels:
      dns.operator.openshift.io/daemonset-dns: default
  egress:
  - toEntities:
    - host
EOF

# Required for OCP 5.1+ on the hosted cluster: the compatibility-requirements
# operator's NetworkPolicy (allow-ingress-to-webhook) only admits pod
# identities, so kube-apiserver calls to its CRD-validating webhook are
# dropped and CRD creation fails with a webhook timeout. On the hosted
# cluster the kube-apiserver reaches the webhook through konnectivity, whose
# agent dials the pod from the node, so allow the host, remote-node and
# kube-apiserver entities. See https://redhat.atlassian.net/browse/OCPBUGS-147916
# (the same workaround is applied on the management cluster by cilium-conf).
# The operator only exists on 5.1+; its namespace may still be missing early
# in the hosted cluster's payload rollout, so wait for it rather than failing.
if [[ "$OCP_MAJOR" -gt 5 ]] || { [[ "$OCP_MAJOR" -eq 5 ]] && [[ "$OCP_MINOR" -ge 1 ]]; }; then
    if timeout 30m bash -c "until oc get namespace openshift-compatibility-requirements-operator &>/dev/null; do sleep 10; done"; then
        oc apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: allow-kube-apiserver-to-compatibility-webhook
  namespace: openshift-compatibility-requirements-operator
spec:
  endpointSelector:
    matchLabels:
      k8s-app: compatibility-requirements-controllers
  ingress:
  - fromEntities:
    - host
    - remote-node
    - kube-apiserver
    toPorts:
    - ports:
      - port: "9443"
        protocol: TCP
EOF
    else
        echo "WARNING: openshift-compatibility-requirements-operator namespace not found, skipping the compatibility-requirements webhook CiliumNetworkPolicy"
    fi
fi

echo "Cilium NetworkPolicy workarounds applied successfully"
