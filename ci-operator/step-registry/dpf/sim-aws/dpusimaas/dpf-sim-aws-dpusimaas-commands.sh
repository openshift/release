#!/bin/bash
set -euo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-ssh-user.sh"

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-hypervisors.env"
ssh_key=$(dpf_sim_ssh_key)
SSH_OPTS=(-i "$ssh_key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=10 -o BatchMode=yes)
arm() { ssh "${SSH_OPTS[@]}" "root@${ARM_PUBLIC_IP}" "$@"; }
x86() { ssh "${SSH_OPTS[@]}" "root@${X86_PUBLIC_IP}" "$@"; }

echo 'Setting up simulator deploy SSH access'
arm_key=$(arm 'set -e
  [ -f /root/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -f /root/.ssh/id_ed25519
  key=$(cat /root/.ssh/id_ed25519.pub)
  grep -qxF "$key" /root/.ssh/authorized_keys ||
    printf "\n%s\n" "$key" >> /root/.ssh/authorized_keys
  printf "Host *\n    StrictHostKeyChecking accept-new\n" > /root/.ssh/config
  chmod 600 /root/.ssh/config
  cat /root/.ssh/id_ed25519.pub')
# Exercise the exact SSH hops the deploy scripts use before building anything.
arm 'ssh -o BatchMode=yes -o ConnectTimeout=10 root@127.0.0.1 true'
if [[ -n ${X86_PRIVATE_IP:-} ]]; then
  printf -v quoted_key '%q' "${arm_key}"
  x86 "grep -qxF ${quoted_key} /root/.ssh/authorized_keys || printf '\\n%s\\n' ${quoted_key} >> /root/.ssh/authorized_keys"
  arm "ssh -o BatchMode=yes -o ConnectTimeout=10 root@${X86_PRIVATE_IP} true"
fi

printf -v remote_env '%q ' \
  DPUSIMAAS_REPO="${DPUSIMAAS_REPO}" DPUSIMAAS_REF="${DPUSIMAAS_REF}" \
  DPUSIM_REPO="${DPUSIM_REPO}" DPUSIM_REF="${DPUSIM_REF}" \
  X86_PRIVATE_IP="${X86_PRIVATE_IP:-}" VPC_CIDR="${VPC_CIDR}" PRIVATE_LAN_CIDR="${PRIVATE_LAN_CIDR}" \
  OFCIR_SNO_API_IP="${OFCIR_SNO_API_IP:-}" \
  DPF_SIM_STRICT_BFB_REGISTRY="${DPF_SIM_STRICT_BFB_REGISTRY:-false}" \
  DPF_SIM_DPU_MEMORY_MIB="${DPF_SIM_DPU_MEMORY_MIB:-}" \
  DPF_SIM_DPU_COUNT="${DPF_SIM_DPU_COUNT:-1}" \
  DPF_DEPLOYMENT_MODE="${DPF_DEPLOYMENT_MODE:-host-trusted}"

# Nested SSH and make must not read from the script's stdin.
payload=$(mktemp)
trap 'rm -f -- "$payload"' EXIT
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

[[ $DPF_SIM_DPU_COUNT == 1 || ( $DPF_SIM_DPU_COUNT == 2 && $DPF_DEPLOYMENT_MODE == zero-trust ) ]]
printf '%s\n' \
  "HOST=root@127.0.0.1" \
  "X86_HV=${X86_PRIVATE_IP:+root@$X86_PRIVATE_IP}" \
  "X86_HV_ADDR=$X86_PRIVATE_IP" \
  "PREFIX=/opt/dpusimaas" \
  "MAX_DPUS=$DPF_SIM_DPU_COUNT" \
  "MAX_HOSTS=1" \
  "LAN_MODE=private" \
  "PRIVATE_LAN_CIDR=$PRIVATE_LAN_CIDR" \
  "PRIVATE_LAN_NO_NAT=$VPC_CIDR" \
  "URL=http://127.0.0.1" \
  "BUILD_QEMU=$([[ -n $OFCIR_SNO_API_IP ]] && echo 0 || echo 1)" > /root/dpusimaas.env
cat /root/dpusimaas.env

cd /root/src/dpusimaas
make_dpusimaas() { make CONFIG=/root/dpusimaas.env DPUSIM_SRC=/root/src/dpusim-src/sim/dpusim "$@"; }
echo "== make prepare-arm"
make_dpusimaas prepare-arm
if [[ -n $X86_PRIVATE_IP ]]; then
  echo '== make prepare-x86'
  make_dpusimaas prepare-x86
fi
echo '== make private-lan'
make_dpusimaas private-lan
if [[ -n $OFCIR_SNO_API_IP ]]; then
  # The x86 member sits on both the simulator LAN and the SNO VM network.
  # Route only the API VM's /32; leave the hosts' underlay routes unchanged.
  [[ -n $X86_PRIVATE_IP && $OFCIR_SNO_API_IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
  lan_base=${PRIVATE_LAN_CIDR%.0/24}
  [[ $lan_base != "$PRIVATE_LAN_CIDR" ]]
  printf -v api_probe '%q ' timeout 8 bash -c 'exec 3<>"/dev/tcp/$1/6443"' -- "$OFCIR_SNO_API_IP"
  ssh -o BatchMode=yes -o ConnectTimeout=8 "root@$X86_PRIVATE_IP" "$api_probe" ||
    { echo 'OFCIR SNO: x86 host cannot reach its management VM API.' >&2; exit 1; }
  ssh -o BatchMode=yes -o ConnectTimeout=8 "root@$X86_PRIVATE_IP" 'test "$(sysctl -n net.ipv4.ip_forward)" = 1' ||
    { echo 'OFCIR SNO: IPv4 forwarding is disabled on the x86 host.' >&2; exit 1; }
  ip route replace "$OFCIR_SNO_API_IP/32" via "$lan_base.2" dev mgmt-br src "$lan_base.1"
  timeout 8 bash -c 'exec 3<>"/dev/tcp/$1/6443"' -- "$OFCIR_SNO_API_IP" ||
    { echo 'OFCIR SNO: simulator gateway cannot reach the management VM API via the x86 overlay member.' >&2; exit 1; }
  echo 'OFCIR SNO: simulator gateway reached the management VM API via the x86 overlay member.'
  # Still require the patched emulator before deploy; on stock SNO, check
  # the independent network prerequisite before starting the long build.
  echo '== make qemu (required patched x86 emulator)'
  make_dpusimaas qemu "X86_HV=root@$X86_PRIVATE_IP"
fi
if [[ -n $X86_PRIVATE_IP ]]; then
  # Keep lease IPs visible to cluster nodes, but SNAT namespace-to-libvirt SSH on AWS.
  nft insert rule ip dpusimaas postrouting ip saddr "$PRIVATE_LAN_CIDR" ip daddr "$X86_PRIVATE_IP" tcp dport 22 counter masquerade
fi
if [[ $DPF_SIM_STRICT_BFB_REGISTRY == true ]]; then
  install -d /etc/systemd/system/dpusimaas.service.d
  cat > /etc/systemd/system/dpusimaas.service.d/bfb-registry.conf <<'SYSTEMD'
[Service]
Environment=DPUSIMAAS_BFB_REGISTRY_ORIGIN=bfb-registry:30806
Environment=DPUSIMAAS_BFB_REGISTRY_CA_FILE=/etc/dpusimaas/bfb-registry-ca.pem
SYSTEMD
  systemctl daemon-reload
fi
echo "== make deploy"
if [[ -n $DPF_SIM_DPU_MEMORY_MIB ]]; then
  [[ $DPF_SIM_DPU_MEMORY_MIB =~ ^[1-9][0-9]{3,5}$ ]]
  # Set the guest size before daemon start; never resize an active CI lease.
  unit=deploy/dpusimaas.service
  [[ $(grep -c '^ExecStart=.*@LAN_ARGS@$' "$unit") == 1 ]]
  sed -i "/^ExecStart=/s/\$/ --vm-memory $DPF_SIM_DPU_MEMORY_MIB/" "$unit"
fi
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
