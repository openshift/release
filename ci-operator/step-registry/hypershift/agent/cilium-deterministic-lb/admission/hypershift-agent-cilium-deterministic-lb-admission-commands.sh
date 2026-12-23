#!/bin/bash
set -euo pipefail

# MCE's CIDR-only egress rules do not match Cilium's kube-apiserver identity.
oc --kubeconfig "${SHARED_DIR}/kubeconfig" apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: agentinstalladmission-allow-kube-apiserver
  namespace: multicluster-engine
spec:
  endpointSelector:
    matchLabels:
      app: agentinstalladmission
  enableDefaultDeny:
    egress: false
  egress:
  - toEntities:
    - kube-apiserver
    toPorts:
    - ports:
      - port: "6443"
        protocol: TCP
---
# Host-networked OpenShift routers on other workers reach the ISO backend as remote-node.
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: assisted-image-service-from-remote-nodes
  namespace: multicluster-engine
spec:
  endpointSelector:
    matchLabels:
      app: assisted-image-service
  enableDefaultDeny:
    ingress: false
  ingress:
  - fromEntities:
    - remote-node
    toPorts:
    - ports:
      - port: "8080"
        protocol: TCP
---
# The live workers register through a separate Assisted Service route.
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: assisted-service-from-remote-nodes
  namespace: multicluster-engine
spec:
  endpointSelector:
    matchLabels:
      app: assisted-service
  enableDefaultDeny:
    ingress: false
  ingress:
  - fromEntities:
    - remote-node
    toPorts:
    - ports:
      - port: "8090"
        protocol: TCP
EOF

echo "Waiting for the Assisted Installer admission webhook on the management cluster"
oc --kubeconfig "${SHARED_DIR}/kubeconfig" -n multicluster-engine rollout status deployment/agentinstalladmission --timeout=5m
