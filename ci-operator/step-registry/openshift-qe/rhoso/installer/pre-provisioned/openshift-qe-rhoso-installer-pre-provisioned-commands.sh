#!/bin/bash
set -o errexit
set -o nounset
set -o pipefail
set -x

SSH_ARGS="-i ${CLUSTER_PROFILE_DIR}/jh_priv_ssh_key -oStrictHostKeyChecking=no -oUserKnownHostsFile=/dev/null"
jumphost=$(cat ${CLUSTER_PROFILE_DIR}/address)
bastion=$(cat ${CLUSTER_PROFILE_DIR}/bastion 2>/dev/null || cat ${SHARED_DIR}/bastion)

lab=$(cat ${CLUSTER_PROFILE_DIR}/lab)
lab_cloud=$(cat ${CLUSTER_PROFILE_DIR}/lab_cloud 2>/dev/null || cat ${SHARED_DIR}/lab_cloud)
compute_count=$(cat ${CLUSTER_PROFILE_DIR}/config | jq ".compute_count")
ctlplane_start_ip=$(cat ${CLUSTER_PROFILE_DIR}/ctlplane_start_ip)
kubeconfig=$(cat ${CLUSTER_PROFILE_DIR}/kubeconfig)
username=$(cat ${CLUSTER_PROFILE_DIR}/username)
password=$(cat ${CLUSTER_PROFILE_DIR}/login)
ssh_key_file=$(cat ${CLUSTER_PROFILE_DIR}/ssh_key_path)
ssh_key_dir=$(dirname "${ssh_key_file}")
nova_migration_key=$(cat ${CLUSTER_PROFILE_DIR}/nova_migration_key)
amphora_container_image=$(cat ${CLUSTER_PROFILE_DIR}/amphora_container_image)

ceph_backend=$(cat ${CLUSTER_PROFILE_DIR}/ceph_backend)
ceph_admin_node=$(cat ${CLUSTER_PROFILE_DIR}/ceph_admin_node)

# Load QUADS SSO token for authenticated inventory download (QUADS 3+)
set +x
QUADS_SSO_TOKEN=$(cat ${CLUSTER_PROFILE_DIR}/quads_sso_token_${lab} 2>/dev/null || echo "")
set -x

QUADS_HOST=$(cat ${CLUSTER_PROFILE_DIR}/quads_instance_${lab} 2>/dev/null || echo "")

bootstrap_jumphost_cmds=""
bootstrap_bastion_cmds=""
if [[ -f "${SHARED_DIR}/assignment_id" ]]; then
  echo "Self-sched assignment: copying jumphost SSH keys to bastion at ${ssh_key_file}"
  bootstrap_jumphost_cmds="
ssh -oStrictHostKeyChecking=no -oUserKnownHostsFile=/dev/null root@${bastion} 'mkdir -p ${ssh_key_dir}'
scp -q -oStrictHostKeyChecking=no -oUserKnownHostsFile=/dev/null ~/.ssh/id_rsa root@${bastion}:${ssh_key_file}
scp -q -oStrictHostKeyChecking=no -oUserKnownHostsFile=/dev/null ~/.ssh/id_rsa.pub root@${bastion}:${ssh_key_file}.pub
"
  bootstrap_bastion_cmds="
  chmod 600 ${ssh_key_file}
  chmod 644 ${ssh_key_file}.pub
"
fi

cat <<EOF >>/tmp/all.yml
---
lab: $lab
cloud: $lab_cloud
compute_count: $compute_count
dt_path: /tmp/RHOSO
ssh_username: $username
ssh_password: $password
ssh_key_file: $ssh_key_file
nova_migration_key: $nova_migration_key
ctlplane_start_ip: $ctlplane_start_ip
ceph_backend: $ceph_backend
ceph_admin_node: $ceph_admin_node
ceph_admin_user: root
ceph_admin_password: $password
ceph_config_local_path: /root/ceph-config
amphora_image_container_image: $amphora_container_image
telemetry: false
quads_api_token: $QUADS_SSO_TOKEN
quads_hosts:
  $lab: $QUADS_HOST
ocp_environment:
  KUBECONFIG: $kubeconfig
EOF

envsubst < /tmp/all.yml > /tmp/all-updated.yml

sed 's/quads_api_token:.*/quads_api_token: [REDACTED]/' /tmp/all-updated.yml

scp -q ${SSH_ARGS} /tmp/all-updated.yml root@${jumphost}:/tmp/rhoso_all.yml

cat > /tmp/deployment_script.sh <<EOF
#!/bin/bash
set -o errexit
set -o nounset
set -o pipefail
set -x
bastion="${bastion}"

scp -q -oStrictHostKeyChecking=no -oUserKnownHostsFile=/dev/null /tmp/rhoso_all.yml root@${bastion}:/tmp/rhoso_all.yml
${bootstrap_jumphost_cmds}
ssh -oStrictHostKeyChecking=no -oUserKnownHostsFile=/dev/null root@${bastion} "
  set -o errexit
  set -o pipefail
${bootstrap_bastion_cmds}
  echo 'Hostname: \$(hostname)'
  dnf install -y git ansible-core python3-pip
  pip3 install ansible
  rm -rf JetBrew
  git clone https://github.com/redhat-performance/JetBrew.git
  cd JetBrew/ansible
  cp /tmp/rhoso_all.yml group_vars/all.yml
  ansible-playbook -vvv main.yml 2>&1 | tee log
"
EOF

# Transfer and execute the script on jumphost
scp -q ${SSH_ARGS} /tmp/deployment_script.sh root@${jumphost}:/tmp/
ssh ${SSH_ARGS} root@${jumphost} 'bash /tmp/deployment_script.sh'
