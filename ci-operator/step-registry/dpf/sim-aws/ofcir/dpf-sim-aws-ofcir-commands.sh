#!/bin/bash
set -euo pipefail
umask 077

# ofcir-acquire records its lease separately; ofcir-release owns teardown.
lease=${SHARED_DIR}/cir
ip=$(jq -er 'select(.status == "in use") | .ip | select(type == "string" and test("^[0-9]+(\\.[0-9]+){3}$"))' "$lease")
port=$(<"${SHARED_DIR}/server-sshport")
[[ $port =~ ^[0-9]{1,5}$ ]] && ((10#$port >= 1 && 10#$port <= 65535))
pool=$(jq -r '.pool // "unreported" | if type=="string" and test("^[a-zA-Z0-9._-]+$") then . else "unreported" end' "$lease")
printf 'OFCIR Arm lease pool: %s\n' "$pool"

# shellcheck disable=SC1091
source "${SHARED_DIR}/packet-conf.sh"
key=$(mktemp)
trap 'rm -f -- "$key"' EXIT
install -m 0600 "${CLUSTER_PROFILE_DIR}/packet-ssh-key" "$key"
ssh -i "$key" -p "$port" -o BatchMode=yes -o ConnectTimeout=15 \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
  "root@$ip" 'bash -se' <<'REMOTE'
set -euo pipefail
[[ $(uname -m) == aarch64 && -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]
awk '/^MemTotal:/ { exit !($2 >= 24 * 1024 * 1024) }' /proc/meminfo
df -Pk /root | awk 'NR == 2 { exit !($4 >= 40 * 1024 * 1024) }'
# 192.168.200.0/24 is reserved for this lease's private simulator LAN.
python3 - <<'PY'
import ipaddress, json, subprocess
lan = ipaddress.ip_network('192.168.200.0/24')
for route in json.loads(subprocess.check_output(['ip', '-j', '-4', 'route', 'show', 'table', 'all'])):
    dst = route.get('dst', 'default')
    if dst not in ('default', '0.0.0.0/0') and lan.overlaps(ipaddress.ip_network(dst, strict=False)):
        raise SystemExit('Simulator LAN overlaps an existing lease route')
PY
vendor=$(< /sys/class/dmi/id/sys_vendor) 2>/dev/null || vendor=''
case "$vendor" in
  'Amazon EC2') echo 'Lease host identifies as AWS EC2; this is not evidence of savings over direct EC2.' ;;
  *) echo 'Lease host does not identify as AWS EC2 in DMI; confirm actual provider with the pool owner.' ;;
esac
printf 'Arm capability check passed: hardware KVM, RAM, disk and private LAN.\n'
REMOTE

# Only endpoint and network settings are shared; every SSH step reads the
# profile key directly rather than putting it in SHARED_DIR or artifacts.
{
  printf 'ARM_PUBLIC_IP=%q\nARM_SSH_PORT=%q\n' "$ip" "$port"
  printf 'PRIVATE_LAN_CIDR=192.168.200.0/24\nVPC_CIDR=\n'
} > "${SHARED_DIR}/dpf-sim-hypervisors.env"
cat > "${SHARED_DIR}/dpf-sim-ssh-user.sh" <<'SH'
dpf_sim_ssh_key() {
  local key
  key=$(mktemp) || return
  install -m 0600 "${CLUSTER_PROFILE_DIR}/packet-ssh-key" "$key" || { rm -f -- "$key"; return 1; }
  printf '%s\n' "$key"
}
SH
