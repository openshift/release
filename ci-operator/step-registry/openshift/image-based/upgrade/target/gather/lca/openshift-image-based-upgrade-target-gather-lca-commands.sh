#!/bin/bash
set -euo pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

remote_workdir=$(cat ${SHARED_DIR}/remote_workdir)
instance_ip=$(cat ${SHARED_DIR}/public_address)
host=$(cat ${SHARED_DIR}/ssh_user)
ssh_host_ip="$host@$instance_ip"
TARGET_VM_NAME=$(cat ${SHARED_DIR}/target_vm_name)
target_kubeconfig=${remote_workdir}/ib-orchestrate-vm/bip-orchestrate-vm/workdir-${TARGET_VM_NAME}/auth/kubeconfig

SSHOPTS=(-o 'ConnectTimeout=5'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")

cat <<EOF > ${SHARED_DIR}/gather_target_lca.sh
#!/bin/bash
set -xeuo pipefail

# Setup directories for data
cd ${remote_workdir}
gather_dir=./must-gather-lca-${TARGET_VM_NAME}

export KUBECONFIG=${target_kubeconfig}

# Inspect the namespace
oc adm must-gather --image=${LCA_PULL_REF} --dest-dir=\$gather_dir

# The LCA must-gather copies the node's whole /etc, private keys included. The leak filter on the
# CI bucket then replaces the archive with a placeholder and nothing in it can be read.
# Keep the list of files and drop the copy.
sudo find \$gather_dir -type d -name host-etc -prune | while read -r etc_copy; do
  sudo find "\${etc_copy}" -type f | sudo tee "\${etc_copy}-files.txt" > /dev/null
  sudo rm -rf "\${etc_copy}"
done

echo "compressing must gather contents..."
sudo tar cvaf must-gather-lca-${TARGET_VM_NAME}.tar.gz \$gather_dir
EOF

chmod +x ${SHARED_DIR}/gather_target_lca.sh

echo "Transfering gather LCA script..."
scp "${SSHOPTS[@]}" ${SHARED_DIR}/gather_target_lca.sh $ssh_host_ip:$remote_workdir

echo "Gather target LCA..."
ssh "${SSHOPTS[@]}" $ssh_host_ip "${remote_workdir}/gather_target_lca.sh"

echo "Pulling must gather data from the host..."
scp "${SSHOPTS[@]}" $ssh_host_ip:$remote_workdir/must-gather-lca-${TARGET_VM_NAME}.tar.gz ${ARTIFACT_DIR}

# The leak filter on the CI bucket replaces a whole file when anything in it matches a secret
# pattern. Unpack the archive so that a match costs one file instead of the whole must-gather.
tar -xzf "${ARTIFACT_DIR}/must-gather-lca-${TARGET_VM_NAME}.tar.gz" -C "${ARTIFACT_DIR}"
chmod -R u+rwX,go+rX "${ARTIFACT_DIR}/must-gather-lca-${TARGET_VM_NAME}"
rm -f "${ARTIFACT_DIR}/must-gather-lca-${TARGET_VM_NAME}.tar.gz"
