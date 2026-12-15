#!/bin/bash
set -euo pipefail

echo "************ openshift image based network configuration gather commands ************"

remote_workdir=$(cat ${SHARED_DIR}/remote_workdir)
instance_ip=$(cat ${SHARED_DIR}/public_address)
host=$(cat ${SHARED_DIR}/ssh_user)
ssh_host_ip="$host@$instance_ip"
remote_artifacts_dir="${remote_workdir}/ib-orchestrate-vm/ipc-workdir/artifacts"

SSHOPTS=(-o 'ConnectTimeout=5'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")

# The script runs on the hypervisor. Its inputs are written as a quoted header,
# so the body below is plain bash with no escaping.
{
  echo '#!/bin/bash'
  printf '%s=%q\n' \
    workdir "${remote_workdir}/ib-orchestrate-vm" \
    vm_name "${IBI_VM_NAME}" \
    cluster_name "${IPC_CLUSTER_NAME}" \
    original_ip "${IBI_VM_IP}" \
    target_ip "${IPC_IPV4_ADDRESS}" \
    original_gateway_cidr "${IPC_ORIGINAL_IPV4_GATEWAY_CIDR}"
  cat <<'EOF'
set -euo pipefail

artifacts=ipc-workdir/artifacts

# The libvirt bridge the VM is attached to, or nothing if it can't be found.
vm_bridge() {
  local vnet
  vnet=$(sudo virsh domiflist "${vm_name}" | awk '$1 ~ /^vnet/ {print $1; exit}' || true)
  if [[ -n "${vnet}" && -e "/sys/class/net/${vnet}/master" ]]; then
    basename "$(readlink "/sys/class/net/${vnet}/master")"
  fi
}

# The VM as seen from the hypervisor, without logging into it: ARP and bridge
# tables and a console screenshot. Works even when the VM is unreachable.
gather_vm_from_hypervisor() {
  local bridge=$1 dir="${artifacts}/vm"
  mkdir -p "${dir}"
  # shellcheck disable=SC2024 # the output file is meant to be owned by this user
  sudo virsh domifaddr "${vm_name}" --source arp > "${dir}/domifaddr-arp.txt" 2>&1 || true
  ip neigh show > "${dir}/host-neigh.txt" 2>&1 || true
  if [[ -n "${bridge}" ]]; then
    bridge fdb show br "${bridge}" > "${dir}/bridge-fdb.txt" 2>&1 || true
  fi
  sudo virsh screenshot "${vm_name}" "${dir}/console.ppm" > /dev/null 2>&1 || true
  sudo chown -R "$(id -u):$(id -g)" "${dir}" || true
}

# IPC recreates the libvirt network on the new subnet, leaving the host with no
# route to the node's original IP. Re-add the original gateway address so a
# node that never moved (or rolled back) is still reachable.
restore_route_to_original_ip() {
  local bridge=$1
  if [[ -n "${original_gateway_cidr}" && -n "${bridge}" ]]; then
    sudo ip addr add "${original_gateway_cidr}" dev "${bridge}" || true
  fi
}

# ib-orchestrate-vm's own gather. It only tries the IPs it is given (plus the
# seed VM's) for SSH, so pass both of the node's.
run_ipc_gather() {
  make ipc-gather \
    IPC_CLUSTER_NAME="${cluster_name}" \
    IBI_VM_NAME="${vm_name}" \
    IBI_VM_IP="${original_ip}" \
    IPC_IPV4_ADDRESS="${target_ip}"
}

node_ssh() {
  local ip=$1
  shift
  ssh -o ConnectTimeout=5 -o IdentityFile=./bip-orchestrate-vm/ssh-key/key \
    -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o LogLevel=ERROR \
    "core@${ip}" "$@"
}

# The first of the node's IPs that answers SSH, or nothing.
reachable_node_ip() {
  local ip
  for ip in ${target_ip} ${original_ip}; do
    if node_ssh "${ip}" true; then
      echo "${ip}"
      return
    fi
  done
}

# What ipc-gather doesn't collect: the full journal, network, ostree and /boot
# state, and the lifecycle-agent container logs.
gather_node() {
  local ip=$1 dir="${artifacts}/node-ssh" file
  local -A commands=(
    [boots.txt]='sudo journalctl --list-boots --no-pager'
    [journal-current-boot.log]='sudo journalctl -b --no-pager'
    [journal-previous-boot.log]='sudo journalctl -b -1 --no-pager'
    [network.txt]='ip addr; ip route; sudo nmcli -f all con show --active'
    [ostree.txt]='sudo ostree admin status; sudo rpm-ostree status'
    [boot.txt]='df -B1 /boot; sudo ls -la /boot /boot/ostree /boot/loader/entries; sudo du -ab /boot | sort -n | tail -60'
    [crictl-ps.txt]='sudo crictl ps -a'
    [lca-containers.log]='for c in $(sudo crictl ps -a -q --label io.kubernetes.pod.namespace=openshift-lifecycle-agent); do echo "=== $c"; sudo crictl logs "$c" 2>&1; done'
  )
  mkdir -p "${dir}"
  echo "${ip}" > "${dir}/reached-ip.txt"
  for file in "${!commands[@]}"; do
    node_ssh "${ip}" "${commands[${file}]}" > "${dir}/${file}" 2>&1 || true
  done
}

main() {
  local bridge ip
  cd "${workdir}"

  bridge=$(vm_bridge)
  gather_vm_from_hypervisor "${bridge}"
  restore_route_to_original_ip "${bridge}"

  run_ipc_gather

  ip=$(reachable_node_ip)
  if [[ -n "${ip}" ]]; then
    gather_node "${ip}"
  else
    echo "Node is not reachable over SSH on ${target_ip} or ${original_ip}"
  fi
}

main
EOF
} > ${SHARED_DIR}/gather_network_configuration.sh

chmod +x ${SHARED_DIR}/gather_network_configuration.sh

echo "Transfering gather network configuration script..."
scp "${SSHOPTS[@]}" ${SHARED_DIR}/gather_network_configuration.sh $ssh_host_ip:$remote_workdir

echo "Gather network configuration..."
ssh "${SSHOPTS[@]}" $ssh_host_ip "${remote_workdir}/gather_network_configuration.sh"

echo "Pulling ipc-gather artifacts from remote host..."
if ssh "${SSHOPTS[@]}" "$ssh_host_ip" "test -d '${remote_artifacts_dir}'"; then
  mkdir -p "${ARTIFACT_DIR}"
  scp -r "${SSHOPTS[@]}" "${ssh_host_ip}:${remote_artifacts_dir}" "${ARTIFACT_DIR}/ipc-workdir-artifacts"
else
  echo "No remote artifacts directory found at '${remote_artifacts_dir}', skipping artifact download."
fi