#!/bin/bash
set -euo pipefail

if [[ -f "${SHARED_DIR}/skip.txt" ]]; then
  exit 0
fi
: "${CLUSTER_NAME:?Hub name is required}" "${TARGET_SPOKE_CLUSTER:?Target spoke name is required}"

cd /eco-ci-cd
mkdir -p inventories/cnf/{group_vars,host_vars}
cp "${SHARED_DIR}/all" inventories/cnf/group_vars/all.yaml
cp "${SHARED_DIR}/bastions" inventories/cnf/group_vars/bastions.yaml
cp "${SHARED_DIR}/bastion" inventories/cnf/host_vars/bastion.yaml

ansible-playbook playbooks/ran/spoke-cleanup.yml \
  -i inventories/cnf/switch-config.yaml \
  --limit bastion \
  -e "hub_kubeconfig=/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/kubeconfig" \
  -e "spoke_cluster=${TARGET_SPOKE_CLUSTER}"
