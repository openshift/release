#!/bin/bash
set -euo pipefail
# Both leases were acquired by the stock ofcir-acquire ref.
arm_ip=$(<"${SHARED_DIR}/arm-server-ip")
arm_port=$(<"${SHARED_DIR}/arm-server-sshport")
x86_ip=$(<"${SHARED_DIR}/server-ip")
x86_port=22
if [[ -s ${SHARED_DIR}/server-sshport ]]; then x86_port=$(<"${SHARED_DIR}/server-sshport"); fi
[[ $arm_ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && $x86_ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && $arm_ip != "$x86_ip" ]]
[[ $arm_port == 22 && $x86_port == 22 ]] || { echo 'The shared simulator deployment currently requires port 22 on both leased hosts.' >&2; exit 1; }
install -m 0600 "${CLUSTER_PROFILE_DIR}/packet-ssh-key" "${SHARED_DIR}/dpf-sim-ssh-key"
cat > "${SHARED_DIR}/dpf-sim-ssh-user.sh" <<'SSH_USER'
if ! whoami >/dev/null 2>&1; then
  [[ -w /etc/passwd ]] || { echo 'Cannot register CI SSH user' >&2; return 1; }
  printf 'dpf-ci:x:%s:0:DPF CI SSH user:%s:/sbin/nologin\n' "$(id -u)" "${HOME:-/tmp}" >> /etc/passwd
fi
dpf_sim_ssh_key() {
  local key
  key=$(mktemp) || return
  install -m 0600 "${SHARED_DIR}/dpf-sim-ssh-key" "$key" || { rm -f "$key"; return 1; }
  printf '%s\n' "$key"
}
SSH_USER
# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-ssh-user.sh"
key=$(dpf_sim_ssh_key)
known_hosts=$(mktemp)
trap 'rm -f -- "$key" "$known_hosts"' EXIT
opts=(-i "$key" -o "UserKnownHostsFile=$known_hosts" -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=8)
ssh "${opts[@]}" "root@$arm_ip" 'test "$(uname -m)" = aarch64 && test -c /dev/kvm'
ssh "${opts[@]}" "root@$x86_ip" 'test "$(uname -m)" = x86_64 && test -c /dev/kvm && virsh list --name | grep -q .'
export KUBECONFIG="${SHARED_DIR}/kubeconfig"
node=$(oc --request-timeout=15s get nodes -o json | jq -er '.items|select(length==1)|.[0].metadata.name')
oc --request-timeout=15s label node "$node" dpf-sim/storage=true --overwrite
node_ip=$(oc --request-timeout=15s get node "$node" -o json | jq -er '.status.addresses[]|select(.type=="InternalIP" and (.address|test("^[0-9.]+$"))).address')
# The API is in the x86 host's VM network. The deploy step must establish and
# probe the route over the simulator LAN before deploying any simulators.
{
  printf 'ARM_PUBLIC_IP=%q\nX86_PUBLIC_IP=%q\nX86_PRIVATE_IP=%q\n' "$arm_ip" "$x86_ip" "$x86_ip"
  printf 'PRIVATE_LAN_CIDR=192.168.200.0/24\nVTEP_CIDR=10.250.120.0/22\n'
  printf 'VPC_CIDR=%q\nOFCIR_SNO_API_IP=%q\n' "$node_ip/32" "$node_ip"
} > "${SHARED_DIR}/dpf-sim-hypervisors.env"
echo 'OFCIR x86 and Arm SSH/KVM checks passed; simulator API route must pass before deployment.'
