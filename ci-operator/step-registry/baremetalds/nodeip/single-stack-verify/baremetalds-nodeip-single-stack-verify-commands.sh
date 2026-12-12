#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ baremetalds nodeip single-stack verify command ************"

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SHARED_DIR}/proxy-conf.sh"
fi

OUT_DIR="${ARTIFACT_DIR}/nodeip-single-stack-verify"
mkdir -p "${OUT_DIR}"

is_ipv6() { [[ "$1" == *:* ]]; }

cidrs=$(oc get network.config.openshift.io cluster -o jsonpath='{range .status.clusterNetwork[*]}{.cidr}{"\n"}{end}')
has_v4=false
has_v6=false
for cidr in ${cidrs}; do
  if is_ipv6 "${cidr}"; then has_v6=true; else has_v4=true; fi
done
if [[ "${has_v4}" == "${has_v6}" ]]; then
  echo "ERROR: expected a single-stack cluster, got cluster networks: ${cidrs//$'\n'/ }"
  exit 1
fi
if [[ "${has_v6}" == "true" ]]; then
  family=IPv6
  other_route_cmd="ip -4 route show default"
  other_file=/run/nodeip-configuration/ipv4
else
  family=IPv4
  other_route_cmd="ip -6 route show default"
  other_file=/run/nodeip-configuration/ipv6
fi
echo "Cluster family: ${family}"

in_family() {
  if is_ipv6 "$1"; then [[ "${family}" == "IPv6" ]]; else [[ "${family}" == "IPv4" ]]; fi
}

# Runs a read-only command on the host, retrying because oc debug can fail
# transiently while the debug pod is scheduled.
host_exec() {
  local node=$1 script=$2 attempt
  for attempt in 1 2 3; do
    if oc debug -n default --quiet "node/${node}" -- chroot /host bash -c "${script}" 2>/dev/null; then
      return 0
    fi
    echo "oc debug on ${node} failed (attempt ${attempt}), retrying" >&2
    sleep 10
  done
  return 1
}

failures=0
fail() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}

nodes=$(oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
[[ -n "${nodes}" ]] || { echo "ERROR: no nodes found"; exit 1; }

for node in ${nodes}; do
  echo "--- ${node}"
  internal_ips=$(oc get node "${node}" -o jsonpath='{range .status.addresses[?(@.type=="InternalIP")]}{.address}{"\n"}{end}')
  echo "InternalIP: ${internal_ips//$'\n'/ }"
  [[ -n "${internal_ips}" ]] || fail "${node}: no InternalIP"
  for ip in ${internal_ips}; do
    in_family "${ip}" || fail "${node}: InternalIP ${ip} is not ${family}"
  done

  if ! host_exec "${node}" "
    echo '### other-family default route'; ${other_route_cmd}
    echo '### 20-nodenet.conf'; cat /etc/systemd/system/kubelet.service.d/20-nodenet.conf
    echo '### other-family file'; if [ -e ${other_file} ]; then echo present; cat ${other_file}; else echo absent; fi
    echo '### addresses'; ip -o addr show scope global
  " > "${OUT_DIR}/${node}.txt"; then
    fail "${node}: could not read host state"
    continue
  fi

  section() { awk -v s="### $1" '$0 == s {f=1; next} /^### / {f=0} f' "${OUT_DIR}/${node}.txt"; }

  if [[ -z "$(section 'other-family default route')" ]]; then
    fail "${node}: no default route of the other family, the topology does not exercise --single-stack"
  fi

  nodenet=$(section '20-nodenet.conf')
  node_ip=$(sed -n 's/.*KUBELET_NODE_IP=\([^" ]*\).*/\1/p' <<< "${nodenet}")
  node_ips=$(sed -n 's/.*KUBELET_NODE_IPS=\([^" ]*\).*/\1/p' <<< "${nodenet}")
  echo "KUBELET_NODE_IP=${node_ip} KUBELET_NODE_IPS=${node_ips}"
  [[ -n "${node_ip}" ]] || fail "${node}: KUBELET_NODE_IP not found in 20-nodenet.conf"
  for ip in ${node_ip} ${node_ips//,/ }; do
    in_family "${ip}" || fail "${node}: ${ip} in 20-nodenet.conf is not ${family}"
  done

  if [[ "$(section 'other-family file' | head -n1)" != "absent" ]]; then
    fail "${node}: ${other_file} exists: $(section 'other-family file' | tail -n +2)"
  fi
done

if ((failures > 0)); then
  echo "${failures} check(s) failed"
  exit 1
fi
echo "All nodes use only ${family} node IPs"
