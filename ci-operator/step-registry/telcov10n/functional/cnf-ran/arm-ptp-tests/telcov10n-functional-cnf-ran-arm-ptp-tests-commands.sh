#!/bin/bash
set -e
set -o pipefail

echo "Checking if the job should be skipped..."
if [ -f "${SHARED_DIR}/skip.txt" ]; then
  echo "Detected skip.txt file — skipping the job"
  exit 0
fi

INVENTORY_PATH="/eco-ci-cd/inventories/ocp-deployment"

# The inventory is rebuilt from the telcov10n vault mounts — the same source
# hub-deploy processes into SHARED_DIR — so this step does not depend on the
# workflow's pre steps having run in the same job.
process_inventory() {
  local directory="$1"
  local dest_file="$2"

  find "$directory" -type f | while IFS= read -r filename; do
    if [[ $filename == *"secretsync-vault-source-path"* ]]; then
      continue
    fi
    local content
    content=$(cat "$filename")
    local varname
    varname=$(basename "${filename}")
    if [[ "$content" == *$'\n'* ]]; then
      echo "${varname}: |"
      echo "$content" | sed 's/^/  /'
    else
      echo "${varname}: '${content//\'/\'\'}'"
    fi
  done > "${dest_file}"
}

echo "Create group_vars directory"
mkdir -p "${INVENTORY_PATH}/group_vars"

echo "Process common group variables (all, bastions)"
process_inventory /var/group_variables/common/all "${INVENTORY_PATH}/group_vars/all"
process_inventory /var/group_variables/common/bastions "${INVENTORY_PATH}/group_vars/bastions"

echo "Create host_vars directory"
mkdir -p "${INVENTORY_PATH}/host_vars"

echo "Process hub bastion host variables"
process_inventory "/var/host_variables/${CLUSTER_NAME}/bastion" "${INVENTORY_PATH}/host_vars/bastion"

echo "Copy processed inventory files to SHARED_DIR for later steps"
# telcov10n-functional-report re-reads the inventory from SHARED_DIR. The
# vault-processed files carry the Report Portal credentials
# (report_portal_url, report_portal_key) that the image inventory copy
# staged by hub-deploy does not.
cp "${INVENTORY_PATH}/group_vars/all"      "${SHARED_DIR}/all"
cp "${INVENTORY_PATH}/group_vars/bastions" "${SHARED_DIR}/bastions"
cp "${INVENTORY_PATH}/host_vars/bastion"   "${SHARED_DIR}/bastion"

# The spoke kubeconfig lives at this path on the bastion; the step extracts
# it below. The NTO tests step writes the same path when it runs, so the
# extraction is idempotent and the step does not depend on it.
SPOKE_KUBECONFIG_PATH="/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/spoke-kubeconfig"
KUBECONFIG_PATH="/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/kubeconfig"

PROJECT_DIR="/tmp"

echo "Set bastion SSH configuration"
cat /var/group_variables/common/all/ansible_ssh_private_key > "${PROJECT_DIR}/temp_ssh_key"
chmod 600 "${PROJECT_DIR}/temp_ssh_key"
trap 'rm -f "${PROJECT_DIR}/temp_ssh_key"' EXIT

BASTION_IP=$(grep -oP '(?<=ansible_host: ).*' "${INVENTORY_PATH}/host_vars/bastion" | sed "s/'//g")
BASTION_USER=$(grep -oP '(?<=ansible_user: ).*' "${INVENTORY_PATH}/group_vars/all" | sed "s/'//g")

echo "Extract the spoke kubeconfig from the hub ACM on the bastion"
ssh -o ServerAliveInterval=60 \
  -o ServerAliveCountMax=3 \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null "${BASTION_USER}@${BASTION_IP}" \
  -i "${PROJECT_DIR}/temp_ssh_key" \
  "KUBECONFIG=${KUBECONFIG_PATH} oc get secret -n ${SPOKE_CLUSTER_NAME} ${SPOKE_CLUSTER_NAME}-admin-kubeconfig \
  -o jsonpath='{.data.kubeconfig}' | base64 -d > ${SPOKE_KUBECONFIG_PATH} \
  && chmod 600 ${SPOKE_KUBECONFIG_PATH}"

cd /eco-ci-cd

# The spoke is an MNO whose PTP configuration is deployed by ZTP, so the suite
# runs once against it (cycle 0) with no PTP config switching cycles. The
# tested nodes are the ones matching the PtpOperatorConfig daemonNodeSelector
# (the MNO workers). ptp_cycle_configs is passed via a YAML file: an inline
# "ptp_cycle_configs=[]" in the key=value extra-vars string would arrive as
# the literal string "[]" and the run script template fails to render.
printf 'ptp_cycle_configs: []\n' > /tmp/ptp_cycle_configs.yml

echo "Run eco-gotests PTP suite — deploy test script on bastion"
ansible-playbook -vv ./playbooks/ran/deploy-run-eco-gotests-ptp.yaml \
  -i ./inventories/ocp-deployment/build-inventory.py \
  --tags setup \
  --extra-vars "kubeconfig=${SPOKE_KUBECONFIG_PATH} \
    spoke_kubeconfig=${SPOKE_KUBECONFIG_PATH} \
    hub_clusterconfigs_path=/home/telcov10n/project/generated/${CLUSTER_NAME} \
    features=ptp \
    labels='${ECO_GOTESTS_LABELS}' \
    eco_gotest_base_dir=/tmp/eco_gotests_ptp \
    eco_gotests_tag=latest \
    test_timeout=3h \
    mirror_registry=${MIRROR_REGISTRY} \
    pull_container_image=true \
    additional_test_env_variables='-e ECO_TEST_TRACE=true -e ECO_VERBOSE_SCRIPT=true'" \
  --extra-vars "@/tmp/ptp_cycle_configs.yml"

echo "Run eco-gotests PTP suite via generated script on bastion"
ssh -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=120 \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null "${BASTION_USER}@${BASTION_IP}" \
  -i "${PROJECT_DIR}/temp_ssh_key" \
  "cd /tmp/eco_gotests_ptp && ./eco-gotests-ptp-run.sh || true"

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)

# Redact the bastion address from scp/ssh error output before it lands in the
# public build log — keep the rest of the message (e.g. "Connection refused",
# "Permission denied") for debugging.
redact_bastion() {
  local text="$1"
  text="${text//${BASTION_USER}@${BASTION_IP}/<bastion>}"
  text="${text//${BASTION_IP}/<bastion>}"
  printf '%s\n' "${text}"
}

echo "Copy artifact collector to bastion"
# The collector ships in the eco-ci-cd image; copy it to the bastion. Errors
# are redacted because the message may embed the bastion address.
if ! collector_scp=$(scp "${SSH_OPTS[@]}" -i "${PROJECT_DIR}/temp_ssh_key" \
    "/eco-ci-cd/scripts/collect-eco-gotests-artifacts.py" \
    "${BASTION_USER}@${BASTION_IP}:/tmp/collect-eco-gotests-artifacts.py" 2>&1); then
  redact_bastion "${collector_scp}" >&2
  exit 1
fi

# hub-deploy records the hub cluster version in SHARED_DIR earlier in the workflow.
OCP_VERSION="$(cat "${SHARED_DIR}/cluster_version" 2>/dev/null || echo unknown)"
K8S_REPORTER_DIR="/tmp/k8sreporter-${OCP_VERSION}"
# Where the collector stages junit_eco_gotests_<suite>/ dirs, fetched below.
BASTION_ARTIFACTS_DIR="/tmp/eco_gotests_artifacts"
# Where the collector publishes the renamed Ginkgo JUnit for the single
# ptp_0 suite run; passed explicitly to the collector below, which resets
# the dir on every run. telcov10n-functional-cnf-ran-arm-process-junit-reports
# merges it with the NTO reports into the Report Portal upload set.
BASTION_PTP_JUNIT_DIR="/tmp/eco_gotests_junit_ptp"

# ptp_0 is the run dir the test script renders for the single run against the
# ZTP-deployed configuration.
ECO_GOTESTS_ARTIFACT_SUITES="ptp_0"

echo "Run artifact collection on bastion"
# The collector gathers the JUnit XMLs, zips the k8sreporter artifacts into
# the versioned /tmp/k8sreporter-<version> directory that is reset on every
# run, publishes the renamed suite JUnit to ${BASTION_PTP_JUNIT_DIR} and
# stages junit_eco_gotests_<suite>/ dirs for the fetch below.
collect_rc=0
ssh "${SSH_OPTS[@]}" "${BASTION_USER}@${BASTION_IP}" -i "${PROJECT_DIR}/temp_ssh_key" \
  "python3 /tmp/collect-eco-gotests-artifacts.py \
     --suites '${ECO_GOTESTS_ARTIFACT_SUITES}' \
     --junit-dir '${BASTION_PTP_JUNIT_DIR}' \
     --k8s-reporter-dir '${K8S_REPORTER_DIR}'" || collect_rc=$?
if [[ ${collect_rc} -ne 0 ]]; then
  echo "ERROR: artifact collection failed on bastion (exit code ${collect_rc})"
  exit 1
fi

echo "Fetch collected artifacts to CI pod"
mkdir -p "${ARTIFACT_DIR}"
if ! fetch_scp=$(scp -r "${SSH_OPTS[@]}" -i "${PROJECT_DIR}/temp_ssh_key" \
    "${BASTION_USER}@${BASTION_IP}:${BASTION_ARTIFACTS_DIR}/junit_eco_gotests_*" \
    "${ARTIFACT_DIR}/" 2>&1); then
  if grep -q "No such file or directory" <<<"${fetch_scp}"; then
    echo "No staged artifacts to fetch"
  else
    redact_bastion "${fetch_scp}" >&2
    exit 1
  fi
fi

# The JUnit reports are not copied to SHARED_DIR: they exceed the Kubernetes
# secret size limit it is backed by.
# telcov10n-functional-cnf-ran-arm-process-junit-reports merges this step's
# and the NTO step's reports into the upload set and records its directory
# in SHARED_DIR/bastion_junit_report_dir for the report and verify steps.
