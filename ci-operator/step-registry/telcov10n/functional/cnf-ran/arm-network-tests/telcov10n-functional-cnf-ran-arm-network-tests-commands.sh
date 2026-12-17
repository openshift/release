#!/bin/bash
set -euo pipefail

echo "Checking if the job should be skipped..."
if [[ -f "${SHARED_DIR}/skip.txt" ]]; then
  echo "Detected skip.txt file — skipping the job"
  exit 0
fi

INVENTORY_PATH="/eco-ci-cd/inventories/ocp-deployment"
ECO_GOTEST_DIR="/tmp/eco_gotests_network"
SPOKE_KUBECONFIG_PATH="/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/spoke-kubeconfig"

mkdir -p "${INVENTORY_PATH}/group_vars" "${INVENTORY_PATH}/host_vars"
cp "${SHARED_DIR}/all" "${INVENTORY_PATH}/group_vars/all"
cp "${SHARED_DIR}/bastions" "${INVENTORY_PATH}/group_vars/bastions"
cp "${SHARED_DIR}/bastion" "${INVENTORY_PATH}/host_vars/bastion"

SCRATCH=$(mktemp -d)
trap 'rm -rf "${SCRATCH}"' EXIT
install -m 600 /var/group_variables/common/all/ansible_ssh_private_key "${SCRATCH}/ssh_key"

BASTION_IP=$(grep -oP '(?<=ansible_host: ).*' "${INVENTORY_PATH}/host_vars/bastion" | sed "s/'//g")
BASTION_USER=$(grep -oP '(?<=ansible_user: ).*' "${INVENTORY_PATH}/group_vars/all" | sed "s/'//g")
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i "${SCRATCH}/ssh_key")

# Print fixed diagnostic categories because raw remote output can contain
# credentials, private endpoints, and test kubeconfig data.
print_diagnostic() {
  local log="$1"
  if grep -Eqi 'permission denied|unauthorized|authentication required' "${log}"; then
    echo "Diagnostic: permission or authentication failure"
  elif grep -Eqi 'no matching manifest|no image found|manifest unknown' "${log}"; then
    echo "Diagnostic: container image or platform manifest unavailable"
  elif grep -Eqi 'connection refused|connection timed out|could not resolve|no route to host' "${log}"; then
    echo "Diagnostic: network connection or DNS failure"
  elif grep -Eqi 'no such file or directory|command not found' "${log}"; then
    echo "Diagnostic: required file or command unavailable"
  elif grep -Eqi 'undefined variable|is undefined|template error' "${log}"; then
    echo "Diagnostic: Ansible variable or template error"
  fi
}

cd /eco-ci-cd
# The default network client is amd64-only; the TAP pods run on ARM64 workers.
extra_vars="kubeconfig=${SPOKE_KUBECONFIG_PATH} \
  features=cni \
  labels=tap \
  eco_gotest_dir=${ECO_GOTEST_DIR} \
  mirror_registry=${MIRROR_REGISTRY} \
  eco_worker_label=worker \
  report_test_case_tag= \
  report_parameter_tag=parameter \
  report_tc_prefix= \
  additional_test_env_variables='-e ECO_CNF_CORE_NET_TEST_CONTAINER=quay.io/ocp-edge-qe/eco-gotests-network-client:multi-arch'"
if [[ -n "${ECO_GOTESTS_TAG}" ]]; then
  extra_vars+=" eco_gotests_tag=${ECO_GOTESTS_TAG}"
fi

echo "Generate eco-gotests network runner on bastion"
ANSIBLE_LOG="${SCRATCH}/ansible.log"
playbook_rc=0
ansible-playbook ./playbooks/deploy-run-eco-gotests.yaml \
  -i ./inventories/ocp-deployment/build-inventory.py \
  --extra-vars "${extra_vars}" >"${ANSIBLE_LOG}" 2>&1 || playbook_rc=$?
if [[ ${playbook_rc} -ne 0 ]]; then
  echo "ERROR: eco-gotests runner setup failed (exit code ${playbook_rc})"
  print_diagnostic "${ANSIBLE_LOG}" >&2
  exit "${playbook_rc}"
fi

echo "Run eco-gotests network suite on bastion"
# The setup playbook recreates the run directory and the report bind mount.
run_rc=0
RUN_LOG="${SCRATCH}/runner.log"
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" -o ServerAliveInterval=30 -o ServerAliveCountMax=120 \
  "${BASTION_USER}@${BASTION_IP}" \
  "cd ${ECO_GOTEST_DIR} && exec ./eco-gotests-run.sh" >"${RUN_LOG}" 2>&1 || run_rc=$?

if [[ ${run_rc} -ne 0 ]]; then
  print_diagnostic "${RUN_LOG}" >&2
fi

echo "Collect network JUnit reports"
ARTIFACT_SUBDIR="${ARTIFACT_DIR}/junit_eco_gotests_network"
mkdir -p "${ARTIFACT_SUBDIR}"
scp_err="${SCRATCH}/scp.err"
scp_rc=0
scp -r "${SSH_OPTS[@]}" \
  "${BASTION_USER}@${BASTION_IP}:${ECO_GOTEST_DIR}/report/." \
  "${ARTIFACT_SUBDIR}/" >"${scp_err}" 2>&1 || scp_rc=$?
if [[ ${scp_rc} -ne 0 ]]; then
  echo "ERROR: unable to copy network reports from bastion (exit code ${scp_rc})"
  print_diagnostic "${scp_err}" >&2
  if [[ ${run_rc} -ne 0 ]]; then
    exit "${run_rc}"
  fi
  exit 1
fi

if [[ ${run_rc} -ne 0 && ${run_rc} -ne 1 ]]; then
  echo "ERROR: ECO Go launcher or SSH failed (exit code ${run_rc})"
  exit "${run_rc}"
fi

has_test_failures=$(python3 - "${ARTIFACT_SUBDIR}" <<'PY'
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

reports = list(Path(sys.argv[1]).glob("*suite_test_junit.xml"))
if not reports:
    sys.exit("ERROR: eco-gotests network suite produced no JUnit XML")

executed = False
failed = False
for report in reports:
    try:
        root = ET.parse(report).getroot()
    except ET.ParseError as exc:
        sys.exit(f"ERROR: malformed network JUnit XML: {exc}")
    for testcase in root.iter("testcase"):
        executed |= testcase.find("skipped") is None
        failed |= testcase.find("failure") is not None or testcase.find("error") is not None

if not executed:
    sys.exit("ERROR: network JUnit reports contain no non-skipped testcase")
print(str(failed).lower())
PY
)

# Ginkgo exits 1 for a failed run, regardless of the number of failing suites.
# Exit 1 without a recorded failure can also mean invalid runner configuration.
if [[ ${run_rc} -eq 1 && "${has_test_failures}" != "true" ]]; then
  echo "ERROR: ECO Go launcher exited 1 without recording a test failure"
  exit 1
fi

echo "Stage network JUnit reports for the bastion verifier"
# Add network reports without removing PTP verifier XMLs or rerunning its
# reset collector.
stage_err="${SCRATCH}/stage.err"
stage_rc=0
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "${BASTION_USER}@${BASTION_IP}" \
  "sh -ec 'mkdir -p /tmp/eco_gotests_junit; for file in ${ECO_GOTEST_DIR}/report/*suite_test_junit.xml; do
    [ -f \"\$file\" ] || continue
    cp \"\$file\" \"/tmp/eco_gotests_junit/network_cni_tap_\$(basename \"\$file\")\"
  done'" >"${stage_err}" 2>&1 || stage_rc=$?
if [[ ${stage_rc} -ne 0 ]]; then
  if [[ ${stage_rc} -eq 255 ]]; then
    echo "ERROR: SSH transport to the bastion failed while staging network JUnit reports"
  else
    echo "ERROR: staging network JUnit reports failed on the bastion (exit code ${stage_rc})"
  fi
  print_diagnostic "${stage_err}" >&2
  exit 1
fi
echo "Network reports staged for verification"
