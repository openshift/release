#!/bin/bash
set -e
set -o pipefail
set -x

if [[ -f ${SHARED_DIR}/nrop-param-overrides.sh ]]; then
    source ${SHARED_DIR}/nrop-param-overrides.sh
fi

ECO_CI_CD_INVENTORY_PATH="/eco-ci-cd/inventories/ocp-deployment"

echo "Checking if the job should be skipped..."
if [ -f "${SHARED_DIR}/skip.txt" ]; then
  echo "Detected skip.txt file — skipping the job"
  exit 0
fi

echo "RUN_CONTAINER_TESTS=${RUN_CONTAINER_TESTS}"
if [[ "${RUN_CONTAINER_TESTS}" != "true" ]]; then
  echo "RUN_CONTAINER_TESTS is not true, skipping container e2e."
  exit 0
fi

echo "Copy inventory files"
mkdir -pv ${ECO_CI_CD_INVENTORY_PATH}/group_vars
mkdir -pv ${ECO_CI_CD_INVENTORY_PATH}/host_vars

for file in ${SHARED_DIR}/*; do 
    if [[ "$file" == *"group_vars_"* || "$file" == *"host_vars_"* ]]; then
        DEST_DIR=$( basename $file | cut -d'_' -f1,2 )
        DEST_FILE=$( basename $file | cut -d'_' -f3 )
        cp $file ${ECO_CI_CD_INVENTORY_PATH}/$DEST_DIR/$DEST_FILE
    fi
done

echo "Set CLUSTER_NAME env var"
if [[ -z ${NROP_CLUSTER_NAME_OVERRIDDEN:-} && -f ${SHARED_DIR}/cluster_name ]]; then
    CLUSTER_NAME=$(cat "${SHARED_DIR}/cluster_name")
fi

export CLUSTER_NAME=${CLUSTER_NAME}
echo CLUSTER_NAME=${CLUSTER_NAME}

if [[ -f "${SHARED_DIR}/disconnected" ]]; then
    DISCONNECTED=$(cat "${SHARED_DIR}/disconnected")
fi
DISCONNECTED=${DISCONNECTED:-}

export DISCONNECTED
echo DISCONNECTED=${DISCONNECTED}


EXTRA_VARS="kubeconfig=/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/kubeconfig"
EXTRA_VARS="${EXTRA_VARS} test_env=${TEST_ENV}"
EXTRA_VARS="${EXTRA_VARS} disconnected=${DISCONNECTED}"
EXTRA_VARS="${EXTRA_VARS} test_phase=${TEST_PHASE}"
EXTRA_VARS="${EXTRA_VARS} ginkgo_label='${GINKGO_LABEL}'"
EXTRA_VARS="${EXTRA_VARS} ginkgo_focus='${GINKGO_FOCUS}'"


cd /eco-ci-cd/
ansible-playbook -vv ./playbooks/compute/deploy_nrop_testing.yml -i ./inventories/ocp-deployment/build-inventory.py \
    --extra-vars "${EXTRA_VARS}"

echo "Set bastion ssh configuration"
grep ansible_ssh_private_key -A 100 "${ECO_CI_CD_INVENTORY_PATH}/group_vars/all" | sed 's/ansible_ssh_private_key: //g' | sed "s/'//g" > "/tmp/temp_ssh_key"

chmod 600 "/tmp/temp_ssh_key"
BASTION_IP=$(grep -oP '(?<=ansible_host: ).*' "${ECO_CI_CD_INVENTORY_PATH}/host_vars/bastion" | sed "s/'//g")
BASTION_USER=$(grep -oP '(?<=ansible_user: ).*' "${ECO_CI_CD_INVENTORY_PATH}/group_vars/all" | sed "s/'//g")


echo "Run compute NROP gotests via ssh tunnel"
# Keep going after a suite failure so schedrst and must-gather e2e still run.
set +e

run_nrop_script() {
  local script_name="$1"
  echo
  echo "--------------------------------------------------"
  echo "Running gotests script: ${script_name}"
  echo "--------------------------------------------------"
  echo
  timeout -s 9 8h ssh \
    -o ServerAliveInterval=60 \
    -o ServerAliveCountMax=3 \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    "${BASTION_USER}@${BASTION_IP}" -i /tmp/temp_ssh_key bash -s -- << EOF
set -o nounset
set -o errexit
set -o pipefail

bash /tmp/wip/artifacts/${script_name} || true
EOF
}

run_nrop_script "${TEST_PHASE}_nrop_test_script.sh"

echo "Collect must-gather before schedrst tests"
ansible-playbook ./playbooks/compute/nrop_must_gather.yml -i ./inventories/ocp-deployment/build-inventory.py \
    --extra-vars "kubeconfig=/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/kubeconfig test_phase=${TEST_PHASE} test_env=${TEST_ENV}" || true

run_nrop_script "${TEST_PHASE}_nrop_test_script_schedrst.sh"
run_nrop_script "${TEST_PHASE}_nrop_test_script_mustgather.sh"

echo "Copy must gather to artifacts directory"

scp -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i /tmp/temp_ssh_key \
  "${BASTION_USER}@${BASTION_IP}":/tmp/wip/artifacts/* "${ARTIFACT_DIR}"

scp -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i /tmp/temp_ssh_key \
  "${BASTION_USER}@${BASTION_IP}":/tmp/wip/tests "${ARTIFACT_DIR}"

echo "Copy junit test reports to shared directory for reporter step"
if ls ${ARTIFACT_DIR}/tests/junit/*.xml 1> /dev/null 2>&1; then
    echo "Copy junit test reports to shared directory for reporter step"
	tar -czvf "${SHARED_DIR}/${TEST_PHASE}_junit.tar.gz"  -C "${ARTIFACT_DIR}/tests/junit" .
    touch "${SHARED_DIR}/gotest-completed"
else
    echo "No junit test reports found to copy to SHARED_DIR"
    exit 1
fi
