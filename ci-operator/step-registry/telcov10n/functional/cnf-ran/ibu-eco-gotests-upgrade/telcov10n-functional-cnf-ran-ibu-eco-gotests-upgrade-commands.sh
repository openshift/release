#!/bin/bash
set -e
set -o pipefail

echo "Checking if the job should be skipped..."
if [ -f "${SHARED_DIR}/skip.txt" ]; then
  echo "Detected skip.txt file — skipping the job"
  exit 0
fi

process_inventory() {
    local directory="$1"
    local dest_file="$2"

    if [ -z "$directory" ]; then
        echo "Usage: process_inventory <directory> <dest_file>"
        return 1
    fi

    if [ ! -d "$directory" ]; then
        echo "Error: '$directory' is not a valid directory"
        return 1
    fi

    find "$directory" -type f | while IFS= read -r filename; do
        if [[ $filename == *"secretsync-vault-source-path"* ]]; then
          continue
        fi
        local content
        content=$(cat "$filename")
        local varname
        varname=$(basename "${filename}")
        # Check if content has newlines - if so, use literal block scalar (|)
        if [[ "$content" == *$'\n'* ]]; then
          echo "${varname}: |"
          echo "$content" | sed 's/^/  /'
        else
          echo "${varname}: '${content//\'/\'\'}'"
        fi
    done > "${dest_file}"

    echo "Processing complete. Check \"${dest_file}\""
}

OCP_DEPLOYMENT_INVENTORY_PATH="/eco-ci-cd/inventories/ocp-deployment"
CNF_INVENTORY_PATH="/eco-ci-cd/inventories/cnf"
MOUNTED_SPOKE_INVENTORY="/var/host_variables/${TARGET_CLUSTER_NAME}/spoke-master0"

echo "=== IBU Upgrade eco-gotests Configuration ==="
echo "TARGET_CLUSTER_NAME=${TARGET_CLUSTER_NAME}"
echo "TARGET_SPOKE_CLUSTER=${TARGET_SPOKE_CLUSTER}"
echo "ECO_GOTESTS_FEATURES=${ECO_GOTESTS_FEATURES}"
echo "MIRROR_REGISTRY=${MIRROR_REGISTRY}"
echo "VERSION=${VERSION}"
SEED_IMAGE="${MIRROR_REGISTRY}/ibu/seed:${VERSION}"
inventory_prefix="target-"
prepare_inventory="${OCP_DEPLOYMENT_INVENTORY_PATH}/build-inventory.py"
if [[ "${ARM_IBX:-false}" == "true" ]]; then
  inventory_prefix=""
  prepare_inventory="${CNF_INVENTORY_PATH}/switch-config.yaml"
  SEED_IMAGE=$(cat "${SHARED_DIR}/arm-ibx-seed-image")
  SEED_IMAGE_VERSION=$(python3 - "${SHARED_DIR}/arm-ibx-releases.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as releases_file:
    version = json.load(releases_file)["seed"]["version"]
if not isinstance(version, str) or not version:
    sys.exit("Expected a non-empty seed.version in arm-ibx-releases.json")
print(version)
PY
  )
else
  SEED_IMAGE_VERSION=$(cat "${SHARED_DIR}/cluster_version")
fi
: "${SEED_IMAGE:?Missing seed image}" "${SEED_IMAGE_VERSION:?Missing seed version}"
echo "Seed image version=${SEED_IMAGE_VERSION}"

# Copy target hub inventory from SHARED_DIR (the two-hub workflow uses target-* files)
echo "=== Copying target hub inventory from SHARED_DIR ==="

mkdir -p "${CNF_INVENTORY_PATH}/group_vars"
mkdir -p "${CNF_INVENTORY_PATH}/host_vars"

cp "${SHARED_DIR}/${inventory_prefix}bastions"   "${CNF_INVENTORY_PATH}/group_vars/bastions.yaml"
cp "${SHARED_DIR}/${inventory_prefix}all"        "${CNF_INVENTORY_PATH}/group_vars/all.yaml"
cp "${SHARED_DIR}/${inventory_prefix}bastion"    "${CNF_INVENTORY_PATH}/host_vars/bastion.yaml"

if [[ "${ARM_IBX:-false}" != "true" ]]; then
  mkdir -p "${OCP_DEPLOYMENT_INVENTORY_PATH}"/{group_vars,host_vars}
  for group in all bastions hypervisors nodes masters; do
    cp "${SHARED_DIR}/target-${group}" "${OCP_DEPLOYMENT_INVENTORY_PATH}/group_vars/${group}"
  done
  for host in bastion hypervisor master0; do
    cp "${SHARED_DIR}/target-${host}" "${OCP_DEPLOYMENT_INVENTORY_PATH}/host_vars/${host}"
  done
  echo "Processing target spoke SNO inventory with proper multi-line SSH key handling"
  process_inventory "${MOUNTED_SPOKE_INVENTORY}" "${CNF_INVENTORY_PATH}/host_vars/master-0.yaml"
  process_inventory "${MOUNTED_SPOKE_INVENTORY}" "${OCP_DEPLOYMENT_INVENTORY_PATH}/host_vars/master-0"
fi

# Host directory mounted into the eco-gotests container at /clusterconfigs.
TARGET_HUB_CLUSTERCONFIGS_PATH="/home/telcov10n/project/generated/${TARGET_CLUSTER_NAME}"
TARGET_HUB_KUBECONFIG="/clusterconfigs/auth/kubeconfig"

echo ""
echo "=== Step 1: Prepare IBU target SNO and retrieve kubeconfig ==="

cd /eco-ci-cd
ansible-playbook playbooks/ran/ibu-prepare-spoke-sno.yml \
  -i "${prepare_inventory}" \
  --extra-vars "hub_cluster=${TARGET_CLUSTER_NAME}" \
  --extra-vars "spoke_cluster=${TARGET_SPOKE_CLUSTER}"

echo ""
echo "=== Step 2: Run eco-gotests IBU upgrade suite ==="
TARGET_SPOKE_KUBECONFIG="/tmp/${TARGET_SPOKE_CLUSTER}-kubeconfig"

# Build eco-gotests environment variables
ECO_GOTESTS_ENV_VARS="-e ECO_CNF_RAN_SKIP_TLS_VERIFY=true"
ECO_GOTESTS_ENV_VARS+=" -e ECO_LCA_IBGU_SEED_IMAGE=${SEED_IMAGE}"
ECO_GOTESTS_ENV_VARS+=" -e ECO_LCA_IBGU_SEED_IMAGE_VERSION=${SEED_IMAGE_VERSION}"
ECO_GOTESTS_ENV_VARS+=" -e ECO_LCA_IBGU_ODAP_CM_NAME=oadp-cm"
ECO_GOTESTS_ENV_VARS+=" -e ECO_LCA_IBGU_ODAP_CM_NAMESPACE=ztp-group"
ECO_GOTESTS_ENV_VARS+=" -e ECO_LCA_IBU_CNF_KCAT_BROKER=vran-qe-kafka.kni-qe-11.telcoqe.eng.rdu2.dc.redhat.com:9092"
ECO_GOTESTS_ENV_VARS+=" -e ECO_LCA_IBU_CNF_KUBECONFIG_TARGET_HUB=${TARGET_HUB_KUBECONFIG}"
ECO_GOTESTS_ENV_VARS+=" -e ECO_LCA_IBU_CNF_KUBECONFIG_TARGET_SNO=/kubeconfig/kubeconfig"
ECO_GOTESTS_ENV_VARS+=" -e ECO_TEST_TRACE=true"
ECO_GOTESTS_ENV_VARS+=" -e ECO_VERBOSE_SCRIPT=true"

ansible-playbook playbooks/deploy-run-eco-gotests.yaml \
  -i "${CNF_INVENTORY_PATH}/switch-config.yaml" \
  --extra-vars "kubeconfig=${TARGET_SPOKE_KUBECONFIG}" \
  --extra-vars "features=${ECO_GOTESTS_FEATURES}" \
  --extra-vars "labels=\"'${ECO_GOTESTS_LABELS}'\"" \
  --extra-vars 'eco_worker_label=""' \
  --extra-vars 'eco_cnf_core_net_switch_user=""' \
  --extra-vars 'eco_cnf_core_net_switch_pass=""' \
  --extra-vars 'eco_gotests_tag=latest' \
  --extra-vars "hub_clusterconfigs_path=${TARGET_HUB_CLUSTERCONFIGS_PATH}" \
  --extra-vars "additional_test_env_variables=\"${ECO_GOTESTS_ENV_VARS}\""

echo "Set bastion SSH configuration"
PROJECT_DIR="/tmp"
grep ansible_ssh_private_key -A 100 "${CNF_INVENTORY_PATH}/group_vars/all.yaml" | sed 's/ansible_ssh_private_key: //g' | sed "s/'//g" > "${PROJECT_DIR}/temp_ssh_key"
chmod 600 "${PROJECT_DIR}/temp_ssh_key"

BASTION_IP=$(grep -oP '(?<=ansible_host: ).*' "${CNF_INVENTORY_PATH}/host_vars/bastion.yaml" | sed "s/'//g")
BASTION_USER=$(grep -oP '(?<=ansible_user: ).*' "${CNF_INVENTORY_PATH}/group_vars/all.yaml" | sed "s/'//g")

# Continue after suite failures in both workflows. SSH and setup errors still fail the step.
upgrade_command='cd /tmp/eco_gotests || exit 1; ./eco-gotests-run.sh || true'
if [[ "${ARM_IBX:-false}" == true ]]; then
  echo /tmp/eco_gotests/report > "${SHARED_DIR}/ibi-rp-upgrade-dir"
  # Keep the runner status for the final report. Reserve 125 for a setup failure.
  upgrade_command='cd /tmp/eco_gotests || exit 125; ./eco-gotests-run.sh'
fi
upgrade_rc=0
echo "Run eco-gotests via SSH tunnel"
ssh -o ServerAliveInterval=60 -o ServerAliveCountMax=3 \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "${BASTION_USER}@${BASTION_IP}" -i "${PROJECT_DIR}/temp_ssh_key" \
  "$upgrade_command" || upgrade_rc=$?
if [[ "${ARM_IBX:-false}" == true ]]; then
  printf '%s\n' "$upgrade_rc" > "${SHARED_DIR}/arm-ibx-upgrade-exit-code"
  # Defer suite failures until the consolidated report, as in the IBU lane.
  # Like IBBF, defer only the test runner's failure status.
  if (( upgrade_rc > 1 )); then exit "$upgrade_rc"; fi
elif (( upgrade_rc != 0 )); then
  exit "$upgrade_rc"
fi

echo "Gather artifacts from bastion"
mkdir -p "${ARTIFACT_DIR}/junit_eco_gotests_upgrade"
scp -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -i "${PROJECT_DIR}/temp_ssh_key" \
  "${BASTION_USER}@${BASTION_IP}:/tmp/eco_gotests/report/*.xml" \
  "${ARTIFACT_DIR}/junit_eco_gotests_upgrade/" || echo "No XML artifacts in eco_gotests upgrade — skipping"
# Package non-XML reports, including console.log and k8sreporter files, on the bastion.
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "${BASTION_USER}@${BASTION_IP}" -i "${PROJECT_DIR}/temp_ssh_key" \
  "rm -f /tmp/k8sreporter_ibu_upgrade.zip && cd /tmp/eco_gotests/report && \
   find . -mindepth 1 ! -name '*.xml' -type f \
   | zip /tmp/k8sreporter_ibu_upgrade.zip -@ 2>/dev/null || true" \
  2>/dev/null || echo "Unable to package IBU upgrade k8sreporter artifacts — skipping"
scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -i "${PROJECT_DIR}/temp_ssh_key" \
  "${BASTION_USER}@${BASTION_IP}:/tmp/k8sreporter_ibu_upgrade.zip" \
  "${ARTIFACT_DIR}/junit_eco_gotests_upgrade/" \
  2>/dev/null || echo "No k8sreporter artifacts in eco_gotests upgrade — skipping"
rm -f "${PROJECT_DIR}/temp_ssh_key"

# Only the two-hub reporter needs XML in the size-limited shared Secret.
if [[ "${ARM_IBX:-false}" != "true" ]]; then
  echo "Store suite JUnit reports for reporter step"
  for f in "${ARTIFACT_DIR}/junit_eco_gotests_upgrade/"*suite_test_junit.xml; do
    if [[ -f "$f" ]]; then
      filename=$(basename "$f")
      echo "Copying junit report: ${filename} -> junit_ibu_upgrade_${filename}"
      cp "$f" "${SHARED_DIR}/junit_ibu_upgrade_${filename}"
    fi
  done
fi

echo ""
echo "=== IBU Upgrade Eco-Gotests Complete ==="
echo "Seed image: ${SEED_IMAGE}"
echo "Seed image OCP version: ${SEED_IMAGE_VERSION}"
