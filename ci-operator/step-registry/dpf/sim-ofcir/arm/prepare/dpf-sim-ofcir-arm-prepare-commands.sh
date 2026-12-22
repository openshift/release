#!/bin/bash
set -euo pipefail
helper_commit=a5e8724fff09cf1da3aeb07a077b77522565bf3d
export OFCIR_ARM_STATE="${SHARED_DIR}/dpf-ofcir-arm" OFCIR_ARM_FLAT_STATE=true
export OFCIR_ARM_OWNER="${JOB_NAME}/${BUILD_ID}-dpf-arm"
export OFCIR_TOKEN_FILE="${CLUSTER_PROFILE_DIR}/ofcir-auth-token"
if [[ -s ${CLUSTER_PROFILE_DIR}/ofcir-ca.crt ]]; then
  export OFCIR_CA_FILE="${CLUSTER_PROFILE_DIR}/ofcir-ca.crt"
fi
# Release runs in a separate post pod even if allocation or setup fails.
helper="${SHARED_DIR}/dpf-ofcir-arm-lease.sh"
curl --disable --fail --silent --show-error --proto '=https' --max-time 30 \
  "https://raw.githubusercontent.com/omertuc/dpusimaas/${helper_commit}/deploy/ofcir-arm-lease.sh" -o "$helper"
bash "$helper" acquire
arm_ip=$(jq -er '.ip' "${OFCIR_ARM_STATE}-lease.json")
arm_port=$(jq -er '.ssh_port' "${OFCIR_ARM_STATE}-lease.json")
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
install -m 0600 "$known_hosts" "${SHARED_DIR}/dpf-sim-known-hosts"
# Confirm the host can reach the Arm SSH endpoint before preparing DPF. Use
# the observed route source to restrict the ephemeral PCIe runner key.
printf -v arm_probe '%q ' bash -ceu 'timeout 8 bash -c '\''exec 3<>"/dev/tcp/$1/22"'\'' -- "$1"; ip -o route get "$1" | awk '\''{for(i=1;i<NF;i++)if($i=="src") print $(i+1)}'\''' -- "$arm_ip"
x86_source=$(ssh "${opts[@]}" "root@$x86_ip" "$arm_probe")
[[ $x86_source =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
export KUBECONFIG="${SHARED_DIR}/kubeconfig"
node=$(oc --request-timeout=15s get nodes -o json | jq -er '.items|select(length==1)|.[0].metadata.name')
oc --request-timeout=15s label node "$node" dpf-sim/storage=true --overwrite
node_ip=$(oc --request-timeout=15s get node "$node" -o json | jq -er '.status.addresses[]|select(.type=="InternalIP" and (.address|test("^[0-9.]+$"))).address')
# Fail clearly rather than claim a routed simulator LAN from the mere fact of
# receiving leases. This check never forwards credentials.
printf -v probe '%q ' timeout 8 bash -c 'exec 3<>"/dev/tcp/$1/6443"' -- "$node_ip"
ssh "${opts[@]}" "root@$arm_ip" "$probe" || { echo 'Arm lease cannot reach the management VM API over direct TCP.' >&2; exit 1; }
# Only reachability, not authentication or datapath, is asserted above. The
# DPF installer and traffic step must still verify those with the stock tests.
{
  printf 'ARM_PUBLIC_IP=%q\nARM_PRIVATE_IP=%q\nX86_PUBLIC_IP=%q\nX86_PRIVATE_IP=%q\n' "$arm_ip" "$arm_ip" "$x86_ip" "$x86_ip"
  printf 'DPF_PCIE_X86_SSH_SOURCE=%q\n' "$x86_source"
  printf 'PRIVATE_LAN_CIDR=192.168.200.0/24\nVTEP_CIDR=10.250.120.0/22\n'
  printf 'VPC_CIDR=%q\n' "$node_ip/32"
} > "${SHARED_DIR}/dpf-sim-hypervisors.env"
echo 'OFCIR x86 and Arm leases are active; the Arm host reached the OpenShift API port.'
