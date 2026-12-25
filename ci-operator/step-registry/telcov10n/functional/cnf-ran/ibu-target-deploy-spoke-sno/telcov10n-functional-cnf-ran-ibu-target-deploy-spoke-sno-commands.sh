#!/bin/bash
set +x
set -e
set -o pipefail

echo "Checking if the job should be skipped..."
if [ -f "${SHARED_DIR}/skip.txt" ]; then
  echo "Detected skip.txt file — skipping the job"
  exit 0
fi

INVENTORY_PATH="/eco-ci-cd/inventories/ocp-deployment"

mkdir -p "${INVENTORY_PATH}/group_vars" "${INVENTORY_PATH}/host_vars"
KUBECONFIG_PATH="/home/telcov10n/project/generated/${TARGET_CLUSTER_NAME}/auth/kubeconfig"
cd /eco-ci-cd

extra_vars=()
if [[ "${ARM_IBX:-false}" == "true" ]]; then
    ZTP_CLUSTERS_PATH="${VERSION}/arm-ibx-ibi/clusterinstance"
    ZTP_POLICIES_PATH="${ZTP_TARGET_POLICIES_PATH:?ARM IBX target policies path is required}"
    for group in all bastions; do
        cp "${SHARED_DIR}/${group}" "${INVENTORY_PATH}/group_vars/${group}"
    done
    cp "${SHARED_DIR}/bastion" "${INVENTORY_PATH}/host_vars/bastion"

    # The SNO playbook creates the BMC Secret on the hub from bastion variables.
    # Read the spoke credentials on the controller without exposing them in argv.
    bmc_dir="/var/host_variables/${TARGET_CLUSTER_NAME}/spoke-master0"
    extra_vars=(
        --extra-vars "bmc_user={{ lookup('file', '${bmc_dir}/bmc_user') }}"
        --extra-vars "bmc_password={{ lookup('file', '${bmc_dir}/bmc_password') }}"
    )
else
    for group in all bastions hypervisors nodes masters; do
        cp "${SHARED_DIR}/target-${group}" "${INVENTORY_PATH}/group_vars/${group}"
    done
    for host in bastion hypervisor master0; do
        cp "${SHARED_DIR}/target-${host}" "${INVENTORY_PATH}/host_vars/${host}"
    done

    # IBU Git paths use ibu-target even when the spoke is named after its hardware.
    ZTP_TARGET_NAME="ibu-target"
    if [[ "$(echo "${TARGET_SPOKE_CLUSTER}" | tr -d "[]'\" ")" == "ibi-target" ]]; then
        ZTP_TARGET_NAME="ibi-target"
    fi

    ZTP_CLUSTERS_PATH="${VERSION}/${ZTP_TARGET_NAME}/clusterinstance"
    ZTP_POLICIES_PATH="${VERSION}/${ZTP_TARGET_NAME}/policygentemplate"

    # 4.16 predates the siteconfig operator: the clusters dir holds a SiteConfig CR
    if [[ ${VERSION} == "4.16" ]]; then
        ZTP_CLUSTERS_PATH="${VERSION}/${ZTP_TARGET_NAME}/siteconfig"
    fi
fi

echo "Running ZTP deployment for target SNO spoke cluster: ${TARGET_SPOKE_CLUSTER}"
echo "ZTP clusters path: ${ZTP_CLUSTERS_PATH}"
echo "ZTP policies path: ${ZTP_POLICIES_PATH}"
ansible-playbook ./playbooks/ran/deploy-spoke-sno.yaml \
    -i ./inventories/ocp-deployment/build-inventory.py \
    "${extra_vars[@]}" \
    --extra-vars "kubeconfig=${KUBECONFIG_PATH} \
        spoke_clusters='[\"${TARGET_SPOKE_CLUSTER}\"]' \
        ztp_git_repo_url=${ZTP_GIT_REPO} \
        ztp_clusters_git_path=${ZTP_CLUSTERS_PATH} \
        ztp_policies_git_path=${ZTP_POLICIES_PATH} \
        ztp_git_repo_branch=${ZTP_GIT_BRANCH}"
