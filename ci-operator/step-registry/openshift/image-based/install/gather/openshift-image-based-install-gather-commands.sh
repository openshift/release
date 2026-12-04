#!/bin/bash
set -euo pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

remote_workdir=$(cat "${SHARED_DIR}/remote_workdir")
instance_ip=$(cat "${SHARED_DIR}/public_address")
host=$(cat "${SHARED_DIR}/ssh_user")
ssh_host_ip="$host@$instance_ip"

if [[ ! -f "${SHARED_DIR}/target_vm_name" ]]; then
  echo "The install step did not run, nothing to gather"
  exit 0
fi
TARGET_VM_NAME=$(cat "${SHARED_DIR}/target_vm_name")

# The image-based installer writes the kubeconfig of the installed cluster here.
target_kubeconfig=${remote_workdir}/ib-orchestrate-vm/ibi-iso-work-dir/auth/kubeconfig
gather_dir=must-gather-cluster-${TARGET_VM_NAME}

echo "Using Host $instance_ip"

SSHOPTS=(-o 'ConnectTimeout=5'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")

script_dir=$(mktemp -d)

cat <<EOF > "${script_dir}/gather_installed_cluster.sh"
#!/bin/bash
set -euo pipefail

cd ${remote_workdir}

if [[ ! -f ${target_kubeconfig} ]]; then
  echo "No kubeconfig at ${target_kubeconfig}, the install did not get that far. Nothing to gather."
  exit 0
fi

if ! oc --kubeconfig ${target_kubeconfig} --request-timeout=30s get clusterversion; then
  echo "The cluster API does not answer. Nothing to gather."
  exit 0
fi

# Download the MCO sanitizer binary from mirror
curl -sL "https://openshift-mirror-list.ci-systems.workers.dev/pub/ci/\$(arch)/mco-sanitize/mco-sanitize" > /tmp/mco-sanitize
chmod +x /tmp/mco-sanitize

oc --kubeconfig ${target_kubeconfig} adm must-gather --dest-dir=./${gather_dir}

# Sanitize MCO resources to remove sensitive information.
# If the sanitizer fails, fall back to manual redaction.
if ! /tmp/mco-sanitize --input="./${gather_dir}"; then
  find "./${gather_dir}" -type f -path '*/cluster-scoped-resources/machineconfiguration.openshift.io/*' -exec sh -c 'echo "REDACTED" > "\$1" && mv "\$1" "\$1.redacted"' _ {} \;
fi

tar caf ${gather_dir}.tar.gz ./${gather_dir}
EOF

chmod +x "${script_dir}/gather_installed_cluster.sh"

echo "Transferring gather script..."
scp "${SSHOPTS[@]}" "${script_dir}/gather_installed_cluster.sh" "${ssh_host_ip}:${remote_workdir}"

echo "Gathering the installed cluster..."
ssh "${SSHOPTS[@]}" "${ssh_host_ip}" "${remote_workdir}/gather_installed_cluster.sh"

if ssh "${SSHOPTS[@]}" "${ssh_host_ip}" "test -f ${remote_workdir}/${gather_dir}.tar.gz"; then
  echo "Pulling must gather data from the host..."
  scp "${SSHOPTS[@]}" "${ssh_host_ip}:${remote_workdir}/${gather_dir}.tar.gz" "${ARTIFACT_DIR}"
fi
