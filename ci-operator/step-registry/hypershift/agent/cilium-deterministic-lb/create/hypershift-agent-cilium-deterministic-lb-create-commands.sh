#!/bin/bash
set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
namespace=cilium-ipam-e2e
# Use the second IP of one contiguous range. In the pinned Cilium 1.19
# allocator, a Service without an explicit IP request gets the first free IP.
# Both addresses are on the isolated dev-scripts network, away from ingress.
pool_start=192.168.111.70
vip=192.168.111.71
[[ "${PROW_JOB_ID:?}" =~ ^[[:alnum:]._-]+$ && "${AGENT_NAMESPACE}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]
cluster_name=$(printf '%s' "${PROW_JOB_ID}" | sha256sum | cut -c1-20)
control_plane_namespace="${namespace}-${cluster_name}"
lease=$(<"${SHARED_DIR}/ofcir-lease-name")
: "${lease:?expected the isolated OFCIR lease recorded during acquisition}"

# Check the actual leased host before allocating or advertising the address.
# shellcheck disable=SC1091,SC2154
source "${SHARED_DIR}/packet-conf.sh"
set +x
# shellcheck disable=SC2154
ssh "${SSHOPTS[@]}" "root@${IP}" python3 - "${pool_start}" "${vip}" <<'PY'
import ipaddress
import subprocess
import sys
import xml.etree.ElementTree as ET

addresses = [ipaddress.IPv4Address(value) for value in sys.argv[1:]]
network = ET.fromstring(subprocess.check_output(["virsh", "net-dumpxml", "ostestbm"]))
for config in network.findall("ip"):
    if config.get("family", "ipv4") != "ipv4":
        continue
    iface = ipaddress.IPv4Interface(f"{config.attrib['address']}/{config.get('prefix') or config.attrib['netmask']}")
    if not all(address in iface.network for address in addresses):
        continue
    reserved = {iface.ip, iface.network.network_address, iface.network.broadcast_address}
    reserved.update(ipaddress.IPv4Address(host.attrib["ip"]) for host in config.findall("dhcp/host"))
    bridge = network.find("bridge").attrib["name"]
    for address in addresses:
        if address in reserved or any(
            ipaddress.IPv4Address(pool.attrib["start"]) <= address <= ipaddress.IPv4Address(pool.attrib["end"])
            for pool in config.findall("dhcp/range")
        ):
            sys.exit("The KAS pool overlaps a dev-scripts reservation or DHCP range")
        subprocess.run(["arping", "-D", "-q", "-c", "2", "-w", "3", "-I", bridge, str(address)], check=True)
    break
else:
    sys.exit("The KAS pool is outside the dev-scripts network")
PY

oc wait --for=condition=Established crd/ciliumloadbalancerippools.cilium.io crd/ciliuml2announcementpolicies.cilium.io --timeout=3m
oc -n cilium rollout status daemonset/cilium --timeout=5m
oc -n cilium rollout status deployment/cilium-operator --timeout=5m

work_dir=$(mktemp -d)
trap 'rm -rf -- "${work_dir}"' EXIT
trap 'exit 1' TERM INT
base_domain=$(oc get dns/cluster -o jsonpath='{.spec.baseDomain}')
: "${base_domain:?expected the management cluster DNS domain}"
oc extract secret/pull-secret -n openshift-config --to="${work_dir}"
oc get imagedigestmirrorsets,imagecontentsourcepolicies -o json | jq '
  [.items[] | select(.kind == "ImageDigestMirrorSet") | .spec.imageDigestMirrors[]] +
  [.items[] | select(.kind == "ImageContentSourcePolicy") | .spec.repositoryDigestMirrors[]] |
  unique_by(.source) | map({source, mirrors})
' > "${work_dir}/mirror-config.json"

# Record the ownership before the first create, including a failed submission.
printf '%s\n' "${cluster_name}" > "${SHARED_DIR}/cluster-name"
printf '%s\n' "${vip}" > "${SHARED_DIR}/agent_cilium_lb_ip"
jq -n --arg job "${PROW_JOB_ID}" --arg cluster "${cluster_name}" --arg lease "${lease}" \
  --arg namespace "${namespace}" --arg controlPlaneNamespace "${control_plane_namespace}" \
  --arg agents "${AGENT_NAMESPACE}" --arg poolStart "${pool_start}" --arg vip "${vip}" \
  '{jira:"CNTRLPLANE-5199", prowJobID:$job, cluster:$cluster, ofcirLease:$lease, guestNamespace:$namespace, controlPlaneNamespace:$controlPlaneNamespace, agentNamespace:$agents, poolStart:$poolStart, vip:$vip}' \
  > "${ARTIFACT_DIR}/agent-cilium-deterministic-lb-resources.json"

ownership() {
    cat <<EOF
  labels:
    hypershift.openshift.io/e2e-run: "${cluster_name}"
    hypershift.openshift.io/e2e-jira: CNTRLPLANE-5199
  annotations:
    hypershift.openshift.io/prow-job-id: "${PROW_JOB_ID}"
EOF
}

for ns in "${namespace}" "${AGENT_NAMESPACE}"; do
    oc create -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${ns}
$(ownership)
EOF
done

oc create -f - <<EOF
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: deterministic-kas-ip-${cluster_name}
$(ownership)
spec:
  blocks:
  - start: ${pool_start}
    stop: ${vip}
  serviceSelector:
    matchLabels:
      io.kubernetes.service.namespace: ${control_plane_namespace}
      io.kubernetes.service.name: kube-apiserver
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: deterministic-kas-ip-${cluster_name}
$(ownership)
spec:
  loadBalancerIPs: true
  serviceSelector:
    matchLabels:
      io.kubernetes.service.namespace: ${control_plane_namespace}
      io.kubernetes.service.name: kube-apiserver
EOF

/hypershift/bin/hypershift create cluster agent \
    --name="${cluster_name}" --namespace="${namespace}" --agent-namespace="${AGENT_NAMESPACE}" \
    --base-domain="${base_domain}" --network-type=Other --node-pool-replicas=0 \
    --release-image="${RELEASE_IMAGE_LATEST}" --control-plane-operator-image="${CONTROL_PLANE_OPERATOR_IMAGE}" \
    --pull-secret="${work_dir}/.dockerconfigjson" --ssh-key="${SHARED_DIR}/id_rsa.pub" \
    --image-content-sources="${work_dir}/mirror-config.json" \
    --labels="hypershift.openshift.io/e2e-run=${cluster_name}" --labels=hypershift.openshift.io/e2e-jira=CNTRLPLANE-5199 \
    --annotations="hypershift.openshift.io/prow-job-id=${PROW_JOB_ID}" \
    --disable-cluster-capabilities=Ingress,Console \
    --service-publishing-strategy=LoadBalancer --kas-service-annotations="lbipam.cilium.io/ips=${vip}"

oc -n "${namespace}" label "nodepool/${cluster_name}" \
    "hypershift.openshift.io/e2e-run=${cluster_name}" hypershift.openshift.io/e2e-jira=CNTRLPLANE-5199
oc -n "${namespace}" annotate "nodepool/${cluster_name}" "hypershift.openshift.io/prow-job-id=${PROW_JOB_ID}"
oc -n "${namespace}" wait "hostedcluster/${cluster_name}" --for=condition=DeterministicLBIPSupported=True --timeout=10m
# Wait for a usable guest, but leave the exact address assertion to Ginkgo.
oc -n "${namespace}" wait "hostedcluster/${cluster_name}" --for=condition=Available=True --timeout=25m
oc label "namespace/${control_plane_namespace}" \
    "hypershift.openshift.io/e2e-run=${cluster_name}" hypershift.openshift.io/e2e-jira=CNTRLPLANE-5199
oc annotate "namespace/${control_plane_namespace}" "hypershift.openshift.io/prow-job-id=${PROW_JOB_ID}"

# Host-networked ingress routers on other workers reach the Ignition proxy as remote-node.
oc apply -f - <<EOF
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: allow-ignition-proxy-from-remote-nodes
  namespace: ${control_plane_namespace}
$(ownership)
spec:
  endpointSelector:
    matchLabels:
      app: ignition-server-proxy
  enableDefaultDeny:
    ingress: false
  ingress:
  - fromEntities:
    - remote-node
    toPorts:
    - ports:
      - port: "8443"
        protocol: TCP
EOF

/hypershift/bin/hypershift create kubeconfig --name="${cluster_name}" --namespace="${namespace}" > "${SHARED_DIR}/nested_kubeconfig"
