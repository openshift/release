#!/bin/bash
set +x
set -euo pipefail
umask 077

cleanup() {
  rm -rf -- "${TEMP_DIR}"
}

validate_inputs() {
  : "${TARGET_CLUSTER_NAME:?TARGET_CLUSTER_NAME is required}"
  if [[ "${ARM_IBX:-false}" == "true" ]]; then
    : "${ZTP_GIT_BRANCH:?ZTP_GIT_BRANCH is required}"
    : "${ZTP_TARGET_CLUSTERS_PATH:?ZTP_TARGET_CLUSTERS_PATH is required}"
    SEED_IMAGE=$(<"${SHARED_DIR}/arm-ibx-seed-image")
    : "${SEED_IMAGE:?Recorded ARM IBX seed image is required}"
    SEED_VERSION=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["seed"]["version"])' \
      < "${SHARED_DIR}/arm-ibx-releases.json")
    [[ "${SEED_VERSION}" == "${VERSION}."* ]]
    SITE_CONFIG_PATH="${ZTP_GIT_BRANCH}/${ZTP_TARGET_CLUSTERS_PATH}"
    return
  fi

  # Consume the seed version and pinned inputs recorded by earlier steps.
  SEED_VERSION=$(<"${SHARED_DIR}/ibi-seed-version")
  SEED_DIGEST=$(<"${SHARED_DIR}/ibi-seed-digest")
  GIT_REVISION=$(<"${SHARED_DIR}/ibi-seed-git-revision")

  # The playbook validates the full version, registry and generated URLs.
  [[ "${VERSION}" =~ ^[0-9]+\.[0-9]+$ ]]
  if [[ "${SEED_VERSION}" != "${VERSION}."* ]]; then
    echo "Recorded seed version must belong to the ${VERSION} release family." >&2
    return 1
  fi
  [[ "$SEED_DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]
  [[ "$GIT_REVISION" =~ ^[a-f0-9]{40}$ ]]
  SEED_IMAGE="${MIRROR_REGISTRY}/ibu/seed@${SEED_DIGEST}"
  TARGET_SPOKE_NAME=$(printf '%s' "${TARGET_SPOKE_CLUSTER}" | tr -d "[]'\" ")
  [[ "${TARGET_SPOKE_NAME}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]
  SITE_CONFIG_PATH="${GIT_REVISION}/${VERSION}/${TARGET_SPOKE_NAME}/clusterinstance"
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

create_work_directories() {
  local stage=preinstall name=ibi-preinstall
  if [[ "${ARM_IBX_REPLACEMENT:-false}" == true ]]; then
    stage=preinstall_replacement
    name=ibi-replacement-preinstall
  fi
  TEMP_DIR=$(mktemp -d "/tmp/${name}.XXXXXX")
  trap cleanup EXIT
  WORK_DIR="/tmp/eco_gotests_ibi_preinstall/${TEMP_DIR##*/}"
  REPORT_DIR="${ARTIFACT_DIR}/${name}"
  mkdir -p "${REPORT_DIR}"
  printf '%s\n' "${WORK_DIR}/report" > "${SHARED_DIR}/ibi-rp-${stage}-dir"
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
    line="${line//${BASTION_USER}@${BASTION_IP}/<bastion>}"
    line="${line//${BASTION_IP}/<bastion>}"
    printf '%s\n' "${line}"
  done
}

prepare_launcher() {
  local site_config_url="${ZTP_GIT_REPO%.git}/-/raw/${SITE_CONFIG_PATH}"
  local -a extra_vars=()
  if [[ "${ARM_IBX:-false}" == "true" ]]; then
    python3 - "/var/host_variables/${TARGET_CLUSTER_NAME}/spoke-master0" > "${TEMP_DIR}/bmc.json" <<'PYTHON'
import json
from pathlib import Path
import sys

directory = Path(sys.argv[1])
json.dump({
    field: (directory / field).read_text().rstrip("\n")
    for field in ("bmc_user", "bmc_password")
}, sys.stdout)
PYTHON
    extra_vars=(--extra-vars "@${TEMP_DIR}/bmc.json")
    if [[ "${ARM_IBX_REPLACEMENT:-false}" == true ]]; then
      extra_vars+=(--extra-vars "ibi_http_subdir=${TEMP_DIR##*/}")
    fi
  fi
  cd /eco-ci-cd
  ansible-playbook ./playbooks/ran/ibi-preinstall-stage.yml \
    -i "${INVENTORY_PATH}/build-inventory.py" \
    --limit bastion \
    --extra-vars ibi_preinstall_phase=prepare \
    "${extra_vars[@]}" \
    --extra-vars "ibi_hub_kubeconfig=/home/telcov10n/project/generated/${TARGET_CLUSTER_NAME}/auth/kubeconfig" \
    --extra-vars "ibi_seed_image=${SEED_IMAGE}" \
    --extra-vars "ibi_seed_version=${SEED_VERSION}" \
    --extra-vars "ibi_preinstall_registry=${MIRROR_REGISTRY}" \
    --extra-vars "ibi_site_config_url=${site_config_url}" \
    --extra-vars "ibi_work_dir=${WORK_DIR}" \
    --extra-vars '{"ibi_skip_tls_verify":true}' \
    2>&1 | redact_bastion | tee "${REPORT_DIR}/setup.log"
}

# A second BMH cannot claim the same MAC while the installed host is registered
# in Ironic. Leave SiteConfig and Hive intact so IBBF can preserve their IDs.
release_arm_host() {
  [[ "${TARGET_SPOKE_CLUSTER}" == helix95 && "${TARGET_CLUSTER_NAME}" == kni-qe-133 ]]
  [[ "${ZTP_TARGET_CLUSTERS_PATH}" == "${VERSION}/arm-ibx-target/clusterinstance" ]]
  [[ "$(<"${SHARED_DIR}/ibi-deploymenttypes-exit-code")" =~ ^[01]$ ]]
  ssh -i "${ANSIBLE_PRIVATE_KEY_FILE}" -o BatchMode=yes -o StrictHostKeyChecking=no \
    "${BASTION_USER}@${BASTION_IP}" bash -s -- "${VERSION}" <<'REMOTE'
set -euo pipefail
export KUBECONFIG=/home/telcov10n/project/generated/kni-qe-133/auth/kubeconfig
host=helix95.telcoqe.eng.rdu2.dc.redhat.com
oc -n openshift-gitops get applications.argoproj.io clusters -o json |
  jq -e --arg path "$1/arm-ibx-ibi/clusterinstance" '.spec.source.path == $path and .status.sync.status == "Synced"' >/dev/null
oc -n helix95 get clusterdeployment helix95 -o json |
  jq -e '.spec.installed and .spec.clusterMetadata.clusterID and .spec.clusterMetadata.infraID' >/dev/null
oc -n helix95 get bmh "$host" -o json |
  jq -e '.spec.externallyProvisioned and .spec.bmc.address == "redfish-virtualmedia://10.6.134.58/redfish/v1/Systems/1"' >/dev/null
oc -n helix95 annotate bmh "$host" baremetalhost.metal3.io/detached= --overwrite
oc -n helix95 wait "bmh/$host" --for=jsonpath='{.status.operationalStatus}'=detached --timeout=5m
REMOTE
}

run_preinstall() {
  local playbook_rc=0 console_rc=0 test_rc
  local console_log="${REPORT_DIR}/report/console.log"
  ansible-playbook ./playbooks/ran/ibi-preinstall-stage.yml \
    -i "${INVENTORY_PATH}/build-inventory.py" --limit bastion \
    --extra-vars ibi_preinstall_phase=run \
    --extra-vars "ibi_work_dir=${WORK_DIR} ibi_report_dir=${REPORT_DIR}" \
    2>&1 | redact_bastion | tee "${REPORT_DIR}/execution.log" || playbook_rc=$?

  # The playbook collects artifacts even on failure; retain the full console in Prow.
  if [[ ! -f "$console_log" ]]; then console_log="${REPORT_DIR}/runner.log"; fi
  if [[ -f "$console_log" ]]; then
    redact_bastion < "$console_log" || console_rc=$?
  fi
  test -s "${REPORT_DIR}/execution-exit-code" || return 1
  test_rc=$(<"${REPORT_DIR}/execution-exit-code")
  [[ "$test_rc" =~ ^[0-9]+$ && "$test_rc" -le 255 ]] || return 1
  if (( test_rc != 0 )); then return "$test_rc"; fi
  if (( playbook_rc != 0 )); then return "$playbook_rc"; fi
  return "$console_rc"
}

main() {
  if [[ -f "${SHARED_DIR}/skip.txt" ]]; then
    echo "Skipping IBI target preinstall."
    return 0
  fi

  if [[ "${ARM_IBX_REPLACEMENT:-false}" == true ]]; then
    [[ "${ARM_IBX:-false}" == true && "${IBI_REPLACEMENT_PREINSTALL_ENABLED}" == true && "${IBI_IBBF_ENABLED}" == true ]]
  fi
  cd /eco-ci-cd
  validate_inputs
  restore_target_inventory
  create_work_directories
  configure_ansible
  prepare_launcher
  if [[ "${ARM_IBX_REPLACEMENT:-false}" == true ]]; then
    release_arm_host
  fi
  run_preinstall
  if [[ "${ARM_IBX_REPLACEMENT:-false}" == true ]]; then
    printf '0\n' > "${SHARED_DIR}/arm-ibx-replacement-exit-code"
  fi

  echo "IBI preinstall execution and report collection completed."
}

main "$@"
