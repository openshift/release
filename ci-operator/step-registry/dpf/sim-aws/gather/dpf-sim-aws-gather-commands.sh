#!/bin/bash
set -uo pipefail

ENV_FILE="${SHARED_DIR}/dpf-sim-hypervisors.env"
[[ -f "${ENV_FILE}" ]] || { echo "No hypervisors"; exit 0; }
# shellcheck disable=SC1090
source "${ENV_FILE}"
# shellcheck disable=SC1091
source "${SHARED_DIR}/init-fn.sh" || true
install_jq
[[ -n "${ARM_PUBLIC_IP:-}" ]] || { echo "No hypervisors"; exit 0; }
# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-ssh-user.sh" || exit 1
ssh_key=$(dpf_sim_ssh_key) || exit 1
SSH_OPTS=(-i "$ssh_key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o ConnectTimeout=30 -o BatchMode=yes)
out="${ARTIFACT_DIR}/dpusimaas"
mkdir -p "${out}"

on() {
  local ip=$1 file=$2
  shift 2
  ssh "${SSH_OPTS[@]}" "root@${ip}" "$@" > "${out}/${file}" 2>&1
}

on "${ARM_PUBLIC_IP}" dpusimaas.log journalctl -u dpusimaas --no-pager
on "${ARM_PUBLIC_IP}" dnsmasq.log journalctl -u dpusimaas-dnsmasq --no-pager
on "${ARM_PUBLIC_IP}" dhcp-leases.txt cat /var/lib/dnsmasq/dpusimaas.leases
on "${ARM_PUBLIC_IP}" arm-vms.txt virsh list --all
on "${ARM_PUBLIC_IP}" arm-network.txt 'ip -br addr; ip route; bridge link; nft list table ip dpusimaas'
on "${ARM_PUBLIC_IP}" info.json curl -s localhost/v1/info
ssh "${SSH_OPTS[@]}" "root@${ARM_PUBLIC_IP}" curl -s localhost/v1/dpus |
  jq 'map(del(.bmc_password, .ipmi_password))' > "${out}/leases.json" 2>/dev/null
if [[ -n "${X86_PUBLIC_IP:-}" ]]; then
  on "${X86_PUBLIC_IP}" x86-vms.txt virsh list --all
  on "${X86_PUBLIC_IP}" x86-network.txt 'ip -br addr; ip route; bridge link'
fi
ls -l "${out}"
