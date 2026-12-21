#!/bin/bash
set -euo pipefail
if [[ ! -s "${SHARED_DIR}/sno_run_id" ]]; then
  echo 'No SNO installation completed; there are no test artifacts to collect.'
  exit 0
fi
cd /eco-ci-cd
ansible_tmp=$(mktemp -d /tmp/sno-ansible.XXXXXXXX)
export ANSIBLE_HOME="$ansible_tmp" ANSIBLE_LOCAL_TEMP="$ansible_tmp" ANSIBLE_REMOTE_TEMP=/tmp ANSIBLE_SSH_CONTROL_PATH_DIR="$ansible_tmp/cp"
test -s /var/sno-ssh/known_hosts
ansible-playbook -i localhost, -c local playbooks/cnf/assemble-prow-sno-inventory.yaml
inventory=./inventories/ocp-deployment/build-inventory.py
SNO_RUN_ID=$(cat "${SHARED_DIR}/sno_run_id")
[[ "${BUILD_ID}" =~ ^[1-9][0-9]*$ && "${SNO_RUN_ID}" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]
ansible-playbook -i "$inventory" playbooks/cnf/collect-prow-sno-reports.yaml \
  -e "sno_metrics_workdir=/home/telcov10n/project/sno-network-metrics-prow/${BUILD_ID}-${SNO_RUN_ID}" \
  -e "cnf_test_dir=/home/telcov10n/project/sno-cnf-tests-prow/${BUILD_ID}-${SNO_RUN_ID}" \
  -e "sno_artifact_dir=${ARTIFACT_DIR}"
