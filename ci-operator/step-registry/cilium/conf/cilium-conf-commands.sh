#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail
set -x

CILIUM_VERSION="${CILIUM_VERSION:-1.19.4}"
CILIUM_REPOSITORY="${CILIUM_REPOSITORY:-oci://quay.io/cilium/charts/cilium}"
CILIUM_CLI_VERSION="${CILIUM_CLI_VERSION:-0.19.2}"
ENDPOINT_ROUTES="${ENDPOINT_ROUTES:-true}"
HUBBLE="${HUBBLE:-true}"
TUNNEL_PORT="${TUNNEL_PORT:-4789}"
SHARED_DIR="${SHARED_DIR:-/tmp/shared_dir}"
l2_args=()
if [[ -n "${CILIUM_L2_ANNOUNCEMENTS_API_HOST:-}" ]]; then
  l2_args=(
    --set l2announcements.enabled=true
    --set kubeProxyReplacement=true
    --set "k8sServiceHost=${CILIUM_L2_ANNOUNCEMENTS_API_HOST}"
    --set k8sServicePort=6443
    --set k8sClientRateLimit.qps=50
    --set k8sClientRateLimit.burst=100
  )
fi

if [[ -f "${SHARED_DIR}/install-config.yaml" ]]; then
  sed -i "s/networkType: .*/networkType: Cilium/" "${SHARED_DIR}/install-config.yaml"
fi

cat > "${SHARED_DIR}/manifest_cluster-network-03-config.yml" << EOF
apiVersion: operator.openshift.io/v1
kind: Network
metadata:
  name: cluster
spec:
  clusterNetwork:
  - cidr: 10.128.0.0/14
    hostPrefix: 23
  networkType: Cilium
  serviceNetwork:
  - 172.30.0.0/16
EOF
if [[ -n "${CILIUM_L2_ANNOUNCEMENTS_API_HOST:-}" ]]; then
  printf '  deployKubeProxy: false\n' >> "${SHARED_DIR}/manifest_cluster-network-03-config.yml"
fi

mkdir -p /tmp/bin
curl --fail --retry 3 -sS -L \
  "https://github.com/cilium/cilium-cli/releases/download/v${CILIUM_CLI_VERSION}/cilium-linux-amd64.tar.gz" \
  -o /tmp/cilium-linux-amd64.tar.gz
curl --fail --retry 3 -sS -L \
  "https://github.com/cilium/cilium-cli/releases/download/v${CILIUM_CLI_VERSION}/cilium-linux-amd64.tar.gz.sha256sum" \
  -o /tmp/cilium-linux-amd64.tar.gz.sha256sum
(cd /tmp && sha256sum --check cilium-linux-amd64.tar.gz.sha256sum)
tar -xzC /tmp/bin/ -f /tmp/cilium-linux-amd64.tar.gz
chmod +x /tmp/bin/cilium
export PATH=/tmp/bin:$PATH

cat > "${SHARED_DIR}/manifest_cilium-00-namespace.yaml" <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: cilium
EOF

# Workaround for OCPBUGS-86033: override the default 0.3.1 cniVersion
cat > "${SHARED_DIR}/manifest_cilium-00-cni-override-configmap.yaml" <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: cilium-cni-override
  namespace: cilium
data:
  cilium-override.conf: |
    {
      "cniVersion": "0.4.0",
      "name": "portmap",
      "plugins": [
        {
            "type": "cilium-cni",
            "enable-debug": true,
            "log-file": "/var/run/cilium/cilium-cni.log"
        },
        {
          "type": "portmap",
          "capabilities": {"portMappings": true}
        }
      ]
    }
EOF

# Workaround for OCPBUGS-85607: Apply Cilium NetworkPolicy to allow DNS pods to reach kube-apiserver
# This needs to be applied on the management cluster for Hypershift Cilium jobs
cat > "${SHARED_DIR}/manifest_cilium-00-network-policy-dns.yaml" <<EOF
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
    - kube-apiserver
EOF

# Workaround for https://redhat.atlassian.net/browse/OCPBUGS-150762
# AAQ's NetworkPolicy selects kube-apiserver pods by label, but Cilium
# identifies the host-networked API server through its kube-apiserver entity.
# The KubeVirt install step applies this after creating openshift-cnv.
cat > "${SHARED_DIR}/cilium-network-policy-aaq-allow-kube-apiserver.yaml" <<EOF
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: aaq-allow-kube-apiserver
  namespace: openshift-cnv
spec:
  endpointSelector:
    matchExpressions:
    - key: aaq.kubevirt.io
      operator: Exists
  enableDefaultDeny:
    egress: false
  egress:
  - toEntities:
    - kube-apiserver
    toPorts:
    - ports:
      - port: "443"
        protocol: TCP
      - port: "6443"
        protocol: TCP
EOF

# Workaround for ACM-48279: Allow infrastructure-operator to access kube-apiserver.
# The rendered assisted-service chart ships no baseline NetworkPolicy for this pod,
# so keep the rule additive (enableDefaultDeny.egress=false): enabling egress
# default-deny would also drop unrelated traffic such as DNS.
# Keep this out of manifest_* so it is not applied before MCE creates its namespace.
cat > "${SHARED_DIR}/cilium-network-policy-infrastructure-operator-allow-kube-apiserver.yaml" <<EOF
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: infrastructure-operator-allow-kube-apiserver
  namespace: multicluster-engine
spec:
  endpointSelector:
    matchLabels:
      control-plane: infrastructure-operator
  enableDefaultDeny:
    egress: false
  egress:
  - toEntities:
    - kube-apiserver
    toPorts:
    - ports:
      - port: "443"
        protocol: TCP
      - port: "6443"
        protocol: TCP
EOF

# Workaround for ACM-49941: Allow cross-node ingress to the HCP CLI download pod.
# No baseline NetworkPolicy gates this pod on the MCE versions under test, so keep
# the rule additive (enableDefaultDeny.ingress=false): enabling ingress default-deny
# would drop traffic the pod currently serves.
# Keep this out of manifest_* so it is applied after MCE creates its namespace.
cat > "${SHARED_DIR}/cilium-network-policy-hcp-cli-download-allow-remote-nodes.yaml" <<EOF
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: hcp-cli-download-allow-remote-nodes
  namespace: multicluster-engine
spec:
  endpointSelector:
    matchLabels:
      app: hcp-cli-download
  enableDefaultDeny:
    ingress: false
  ingress:
  - fromEntities:
    - remote-node
    toPorts:
    - ports:
      - port: "8080"
        protocol: TCP
EOF

# Workaround for the 5.1+ https://redhat.atlassian.net/browse/OCPBUGS-147916
# compatibility-requirements operator blocking CRD creation on Cilium clusters.
# The operator's NetworkPolicy (allow-ingress-to-webhook) only admits pod identities,
# so kube-apiserver (host-network) calls to its CRD-validating webhook are dropped and
# every CRD create fails with a 10s webhook timeout.
if OCP_RELEASE_VERSION=$(oc adm release info -a "${CLUSTER_PROFILE_DIR}/pull-secret" \
    "${OPENSHIFT_INSTALL_RELEASE_IMAGE}" -o jsonpath='{.metadata.version}' 2>/dev/null); then
  OCP_MAJOR=$(echo "${OCP_RELEASE_VERSION}" | cut -d. -f1)
  OCP_MINOR=$(echo "${OCP_RELEASE_VERSION}" | cut -d. -f2)
  if [[ "${OCP_MAJOR}" -gt 5 ]] || { [[ "${OCP_MAJOR}" -eq 5 ]] && [[ "${OCP_MINOR}" -ge 1 ]]; }; then
    echo "Detected OpenShift ${OCP_RELEASE_VERSION}, adding the compatibility-requirements webhook CiliumNetworkPolicy"
    cat > "${SHARED_DIR}/manifest_cilium-00-network-policy-compatibility-requirements-webhook.yaml" <<EOF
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
  fi
else
  echo "WARNING: could not detect the OpenShift version from ${OPENSHIFT_INSTALL_RELEASE_IMAGE}, skipping the compatibility-requirements webhook CiliumNetworkPolicy"
fi

cat > "${SHARED_DIR}/manifest_cilium-00-scc-privileged.yaml" <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: cilium-scc-privileged
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:openshift:scc:privileged
subjects:
- kind: ServiceAccount
  name: cilium
  namespace: cilium
- kind: ServiceAccount
  name: cilium-operator
  namespace: cilium
- kind: ServiceAccount
  name: cilium-envoy
  namespace: cilium
EOF

WORKDIR=$(mktemp -d)

# Note: In order to test with a development version, use:
# --repository oci://quay.io/cilium-charts-dev/cilium --version <version>
# where <version> is a tag from https://quay.io/repository/cilium-charts-dev/cilium
cilium install \
    --dry-run \
    --namespace cilium \
    --repository "${CILIUM_REPOSITORY}" \
    --version "${CILIUM_VERSION}" \
    --set debug.enabled=true \
    --set k8s.requireIPv4PodCIDR=true \
    --set logSystemLoad=true \
    --set ipv6.enabled=false \
    --set identityChangeGracePeriod=0s \
    --set ipam.mode=cluster-pool \
    --set "ipam.operator.clusterPoolIPv4PodCIDRList={10.128.0.0/14}" \
    --set ipam.operator.clusterPoolIPv4MaskSize=23 \
    --set ipv4NativeRoutingCIDR=10.128.0.0/14 \
    --set cni.binPath=/var/lib/cni/bin \
    --set cni.confPath=/var/run/multus/cni/net.d \
    --set sessionAffinity=true \
    --set endpointRoutes.enabled="${ENDPOINT_ROUTES}" \
    --set hubble.enabled="${HUBBLE}" \
    --set tunnelPort="${TUNNEL_PORT}" \
    --set clusterHealthPort=9940 \
    --set socketLB.enabled=false \
    --set cni.readCniConf=/etc/cilium-cni/cilium-override.conf \
    --set extraVolumes[0].name=cni-override \
    --set extraVolumes[0].configMap.name=cilium-cni-override \
    --set extraVolumeMounts[0].name=cni-override \
    --set extraVolumeMounts[0].mountPath=/etc/cilium-cni \
    ${l2_args[@]+"${l2_args[@]}"} \
    > "${WORKDIR}/cilium-install-all.yaml"

# Split the multi-document YAML into individual manifest files
csplit -z -f "${WORKDIR}/cilium-part-" -b '%02d.yaml' "${WORKDIR}/cilium-install-all.yaml" '/^---$/' '{*}'
INDEX=1
for f in "${WORKDIR}"/cilium-part-*.yaml; do
  sed -i '/^---$/d' "$f"
  [[ ! -s "$f" ]] && rm -f "$f" && continue
  PADDED=$(printf "%02d" "$INDEX")
  KIND=$(grep '^kind:' "$f" | head -1 | awk '{print $2}' | tr '[:upper:]' '[:lower:]')
  NAME=$(grep '^  name:' "$f" | head -1 | awk '{print $2}' | tr -d '"')
  mv "$f" "${SHARED_DIR}/manifest_cilium-${PADDED}-${KIND}-${NAME}.yaml"
  INDEX=$((INDEX + 1))
done
