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

cat <<EOF > ${SHARED_DIR}/gather_network_configuration.sh
#!/bin/bash
set -xeuo pipefail

cd ${remote_workdir}/ib-orchestrate-vm

make ipc-gather \
  IPC_CLUSTER_NAME=${IPC_CLUSTER_NAME} \
  IBI_VM_NAME=${IBI_VM_NAME}

# When the IP change does not complete, the node can still be on its old address.
# "make ipc" has already moved the host bridge to the new subnet, so the node cannot
# be reached and ipc-gather collects nothing from it. Put the old gateway address
# back on the bridge and collect over SSH with the node's own kubeconfig.
if ! oc --kubeconfig ibi-iso-work-dir/auth/kubeconfig --request-timeout=10s get nodes >/dev/null 2>&1; then
  out=ipc-workdir/artifacts/node-old-address
  mkdir -p "\${out}"
  node_ssh=(ssh -o IdentityFile=./bip-orchestrate-vm/ssh-key/key -o UserKnownHostsFile=/dev/null
    -o StrictHostKeyChecking=no -o ConnectTimeout=10 -o LogLevel=ERROR core@${IPC_OLD_IPV4_ADDRESS})
  node_oc="sudo oc --kubeconfig /etc/kubernetes/static-pod-resources/kube-apiserver-certs/secrets/node-kubeconfigs/localhost.kubeconfig --request-timeout=20s"
  collect() { "\${node_ssh[@]}" "\$2" > "\${out}/\$1" 2>&1 || true; }

  sudo ip addr add ${IPC_OLD_IPV4_GATEWAY} dev ${IPC_BRIDGE_NAME} 2>/dev/null || true
  if "\${node_ssh[@]}" true; then
    echo "The node answers on its old address ${IPC_OLD_IPV4_ADDRESS}, collecting from it"
    collect network.txt 'ip -d addr; ip route; ip -6 route; nmcli con show --active; sudo ovs-vsctl --timeout=10 show'
    collect ostree.txt 'sudo rpm-ostree status; sudo ostree admin status'
    collect disk.txt 'df -h; df -i; lsblk -f; sudo sh -c "ls -la /boot /boot/loader/entries; du -sh /boot/ostree/* /boot/efi"'
    collect lca-units.log 'sudo journalctl --no-pager -u lca-ipconfig-pre-pivot -u ip-configuration -u lca-init-monitor -u lca-ipconfig-rollback'
    collect network-units.log 'sudo journalctl --no-pager -b -u NetworkManager -u ovs-configuration -u nodeip-configuration'
    collect kubelet-tail.log 'sudo journalctl --no-pager -b -u kubelet -n 5000'
    collect lca-workspace.txt 'sudo ls -la /var/lib/lca/workspace; sudo cat /var/lib/lca/workspace/nmstate.yaml'
    collect ip-config.yaml "\${node_oc} get ipconfigs.lca.openshift.io ipconfig -o yaml"
    collect cluster-operators.txt "\${node_oc} get clusteroperators,machineconfigpools,nodes,clusterversion"
    collect cluster-operators.yaml "\${node_oc} get clusteroperators -o yaml"
    collect csv.txt "\${node_oc} get clusterserviceversions -A"
    collect csr.txt "\${node_oc} get certificatesigningrequests"
    collect lifecycle-agent.log "\${node_oc} logs -n openshift-lifecycle-agent deployment/lifecycle-agent-controller-manager --all-containers=true --tail=-1"
  else
    echo "The node does not answer on its old address ${IPC_OLD_IPV4_ADDRESS} either" | tee "\${out}/unreachable.txt"
  fi
fi

EOF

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