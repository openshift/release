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
if [[ ${DPF_DEPLOYMENT_MODE:-host-trusted} == zero-trust ]]; then
  # Console logs can contain ignition inputs. Only return fixed labels and
  # counts from the last 256 KiB per guest; never export matching lines.
  if ! ssh "${SSH_OPTS[@]}" "root@${ARM_PUBLIC_IP}" 'bash -s' > "${out}/dpu-console-summary.txt" 2>/dev/null <<'CONSOLE'
shopt -s nullglob
logs=(/var/log/libvirt/qemu/dpusimaas-*.console.log)
printf 'consoles=%d\n' "${#logs[@]}"
for i in "${!logs[@]}"; do
  (( i < 4 )) || break
  printf 'console_index=%d\n' "$i"
  LC_ALL=C tail -c 262144 -- "${logs[i]}" | LC_ALL=C awk '
    { line=tolower($0) }
    line ~ /linux version|kernel command line/ {kernel++}
    line ~ /login:|reached target .*multi-user/ {userspace++}
    line ~ /ignition/ && line ~ /fail|error|timeout/ {ignition++}
    line ~ /install-dpu-agent/ && line ~ /fail|error|exit-code/ {agent_install_fail++}
    line ~ /dpu-agent/ && line !~ /install-dpu-agent/ && line ~ /starting|started/ {agent_start++}
    line ~ /dpu-agent/ && line !~ /install-dpu-agent/ && line ~ /fail|error|exit-code/ {agent_fail++}
    line ~ /kubelet/ && line ~ /fail|error/ {kubelet++}
    line ~ /x509|certificate verify failed/ {tls++}
    line ~ /no route to host|network is unreachable|connection refused|i\/o timeout/ {network++}
    END {printf "kernel=%d userspace=%d ignition_error=%d agent_install_failure=%d agent_start=%d agent_failure=%d kubelet_error=%d tls_error=%d network_error=%d\n",kernel,userspace,ignition,agent_install_fail,agent_start,agent_fail,kubelet,tls,network}
  '
done
CONSOLE
  then
    printf 'console_summary_unavailable\n' > "${out}/dpu-console-summary.txt"
  fi
fi
if [[ -n "${X86_PUBLIC_IP:-}" ]]; then
  on "${X86_PUBLIC_IP}" x86-vms.txt virsh list --all
  on "${X86_PUBLIC_IP}" x86-network.txt 'ip -br addr; ip route; bridge link'
fi
ls -l "${out}"
