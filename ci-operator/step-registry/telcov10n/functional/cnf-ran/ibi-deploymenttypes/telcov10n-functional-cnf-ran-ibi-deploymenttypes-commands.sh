#!/bin/bash
set +x
set -euo pipefail
umask 077

TEMP_DIR=

finish() {
  local result=$1 cleanup_rc=0
  trap - EXIT
  set +e
  if [[ -n "${TEMP_DIR}" ]]; then
    rm -rf -- "${TEMP_DIR}" || cleanup_rc=$?
  fi
  if (( result == 0 )); then result=${cleanup_rc}; fi
  if (( result != 0 )); then
    printf '%s\n' "${result}" > "${RESULT_FILE}" || result=$?
  fi
  exit "${result}"
}

validate_inputs() {
  : "${TARGET_CLUSTER_NAME:?TARGET_CLUSTER_NAME is required}"
  : "${TARGET_SPOKE_CLUSTER:?TARGET_SPOKE_CLUSTER is required}"
  TARGET_SPOKE_NAME=$(printf '%s' "${TARGET_SPOKE_CLUSTER}" | tr -d "[]'\" ")
  [[ "${TARGET_CLUSTER_NAME}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]
  [[ "${TARGET_SPOKE_NAME}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]
}

restore_target_inventory() {
  local name prefix=target-
  if [[ "${ARM_IBX:-false}" == "true" ]]; then
    prefix=""
  fi
  INVENTORY_PATH=/eco-ci-cd/inventories/ocp-deployment
  mkdir -p "${INVENTORY_PATH}/group_vars" "${INVENTORY_PATH}/host_vars"
  for name in all bastions; do
    cp "${SHARED_DIR}/${prefix}${name}" "${INVENTORY_PATH}/group_vars/${name}"
  done
  cp "${SHARED_DIR}/${prefix}bastion" "${INVENTORY_PATH}/host_vars/bastion"
}

prepare_run() {
  TEMP_DIR=$(mktemp -d /tmp/ibi-deploymenttypes.XXXXXX)
  WORK_DIR="/tmp/eco_gotests_ibi_deploymenttypes/${TEMP_DIR##*/}"
  REPORT_DIR="${ARTIFACT_DIR}/ibi-deploymenttypes"
  mkdir -p "${REPORT_DIR}"

  install -m 600 /var/group_variables/common/all/ansible_ssh_private_key "${TEMP_DIR}/ssh-key"
  export ANSIBLE_PRIVATE_KEY_FILE="${TEMP_DIR}/ssh-key"
  export ANSIBLE_HOST_KEY_CHECKING=False
  # Tasks delegated to localhost also need writable module staging in Prow.
  export ANSIBLE_REMOTE_TEMP=/tmp

  printf '%s\n' "${WORK_DIR}/report" > "${SHARED_DIR}/ibi-rp-ibi-dir"
  printf '%s\n' "${WORK_DIR}/junit" > "${SHARED_DIR}/ibi-deploymenttypes-report-dir"
}

run_deploymenttypes() {
  local playbook_rc=0
  ansible-playbook ./playbooks/ran/ibi-deploymenttypes.yml \
    -i "${INVENTORY_PATH}/build-inventory.py" \
    --extra-vars "ibi_hub_kubeconfig=/home/telcov10n/project/generated/${TARGET_CLUSTER_NAME}/auth/kubeconfig" \
    --extra-vars "ibi_spoke_cluster=${TARGET_SPOKE_NAME}" \
    --extra-vars "ibi_work_dir=${WORK_DIR}" \
    --extra-vars "ibi_report_dir=${REPORT_DIR}" \
    --extra-vars "ibi_result_file=${RESULT_FILE}" \
    2>&1 | tee "${REPORT_DIR}/execution.log" || playbook_rc=$?

  # The playbook retains and redacts launcher output, including failed runs.
  if [[ -f "${REPORT_DIR}/runner.log" ]]; then
    cat "${REPORT_DIR}/runner.log"
  fi
  (( playbook_rc == 0 )) || return "${playbook_rc}"
  local test_rc
  test_rc=$(<"${RESULT_FILE}")
  [[ "${test_rc}" =~ ^[01]$ ]]
  if [[ "${ARM_IBX:-false}" == true && "${test_rc}" == 1 ]]; then
    echo "Deployment Types failed. Stopping ARM IBX before replacement preinstall." >&2
    return 1
  fi
}

main() {
  if [[ -f "${SHARED_DIR}/skip.txt" ]]; then
    echo "Skipping IBI Deployment Types tests."
    return 0
  fi

  RESULT_FILE="${SHARED_DIR}/ibi-deploymenttypes-exit-code"
  printf '125\n' > "${RESULT_FILE}"
  trap 'finish "$?"' EXIT

  cd /eco-ci-cd
  validate_inputs
  restore_target_inventory
  prepare_run
  run_deploymenttypes

  echo "Deployment Types completed; final verification will enforce the saved test result after reporting."
}

main "$@"
