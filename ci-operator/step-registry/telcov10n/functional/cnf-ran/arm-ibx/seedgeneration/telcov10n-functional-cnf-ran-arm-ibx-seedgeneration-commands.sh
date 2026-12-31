#!/bin/bash
set -euo pipefail

if [[ -f "${SHARED_DIR}/skip.txt" ]]; then
  exit 0
fi

# Never retain a success marker from a previous invocation.
rm -f "${SHARED_DIR}/arm-ibx-seed-image"

cd /eco-ci-cd
mkdir -p inventories/cnf/{group_vars,host_vars}
cp "${SHARED_DIR}/all" inventories/cnf/group_vars/all.yaml
cp "${SHARED_DIR}/bastions" inventories/cnf/group_vars/bastions.yaml
cp "${SHARED_DIR}/bastion" inventories/cnf/host_vars/bastion.yaml

# Retrieve the kubeconfig and prepare the registry before removing the spoke from ACM.
ansible-playbook playbooks/ran/ibu-prepare-spoke-sno.yml \
  -i inventories/cnf/switch-config.yaml \
  -e "hub_cluster=${CLUSTER_NAME} spoke_cluster=${SEED_SPOKE_CLUSTER}"

ansible-playbook playbooks/ran/ibu-prune-argocd-apps.yml \
  -i inventories/cnf/switch-config.yaml \
  -e "hub_kubeconfig=/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/kubeconfig" \
  -e "spoke_cluster=${SEED_SPOKE_CLUSTER}"

SEED_IMAGE="${MIRROR_REGISTRY}/arm-ibx/seed:${VERSION}"
ECO_GOTESTS_ENV_VARS="-e ECO_CNF_RAN_SKIP_TLS_VERIFY=true"
ECO_GOTESTS_ENV_VARS+=" -e ECO_LCA_IBGU_SEED_IMAGE=${SEED_IMAGE}"
ECO_GOTESTS_ENV_VARS+=" -e ECO_LCA_IBU_CNF_KUBECONFIG_TARGET_SNO=/kubeconfig/kubeconfig"

# Generate the test script with the disconnected registry as its destination.
ansible-playbook playbooks/deploy-run-eco-gotests.yaml \
  -i inventories/cnf/switch-config.yaml \
  -e "kubeconfig=/tmp/${SEED_SPOKE_CLUSTER}-kubeconfig" \
  -e 'eco_gotest_dir=/tmp/eco_gotests_seedgeneration' \
  -e 'features=seedgeneration labels=!no-container eco_gotests_tag=latest' \
  -e 'eco_worker_label="" eco_cnf_core_net_switch_user="" eco_cnf_core_net_switch_pass=""' \
  -e "additional_test_env_variables=\"${ECO_GOTESTS_ENV_VARS}\""

# Register the freshly prepared report directory before starting the suite.
echo /tmp/eco_gotests_seedgeneration/report > "${SHARED_DIR}/ibi-rp-seedgen-dir"
ansible-playbook playbooks/ran/ibu-run-seedgeneration.yml \
  -i inventories/cnf/switch-config.yaml \
  -e 'ibu_seedgeneration_require_test_success=true' \
  -e "spoke_cluster=${SEED_SPOKE_CLUSTER}" \
  -e 'eco_gotest_dir=/tmp/eco_gotests_seedgeneration'

# With errexit, only successful seed generation can publish this image.
printf '%s\n' "${SEED_IMAGE}" > "${SHARED_DIR}/arm-ibx-seed-image"
