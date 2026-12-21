#!/bin/bash
set -euo pipefail
cd /eco-ci-cd
ansible_tmp=$(mktemp -d /tmp/sno-ansible.XXXXXXXX)
export ANSIBLE_HOME="$ansible_tmp" ANSIBLE_LOCAL_TEMP="$ansible_tmp" ANSIBLE_REMOTE_TEMP=/tmp ANSIBLE_SSH_CONTROL_PATH_DIR="$ansible_tmp/cp"
test -s /var/sno-ssh/known_hosts
ansible-playbook -i localhost, -c local playbooks/cnf/assemble-prow-sno-inventory.yaml
inventory=./inventories/ocp-deployment/build-inventory.py
ansible-playbook -i "$inventory" playbooks/cnf/configure-cnf-tests-sno.yaml \
  -e kubeconfig=/home/telcov10n/project/generated/kni-qe-136/auth/kubeconfig \
  -e cnf_node_name=master0 -e cnf_nodes_role=workercnf \
  -e sctp_machine_config_role=master
