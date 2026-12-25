#!/bin/bash
set -e
set -o pipefail

MOUNTED_HOST_INVENTORY="/var/host_variables"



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
        else
          echo "$(basename "${filename}")": \'"$(cat "$filename")"\'
        fi
    done > "${dest_file}"

    echo "Processing complete. Check \"${dest_file}\""
}

run_tests() {
  TMP_DIR="${mktemp -d}"

  echo "Set bastion ssh configuration"
  grep ansible_ssh_private_key -A 100 "${ECO_CI_CD_INVENTORY_PATH}/group_vars/all" | sed 's/ansible_ssh_private_key: //g' | sed "s/'//g" > "${TMP_DIR}/temp_ssh_key"

  chmod 600 "${TMP_DIR}/temp_ssh_key"
  BASTION_IP=$(grep -oP '(?<=ansible_host: ).*' "${ECO_CI_CD_INVENTORY_PATH}/host_vars/bastion" | sed "s/'//g")
  BASTION_USER=$(grep -oP '(?<=ansible_user: ).*' "${ECO_CI_CD_INVENTORY_PATH}/group_vars/all" | sed "s/'//g")

  echo "Run cnf-compute-nto eco-gotests via ssh tunnel"
  # Temporarily disable set -e to capture SSH exit code
  set +e
  timeout -s 9 "${ECO_GOTESTS_SSH_TIMEOUT}" ssh \
    -o ServerAliveInterval=60 \
    -o ServerAliveCountMax=3 \
    -o StrictHostKeyChecking=no \
    "${BASTION_USER}@${BASTION_IP}" -i ${TMP_DIR}/temp_ssh_key bash -s -- << 'EOF'
set -o nounset
set -o errexit`
set -o pipefail

cd /tmp/wip/gotest/ && ./run_gotests.sh || true
EOF
  ssh_ret=$?
  # Re-enable set -e for the rest of the script
  set -e
  set +x
  if [[ $ssh_ret -ne 0 ]]; then
      echo
      echo "-------------------------------------------------------------"
      echo "[WARNING] The test script exited with $ssh_ret from ssh!!!!"
      echo "-------------------------------------------------------------"
      echo "The step will continue to run but the test results"
      echo "might not be available or might be incomplete."
      echo "-------------------------------------------------------------"
      echo
  fi

  echo "Copy eco Gotest script to artifacts directory"
  scp -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i /tmp/temp_ssh_key \
      "${BASTION_USER}@${BASTION_IP}":/tmp/wip/gotest/run_gotests.sh "${ARTIFACT_DIR}/run_gotests.sh"

  echo "Copy junit test reports to artifacts directory"
  scp -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i ${TMP_DIR}/temp_ssh_key \
    "${BASTION_USER}@${BASTION_IP}":/tmp/wip/artifacts/*.xml "${ARTIFACT_DIR}/"

  echo "Rename junit reports with junit_ prefix for reporter compatibility"
  for xml_file in "${ARTIFACT_DIR}"/junit_eco_gotests/*.xml; do
    if [[ -f "${xml_file}" ]]; then
      basename_file=$(basename "${xml_file}")
      [[ "${basename_file}" == junit_* ]] && continue
      junit_name="junit_${basename_file}"
      mv -v "${xml_file}" "${ARTIFACT_DIR}/junit_eco_gotests/${junit_name}"
      echo "Renamed: ${basename_file} -> ${junit_name}"
    fi
  done

  if ls ${ARTIFACT_DIR}/junit_eco_gotests/*.xml 1> /dev/null 2>&1; then
    echo "Copy junit test reports to shared directory for reporter step"
    cp -v "${ARTIFACT_DIR}"/junit_eco_gotests/*.xml "${SHARED_DIR}/" 2>/dev/null
    touch "${SHARED_DIR}/gotest-completed"
  else
    echo "No junit test reports found to copy to SHARED_DIR"
    exit 1
  fi

}

main() {

    echo "Set CLUSTER_NAME env var"
    if [[ -f "${SHARED_DIR}/cluster_name" ]]; then
        CLUSTER_NAME=$(cat "${SHARED_DIR}/cluster_name")
    fi
    export CLUSTER_NAME=${CLUSTER_NAME}
    echo CLUSTER_NAME="${CLUSTER_NAME}"

    echo "Create group_vars directory"
    mkdir -p /eco-ci-cd/inventories/ocp-deployment/group_vars

    find /var/group_variables/common/ -mindepth 1 -type d | while read -r dir; do
        echo "Process group inventory file: ${dir}"
        process_inventory "$dir" /eco-ci-cd/inventories/ocp-deployment/group_vars/"$(basename "${dir}")"
    done

    echo "Create host_vars directory"
    mkdir -p /eco-ci-cd/inventories/ocp-deployment/host_vars

    find ${MOUNTED_HOST_INVENTORY}/"${CLUSTER_NAME}"/ -mindepth 1 -type d | while read -r dir; do
        echo "Process group inventory file: ${dir}"
        process_inventory "$dir" /eco-ci-cd/inventories/ocp-deployment/host_vars/"$(basename "${dir}")"
    done

    cd /eco-ci-cd
    
    echo "Run NTO hypershift tests"
    ansible-playbook ./playbooks/compute/hypershift_nto_gotest.yml \
        -i ./inventories/ocp-deployment/build-inventory.py \
        --extra-vars "hypershift_cluster_name=${CLUSTER_NAME}" \
        --extra-vars "cluster_name=${SPOKE_CLUSTER_NAME}"


    run_tests

}

main
