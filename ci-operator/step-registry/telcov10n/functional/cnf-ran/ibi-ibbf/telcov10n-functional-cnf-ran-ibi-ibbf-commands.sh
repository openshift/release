#!/bin/bash
set +x
set -euo pipefail
umask 077

finish() {
  local rc=$?
  trap - EXIT
  rm -rf -- "${TEMP_DIR}" || rc=1
  if (( rc != 0 )); then
    printf '%s\n' "${rc}" > "${RESULT_FILE}" || rc=1
    echo "IBBF setup, execution, logging, or cleanup failed; stopping the workflow." >&2
  fi
  exit "${rc}"
}

restore_target_inventory() {
  local name prefix=target-
  if [[ "${ARM_IBX:-false}" == true ]]; then prefix=""; fi
  INVENTORY_PATH=/eco-ci-cd/inventories/ocp-deployment
  mkdir -p "${INVENTORY_PATH}/group_vars" "${INVENTORY_PATH}/host_vars"
  for name in all bastions; do
    cp "${SHARED_DIR}/${prefix}${name}" "${INVENTORY_PATH}/group_vars/${name}"
  done
  cp "${SHARED_DIR}/${prefix}bastion" "${INVENTORY_PATH}/host_vars/bastion"
}

prepare_inputs() {
  [[ "${IBI_REPLACEMENT_PREINSTALL_ENABLED}" == true ]]
  TARGET_SPOKE_NAME=$(printf '%s' "${TARGET_SPOKE_CLUSTER}" | tr -d "[]'\" ")
  [[ "${TARGET_CLUSTER_NAME}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]
  [[ "${TARGET_SPOKE_NAME}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]
  POLICY_REVISION=
  if [[ -n "${IBI_IBBF_REPLACEMENT_POLICY_PATH:-}" ]]; then
    POLICY_REVISION=$(<"${SHARED_DIR}/ibi-seed-git-revision")
  fi

  TEMP_DIR=$(mktemp -d /tmp/ibi-ibbf.XXXXXX)
  trap finish EXIT
  WORK_DIR="/tmp/eco_gotests_ibi_ibbf/${TEMP_DIR##*/}"
  REPORT_DIR="${ARTIFACT_DIR}/ibi-ibbf"
  mkdir -p "${REPORT_DIR}"
  printf '%s\n' "${WORK_DIR}/report" > "${SHARED_DIR}/ibi-rp-ibbf-dir"
}

configure_ansible() {
  install -m 600 /var/group_variables/common/all/ansible_ssh_private_key "${TEMP_DIR}/ssh-key"
  export ANSIBLE_PRIVATE_KEY_FILE="${TEMP_DIR}/ssh-key"
  export ANSIBLE_HOST_KEY_CHECKING=False
  export ANSIBLE_SSH_RETRIES=3
  export ANSIBLE_TIMEOUT=600
  export ANSIBLE_REMOTE_TEMP=/tmp

  # Match hub deployment: read connection fields from the generated inventory.
  if ! BASTION_IP=$(grep -oP '(?<=ansible_host: ).*' "${INVENTORY_PATH}/host_vars/bastion" | sed "s/'//g") ||
     ! BASTION_USER=$(grep -oP '(?<=ansible_user: ).*' "${INVENTORY_PATH}/group_vars/all" | sed "s/'//g"); then
    echo "Could not read target bastion address and user from inventory." >&2
    return 1
  fi
  if [[ ! "${BASTION_IP} ${BASTION_USER}" =~ ^[^[:space:]]+[[:blank:]][^[:space:]]+$ ]]; then
    echo "Target bastion inventory must provide one address and one user." >&2
    return 1
  fi
}

redact_bastion() {
  local line
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line//"${BASTION_USER}@${BASTION_IP}"/<bastion>}"
    line="${line//"${BASTION_IP}"/<bastion>}"
    printf '%s\n' "${line}"
  done
}

print_execution_logs() {
  local log
  for log in policy-fixture preflight setup runner policy-gate; do
    if [[ -f "${REPORT_DIR}/${log}.log" ]]; then
      echo "=== IBBF ${log} ==="
      cat -- "${REPORT_DIR}/${log}.log" || return "$?"
    fi
  done
}

run_ibbf() {
  local -a status
  local logs_rc=0 test_result
  set +e
  ansible-playbook ./playbooks/ran/ibi-ibbf.yml \
    -i "${INVENTORY_PATH}/build-inventory.py" \
    --extra-vars "ibi_ibbf_inventory=${INVENTORY_PATH}/build-inventory.py" \
    --extra-vars "ibi_ibbf_hub_kubeconfig=/home/telcov10n/project/generated/${TARGET_CLUSTER_NAME}/auth/kubeconfig" \
    --extra-vars "ibi_ibbf_spoke=${TARGET_SPOKE_NAME} ibi_ibbf_version=${VERSION}" \
    --extra-vars "ibi_ibbf_original_bmc=${IBI_IBBF_ORIGINAL_BMC_HOST}" \
    --extra-vars "ibi_ibbf_replacement_bmc=${IBI_IBBF_REPLACEMENT_BMC_HOST}" \
    --extra-vars "ibi_ibbf_target_ip=${IBI_IBBF_TARGET_IP}" \
    --extra-vars "ibi_ibbf_policy_path=${IBI_IBBF_REPLACEMENT_POLICY_PATH:-}" \
    --extra-vars "ibi_ibbf_policy_repo=${ZTP_GIT_REPO:-}" \
    --extra-vars "ibi_ibbf_policy_revision=${POLICY_REVISION}" \
    --extra-vars "ibi_ibbf_work_dir=${WORK_DIR} ibi_ibbf_report_dir=${REPORT_DIR}" \
    --extra-vars "ibi_ibbf_result_file=${RESULT_FILE}" \
    2>&1 | redact_bastion | tee "${REPORT_DIR}/playbook.log"
  status=("${PIPESTATUS[@]}")
  set -e

  print_execution_logs || logs_rc=$?
  (( status[0] == 0 )) || return "${status[0]}"
  (( status[1] == 0 )) || return "${status[1]}"
  (( status[2] == 0 )) || return "${status[2]}"
  (( logs_rc == 0 )) || return "${logs_rc}"
  test -s "${REPORT_DIR}/ibbf-status.json"
  test_result=$(<"${RESULT_FILE}")
  [[ "${test_result}" == 0 || "${test_result}" == 1 ]]
  cp -- "${REPORT_DIR}/ibbf-status.json" "${SHARED_DIR}/ibi-ibbf-status.json"
  echo "IBBF step completed; saved test result: ${test_result}. Final verification will enforce it after reporting."
}

# The two-server playbook requires two different Dell BMCs and a live spoke.
# On ARM only the hub is up. Run both upstream specs with the saved kubeconfig.
run_arm_ibbf() {
  [[ "${TARGET_SPOKE_NAME}" == helix95 && "${TARGET_CLUSTER_NAME}" == kni-qe-133 ]]
  [[ "$(<"${SHARED_DIR}/arm-ibx-replacement-exit-code")" == 0 ]]
  local replacement rc=0
  replacement=$(<"${SHARED_DIR}/ibi-rp-preinstall_replacement-dir")
  [[ "$replacement" =~ ^/tmp/eco_gotests_ibi_preinstall/ibi-replacement-preinstall\.[[:alnum:]]+/report$ ]]
  local -a opts=(-i "${ANSIBLE_PRIVATE_KEY_FILE}" -o BatchMode=yes -o StrictHostKeyChecking=no -o ServerAliveInterval=60)
  local bastion="${BASTION_USER}@${BASTION_IP}"
  ssh "${opts[@]}" "$bastion" bash -s -- "$WORK_DIR" "${replacement%/report}" <<'REMOTE' || rc=$?
set -euo pipefail
umask 077
work=$1
env_file=$2/bmc.env
hub=/home/telcov10n/project/generated/kni-qe-133/auth/kubeconfig
spoke=/tmp/helix95-kubeconfig
trap 'rm -f -- "$env_file"' EXIT
test -s "$env_file" && test -s "$hub" && test -s "$spoke" || exit 125
namespace=$(oc --kubeconfig="$hub" get configmap -A --field-selector metadata.name=siteconfig-operator-configuration \
  -o jsonpath='{.items[*].metadata.namespace}')
[[ "$namespace" =~ ^[a-z0-9-]+$ ]] || exit 125
mkdir -p "$work/report"
podman run --rm --pull=never --net=host --userns=keep-id:uid=1000,gid=1000 \
  --env-file "$env_file" \
  -e KUBECONFIG=/kubeconfig/config -e ECO_CNF_RAN_KUBECONFIG_HUB=/hub/config \
  -e ECO_CNF_RAN_SPOKE1_NAME=helix95 -e ECO_CNF_RAN_BMC_HOSTS=10.6.134.58 \
  -e ECO_CNF_RAN_ACM_OPERATOR_NAMESPACE="$namespace" -e ECO_CNF_RAN_SKIP_TLS_VERIFY=true \
  -e ECO_TEST_FEATURES=gitopsztp -e ECO_TEST_LABELS=ibbf-end-to-end \
  -e ECO_REPORTS_DUMP_DIR=/tmp/reports -e REPORT_CASE_TAG=test_id -e REPORT_PARAMETER_TAG=parameters -e ECO_TC_PREFIX=ibi \
  -v "$hub:/hub/config:ro,z" -v "$spoke:/kubeconfig/config:ro,z" -v "$work/report:/tmp/reports:rw,Z" \
  quay.io/ocp-edge-qe/eco-gotests:latest --timeout=3h --keep-going > "$work/runner.log" 2>&1
REMOTE
  (( rc == 0 || rc == 1 )) || return "$rc"
  # The collector checks that both IBBF specs actually ran.
  scp -q "${opts[@]}" "$bastion:$WORK_DIR/report/ztp_suite_test_junit.xml" "$REPORT_DIR/"
  printf '%s\n' "$rc" > "$RESULT_FILE"
  echo "IBBF runner exit $rc. Phase 14 verifies both specs and all saved results."
}

main() {
  RESULT_FILE="${SHARED_DIR}/ibi-ibbf-exit-code"
  printf '1\n' > "${RESULT_FILE}"
  if [[ -f "${SHARED_DIR}/skip.txt" || "${IBI_IBBF_ENABLED:-false}" == false ]]; then
    printf '0\n' > "${RESULT_FILE}"
    echo "Skipping IBI IBBF tests."
    return 0
  fi
  [[ "${IBI_IBBF_ENABLED}" == true ]]

  cd /eco-ci-cd
  restore_target_inventory
  prepare_inputs
  configure_ansible
  if [[ "${ARM_IBX:-false}" == true ]]; then
    run_arm_ibbf
  else
    run_ibbf
  fi
}

main "$@"
