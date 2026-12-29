#!/bin/bash
set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
vip=${HYPERSHIFT_AGENT_KAS_VIP:?}
[[ "${vip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ && "${vip}" != 192.168.111.30 ]] || {
    echo 'The KAS VIP must be IPv4 and distinct from the dev-scripts guest ingress VIP.' >&2
    exit 1
}
[[ "${PROW_JOB_ID}" =~ ^[[:alnum:]._-]+$ && "${AGENT_NAMESPACE}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]
cluster_name=$(printf '%s' "${PROW_JOB_ID}" | sha256sum | cut -c1-20)
lease=$(jq -er 'select(.type == "host_384gb_el9") | .name | select(length > 0)' "${SHARED_DIR}/cir")

# Verify the live libvirt network before advertising the address. OFCIR leases
# the entire host per job, so a free VIP is not shared with another Prow job.
# shellcheck disable=SC1091,SC2154
source "${SHARED_DIR}/packet-conf.sh"
set +x
# shellcheck disable=SC2154
ssh "${SSHOPTS[@]}" "root@${IP}" python3 - "${vip}" <<'PY'
import ipaddress
import subprocess
import sys
import xml.etree.ElementTree as ET

vip = ipaddress.IPv4Address(sys.argv[1])
network = ET.fromstring(subprocess.check_output(["virsh", "net-dumpxml", "ostestbm"]))
for config in network.findall("ip"):
    if config.get("family", "ipv4") != "ipv4":
        continue
    iface = ipaddress.IPv4Interface(f"{config.attrib['address']}/{config.get('prefix') or config.attrib['netmask']}")
    if vip not in iface.network:
        continue
    reserved = [iface.ip, iface.network.network_address, iface.network.broadcast_address]
    reserved.extend(ipaddress.IPv4Address(host.attrib["ip"]) for host in config.findall("dhcp/host"))
    if vip in reserved or any(
        ipaddress.IPv4Address(pool.attrib["start"]) <= vip <= ipaddress.IPv4Address(pool.attrib["end"])
        for pool in config.findall("dhcp/range")
    ):
        sys.exit("The KAS VIP is reserved or belongs to the dev-scripts DHCP range")
    bridge = network.find("bridge").attrib["name"]
    subprocess.run(["arping", "-D", "-q", "-c", "2", "-w", "3", "-I", bridge, str(vip)], check=True)
    break
else:
    sys.exit("The KAS VIP is outside the dev-scripts network")
PY

# Publish identifiers before the first API write so teardown can handle partial setup.
printf '%s\n' "${vip}" > "${SHARED_DIR}/agent_deterministic_lb_ip"
jq -n --arg job "${PROW_JOB_ID}" --arg cluster "${cluster_name}" --arg lease "${lease}" \
  --arg namespace "${AGENT_NAMESPACE}" --arg vip "${vip}" \
  '{jira:"CNTRLPLANE-5198", prowJobID:$job, cluster:$cluster, ofcirLease:$lease, guestNamespace:"agent-deterministic-lb", agentNamespace:$namespace, vip:$vip}' \
  > "${ARTIFACT_DIR}/agent-deterministic-lb-resources.json"

ownership() {
    cat <<EOF
  labels:
    hypershift.openshift.io/e2e-run: "${cluster_name}"
    hypershift.openshift.io/e2e-jira: CNTRLPLANE-5198
  annotations:
    hypershift.openshift.io/prow-job-id: "${PROW_JOB_ID}"
EOF
}

for namespace in agent-deterministic-lb "${AGENT_NAMESPACE}"; do
    oc create -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${namespace}
$(ownership)
EOF
done

metallb() {
    cat <<EOF
apiVersion: metallb.io/v1beta1
kind: MetalLB
metadata:
  name: metallb
  namespace: metallb-system
$(ownership)
spec:
  loadBalancerClass: metallb.io/metallb
EOF
}

oc explain metallb.spec.loadBalancerClass >/dev/null
deadline=$((SECONDS + 300))
until metallb | oc create --dry-run=server -f - >/dev/null; do
    (( SECONDS < deadline )) || exit 1
    sleep 5
done
metallb | oc create -f -
deadline=$((SECONDS + 300))
until oc -n metallb-system get deployment/controller daemonset/speaker >/dev/null; do
    (( SECONDS < deadline )) || exit 1
    sleep 5
done
oc -n metallb-system rollout status deployment/controller --timeout=5m
oc -n metallb-system rollout status daemonset/speaker --timeout=5m

oc create -f - <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: deterministic-kas-ip
  namespace: metallb-system
$(ownership)
spec:
  autoAssign: false
  addresses:
  - ${vip}/32
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: deterministic-kas-ip
  namespace: metallb-system
$(ownership)
spec:
  ipAddressPools:
  - deterministic-kas-ip
EOF
