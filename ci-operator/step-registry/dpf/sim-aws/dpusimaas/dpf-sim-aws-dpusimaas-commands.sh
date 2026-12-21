#!/bin/bash
set -euo pipefail

ssh_key='' payload='' control_dir=''
cleanup() {
  if [[ -n $control_dir ]]; then
    ssh -S "$control_dir/arm" -O exit -p "$ARM_SSH_PORT" "root@$ARM_PUBLIC_IP" >/dev/null 2>&1 || true
    rm -rf -- "$control_dir"
  fi
  [[ -z $ssh_key ]] || rm -f -- "$ssh_key"
  [[ -z $payload ]] || rm -f -- "$payload"
}
trap cleanup EXIT
if [[ ${DPF_SIM_OFCIR:-false} == true ]]; then
  lease=${SHARED_DIR}/cir
  ARM_PUBLIC_IP=$(jq -er 'select(.status == "in use") | .ip | select(type=="string" and test("^[0-9]+(\\.[0-9]+){3}$"))' "$lease")
  ARM_SSH_PORT=$(<"${SHARED_DIR}/server-sshport")
  [[ $ARM_SSH_PORT =~ ^[0-9]{1,5}$ ]] && ((10#$ARM_SSH_PORT >= 1 && 10#$ARM_SSH_PORT <= 65535))
  jq -r '.pool // "unreported" | strings | select(test("^[a-zA-Z0-9._-]+$")) | "OFCIR Arm lease pool: \(.)"' "$lease"
  PRIVATE_LAN_CIDR=192.168.200.0/24
  VPC_CIDR=''
  # Perform OFCIR root checkout, capability probe and deployment from this
  # single pod. The prior separate capability pod reached the same machine,
  # but SSH from a different deploy pod timed out.
  # shellcheck disable=SC1091
  source "${SHARED_DIR}/packet-conf.sh"
  ssh_key=$(mktemp)
  install -m 0600 "${CLUSTER_PROFILE_DIR}/packet-ssh-key" "$ssh_key"
  control_dir=$(mktemp -d)
  printf 'ARM_PUBLIC_IP=%q\nARM_SSH_PORT=%q\n' "$ARM_PUBLIC_IP" "$ARM_SSH_PORT" > "${SHARED_DIR}/dpf-sim-hypervisors.env"
else
  # shellcheck disable=SC1091
  source "${SHARED_DIR}/dpf-sim-ssh-user.sh"
  # shellcheck disable=SC1091
  source "${SHARED_DIR}/dpf-sim-hypervisors.env"
  ssh_key=$(dpf_sim_ssh_key)
fi
SSH_OPTS=(-i "$ssh_key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=10
  -o BatchMode=yes -o IdentitiesOnly=yes)
arm_opts=()
if [[ -n $control_dir ]]; then
  arm_opts=(-o ControlMaster=auto -o ControlPersist=600 -o "ControlPath=$control_dir/arm")
fi
arm() { ssh "${SSH_OPTS[@]}" "${arm_opts[@]}" -p "${ARM_SSH_PORT:-22}" "root@${ARM_PUBLIC_IP}" "$@"; }
x86() { ssh "${SSH_OPTS[@]}" "root@${X86_PUBLIC_IP}" "$@"; }

echo 'Checking SSH from CI to the Arm simulator'
arm true || { echo 'CI could not SSH to the Arm simulator' >&2; exit 1; }
if [[ ${DPF_SIM_OFCIR:-false} == true ]]; then
  arm 'bash -se' <<'REMOTE'
set -euo pipefail
[[ $(uname -m) == aarch64 && -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]
awk '/^MemTotal:/ { exit !($2 >= 24 * 1024 * 1024) }' /proc/meminfo
df -Pk /root | awk 'NR == 2 { exit !($4 >= 40 * 1024 * 1024) }'
python3 - <<'PY'
import ipaddress, json, subprocess
lan = ipaddress.ip_network('192.168.200.0/24')
for route in json.loads(subprocess.check_output(['ip', '-j', '-4', 'route', 'show', 'table', 'all'])):
    dst = route.get('dst', 'default')
    if dst not in ('default', '0.0.0.0/0') and lan.overlaps(ipaddress.ip_network(dst, strict=False)):
        raise SystemExit('Simulator LAN overlaps an existing lease route')
PY
if grep -qx 'Amazon EC2' /sys/class/dmi/id/sys_vendor 2>/dev/null; then
  echo 'Lease host identifies as AWS EC2.'
fi
echo 'Arm capability check passed: hardware KVM, RAM, disk and private LAN.'
REMOTE
fi
echo 'Setting up simulator deploy SSH access'
arm_key=$(arm 'set -e
  [ -f /root/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -f /root/.ssh/id_ed25519
  key=$(cat /root/.ssh/id_ed25519.pub)
  grep -qxF "$key" /root/.ssh/authorized_keys ||
    printf "\n%s\n" "$key" >> /root/.ssh/authorized_keys
  printf "Host 127.0.0.1\n    IdentityFile /root/.ssh/id_ed25519\n    IdentitiesOnly yes\nHost *\n    StrictHostKeyChecking accept-new\n" > /root/.ssh/config
  chmod 600 /root/.ssh/config
  cat /root/.ssh/id_ed25519.pub') || { echo 'Could not set up the Arm simulator deploy identity' >&2; exit 1; }
# Exercise the exact SSH hops the deploy scripts use before building anything.
echo 'Checking SSH from the Arm simulator to its local deploy target'
arm 'ssh -o BatchMode=yes -o ConnectTimeout=10 root@127.0.0.1 true' || {
  echo 'Arm simulator could not SSH to its local deploy target' >&2
  exit 1
}
if [[ -n ${X86_PRIVATE_IP:-} ]]; then
  printf -v quoted_key '%q' "${arm_key}"
  x86 "grep -qxF ${quoted_key} /root/.ssh/authorized_keys || printf '\\n%s\\n' ${quoted_key} >> /root/.ssh/authorized_keys"
  arm "ssh -o BatchMode=yes -o ConnectTimeout=10 root@${X86_PRIVATE_IP} true"
fi

printf -v remote_env '%q ' \
  DPUSIMAAS_REPO="${DPUSIMAAS_REPO}" DPUSIMAAS_REF="${DPUSIMAAS_REF}" \
  DPUSIM_REPO="${DPUSIM_REPO}" DPUSIM_REF="${DPUSIM_REF}" \
  X86_PRIVATE_IP="${X86_PRIVATE_IP:-}" VPC_CIDR="${VPC_CIDR}" PRIVATE_LAN_CIDR="${PRIVATE_LAN_CIDR}"

# Nested SSH and make must not read from the script's stdin.
payload=$(mktemp)
cat > "$payload" <<'REMOTE'
set -euo pipefail
echo "== Build tools"
dnf -q -y install git make gcc golang jq tar patch
if [ ! -x /root/.cargo/bin/cargo ]; then
  curl -sSf https://sh.rustup.rs | sh -s -- -y -q --profile default
fi
export PATH=/root/.cargo/bin:$PATH
# The pinned simulator Makefile builds both binaries locally on Arm even
# when deploy does not need to ship the x86 binary to a second hypervisor.
rustup -q target add aarch64-unknown-linux-musl x86_64-unknown-linux-musl
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld
export GOTOOLCHAIN=auto

echo "== Sources"
rm -rf /root/src && mkdir -p /root/src && cd /root/src
git clone -q --depth 1 -b "$DPUSIMAAS_REF" "$DPUSIMAAS_REPO" dpusimaas
git clone -q --depth 1 -b "$DPUSIM_REF" "$DPUSIM_REPO" dpusim-src
git -C dpusimaas log -1 --format='dpusimaas %h %s'
git -C dpusim-src log -1 --format='dpusim %h %s'

printf '%s\n' \
  "HOST=root@127.0.0.1" \
  "X86_HV=${X86_PRIVATE_IP:+root@$X86_PRIVATE_IP}" \
  "X86_HV_ADDR=$X86_PRIVATE_IP" \
  "PREFIX=/opt/dpusimaas" \
  "MAX_DPUS=1" \
  "MAX_HOSTS=1" \
  "LAN_MODE=private" \
  "PRIVATE_LAN_CIDR=$PRIVATE_LAN_CIDR" \
  "PRIVATE_LAN_NO_NAT=$VPC_CIDR" \
  "URL=http://127.0.0.1" \
  "BUILD_QEMU=1" > /root/dpusimaas.env
cat /root/dpusimaas.env

cd /root/src/dpusimaas
make_dpusimaas() { make CONFIG=/root/dpusimaas.env DPUSIM_SRC=/root/src/dpusim-src/sim/dpusim "$@"; }
echo "== make prepare-arm"
make_dpusimaas prepare-arm
if [[ -n $X86_PRIVATE_IP ]]; then
  echo '== make prepare-x86 (builds the patched QEMU)'
  make_dpusimaas prepare-x86
fi
echo '== make private-lan'
make_dpusimaas private-lan
if [[ -n $X86_PRIVATE_IP ]]; then
  # Keep lease IPs visible to cluster nodes, but SNAT namespace-to-libvirt SSH on AWS.
  nft insert rule ip dpusimaas postrouting ip saddr "$PRIVATE_LAN_CIDR" ip daddr "$X86_PRIVATE_IP" tcp dport 22 counter masquerade
fi
echo "== make deploy"
make_dpusimaas deploy
echo "== make smoke"
if make_dpusimaas smoke; then
  echo 'Simulator smoke passed'
else
  rc=$?
  journalctl -u dpusimaas.service --since '-10min' -n 120 --no-pager >&2 || true
  exit "$rc"
fi
REMOTE
remote_payload=$(arm 'mktemp /tmp/dpf-sim-deploy.XXXXXX')
[[ $remote_payload =~ ^/tmp/dpf-sim-deploy\.[A-Za-z0-9]+$ ]]
arm "cat > '$remote_payload'" < "$payload"
deploy_rc=0
arm "${remote_env} bash '$remote_payload'" </dev/null 2>&1 | tee "${ARTIFACT_DIR}/dpusimaas-deploy.log" || deploy_rc=$?
arm "rm -f -- '$remote_payload'" </dev/null || true
(( deploy_rc == 0 )) || exit "$deploy_rc"

gateway="${PRIVATE_LAN_CIDR%.0/24}.1"
echo "DPUSIMAAS_URL=http://${gateway}" >> "${SHARED_DIR}/dpf-sim-hypervisors.env"
arm curl -sf localhost/v1/info
