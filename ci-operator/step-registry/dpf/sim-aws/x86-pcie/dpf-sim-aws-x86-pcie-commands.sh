#!/bin/bash
set -euo pipefail
umask 077
# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-ssh-user.sh"
# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-hypervisors.env"
[[ $ARM_PUBLIC_IP =~ ^[0-9.]+$ && $X86_PUBLIC_IP =~ ^[0-9.]+$ &&
   $ARM_PRIVATE_IP =~ ^[0-9.]+$ && $X86_PRIVATE_IP =~ ^[0-9.]+$ ]]
x86_source=${DPF_PCIE_X86_SSH_SOURCE:-$X86_PRIVATE_IP}
[[ $x86_source =~ ^[0-9.]+$ ]]
key=$(dpf_sim_ssh_key)
stage=$(mktemp -d)
remote='' marker=''
known=${SHARED_DIR}/dpf-sim-known-hosts
opts=(-i "$key" -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$known" -o BatchMode=yes -o ConnectTimeout=12)
# Caller arguments are either fixed commands or explicitly validated literals.
# shellcheck disable=SC2029
arm() { ssh "${opts[@]}" "root@$ARM_PUBLIC_IP" "$@"; }
# shellcheck disable=SC2029
x86() { ssh "${opts[@]}" "root@$X86_PUBLIC_IP" "$@"; }
cleanup() {
  local rc=$?
  if [[ $marker =~ ^dpf-pcie-[A-Za-z0-9]+$ ]]; then
    timeout 20 ssh "${opts[@]}" "root@$ARM_PUBLIC_IP" "sed -i '/ ${marker}\$/d' /root/.ssh/authorized_keys" || rc=1
  fi
  if [[ $remote =~ ^/tmp/dpf-pcie\.[A-Za-z0-9]+$ ]]; then
    timeout 20 ssh "${opts[@]}" "root@$X86_PUBLIC_IP" "rm -rf -- '$remote'" || rc=1
  fi
  rm -rf -- "$stage"
  rm -f -- "$key"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
serials=$(jq -er 'select(length==2) | .[] | .serial | select(test("^[A-Za-z0-9-]+$")) | ascii_downcase' "${SHARED_DIR}/dpf-sim-leases.json")
mapfile -t inventory <<< "$serials"
[[ ${#inventory[@]} == 2 && ${inventory[0]} != "${inventory[1]}" ]]
nodes=$(arm 'oc --request-timeout=15s --kubeconfig=/root/dpf-installer-run/secrets/kubeconfig -n dpf-operator-system get dpus -o json' |
  jq -er --arg a "dpu-node-${inventory[0]}" --arg b "dpu-node-${inventory[1]}" '
    [.items[] | select(any(.status.conditions[]?; .type=="Ready" and .status=="True"))] as $ready |
    [$a,$b][] as $node | [$ready[] | select(.spec.dpuNodeName==$node) | .metadata.name |
    select(test("^dpu-node-[a-z0-9-]+$"))] | select(length==1) | .[0]')
mapfile -t endpoints <<< "$nodes"
[[ ${#endpoints[@]} == 2 && ${endpoints[0]} != "${endpoints[1]}" ]]
pin=9d2702d03d028505011eb60ef74f4fc84c17961a
for probe in run-manual-hbn-pcie.sh check-zero-trust-host-driver.sh hbn-pcie-wire.py; do
  curl --disable --fail --silent --show-error --proto '=https' --max-time 30 \
    "https://raw.githubusercontent.com/omertuc/dpusimaas/${pin}/deploy/hbn-ci/${probe}" -o "$stage/$probe"
  chmod 0755 "$stage/$probe"
done
# The guest harness reaches the Arm SSH service on its VPC address, using
# the same host keys pinned when the CI provision step first connected.
printf 'ARM_PUBLIC_IP=%s\n' "$ARM_PRIVATE_IP" > "$stage/dpf-sim-hypervisors.env"
ssh-keygen -F "$ARM_PUBLIC_IP" -f "$known" |
  awk -v addr="$ARM_PRIVATE_IP" '$1 !~ /^#/ { print addr, $2, $3 }' > "$stage/diagnostic-known-hosts"
[[ -s $stage/diagnostic-known-hosts ]]
remote=$(x86 'umask 077; mktemp -d /tmp/dpf-pcie.XXXXXX')
[[ $remote =~ ^/tmp/dpf-pcie\.[A-Za-z0-9]+$ ]]
scp -q "${opts[@]}" "$stage/"* "root@$X86_PUBLIC_IP:$remote/"
marker=dpf-pcie-${remote##*.}
# The x86 worker uses a disposable, source-restricted key, not the CI deploy key.
public=$(x86 "ssh-keygen -qt ed25519 -N '' -C '$marker' -f '$remote/dpf-sim-ssh-key' && cat '$remote/dpf-sim-ssh-key.pub'")
[[ $public =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+\ $marker$ ]]
# shellcheck disable=SC2016
printf 'from="%s",restrict,port-forwarding %s\n' "$x86_source" "$public" |
  arm 'umask 077; IFS= read -r key; printf "\n%s\n" "$key" >> /root/.ssh/authorized_keys'
x86 "bash -s -- '$remote' '${endpoints[0]}' '${endpoints[1]}'" <<'REMOTE'
set -euo pipefail
[[ $(uname -m) == x86_64 && -c /dev/kvm ]]
w=$1; shift
k=$(uname -r)
dnf -q -y install cpio iproute curl kmod seabios-bin
if ! modinfo -k "$k" igb >/dev/null 2>&1; then
  dnf -q -y install "kernel-modules-$k" "kernel-modules-extra-$k"
fi
modinfo -k "$k" igb >/dev/null
for bios in /usr/share/seabios/bios-256k.bin /usr/share/seabios/bios.bin /usr/share/qemu-kvm/bios-256k.bin; do
  if [[ -r $bios ]]; then export QEMU_PC_BIOS="$bios"; break; fi
done
: "${QEMU_PC_BIOS:?No x86 SeaBIOS firmware found}"
exec "$w/run-manual-hbn-pcie.sh" "$w" /usr/libexec/qemu-kvm-bf3sim "$k" "$@"
REMOTE
