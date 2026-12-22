#!/bin/bash
set -e
set -o pipefail
set -x

ECO_CI_CD_INVENTORY_PATH="/eco-ci-cd/inventories/ocp-deployment"

echo "Checking if the job should be skipped..."
if [ -f "${SHARED_DIR}/skip.txt" ]; then
  echo "Detected skip.txt file — skipping the job"
  exit 0
fi

if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_VERSION:-}" ]]; then
  VERSION="${MULTISTAGE_PARAM_OVERRIDE_VERSION}"
fi
if [[ -f "${SHARED_DIR}/nrop-upgrades-deploy-version" ]]; then
  VERSION=$(cat "${SHARED_DIR}/nrop-upgrades-deploy-version")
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
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_CLUSTER_NAME:-}" ]]; then
    CLUSTER_NAME="${MULTISTAGE_PARAM_OVERRIDE_CLUSTER_NAME}"
elif [[ -f "${SHARED_DIR}/cluster_name" ]]; then
    CLUSTER_NAME=$(cat "${SHARED_DIR}/cluster_name")
fi


export CLUSTER_NAME=${CLUSTER_NAME}
echo "CLUSTER_NAME=${CLUSTER_NAME}"

cd /eco-ci-cd

echo "Clean old clusters"
ansible-playbook ./playbooks/compute/delete_old_clusters.yml \
    -e "cluster_name=${CLUSTER_NAME}" \
    -i ./inventories/ocp-deployment/build-inventory.py

EXTRA_VARS="kubeconfig=/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/kubeconfig"
EXTRA_VARS="${EXTRA_VARS} release=${VERSION}"
EXTRA_VARS="${EXTRA_VARS} cluster_name=${CLUSTER_NAME}"
EXTRA_VARS="${EXTRA_VARS} ocp_version_release_age_max_days=${OCP_VERSION_RELEASE_AGE_MAX_DAYS}"
EXTRA_VARS="${EXTRA_VARS} internal_registry=true"
EXTRA_VARS="${EXTRA_VARS} cpu_partitioning=${WORKLOAD_PARTITIONING}"

export ANSIBLE_FORKS=2
export ANSIBLE_PIPELINING=true

echo "Deploy SNO OCP for cnf-compute-nrop testing"
ansible-playbook ./playbooks/deploy-ocp-hybrid-multinode.yml \
    -i ./inventories/ocp-deployment/build-inventory.py \
    --extra-vars "${EXTRA_VARS}"
