#!/bin/bash
set -e
set -o pipefail

echo "Checking if the job should be skipped..."
if [ -f "${SHARED_DIR}/skip.txt" ]; then
  echo "Detected skip.txt file — skipping the job"
  exit 0
fi

PROJECT_DIR="/tmp"

echo "Set bastion SSH configuration"
cat /var/group_variables/common/all/ansible_ssh_private_key > "${PROJECT_DIR}/temp_ssh_key"
chmod 600 "${PROJECT_DIR}/temp_ssh_key"
trap 'rm -f "${PROJECT_DIR}/temp_ssh_key"' EXIT

BASTION_IP=$(sed "s/'//g" "/var/host_variables/${CLUSTER_NAME}/bastion/ansible_host")
BASTION_USER=$(sed "s/'//g" /var/group_variables/common/all/ansible_user)

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)

# Redact the bastion address from ssh error output before it lands in the
# public build log — keep the rest of the message for debugging.
redact_bastion() {
  local text="$1"
  text="${text//${BASTION_USER}@${BASTION_IP}/<bastion>}"
  text="${text//${BASTION_IP}/<bastion>}"
  printf '%s\n' "${text}"
}

# Merge the PTP (${PTP_JUNIT_DIR}) and NTO (${NTO_JUNIT_DIR}) JUnit reports
# into the upload set recorded in SHARED_DIR/bastion_junit_report_dir for
# the report and verify steps. The PTP report is relabelled to
# ${PTP_SUITE_LABEL} for Report Portal and must exist — the lane goes red
# when its primary suite never reported. The NTO reports are copied only
# after the NTO step marked a complete publish (.published); a failed
# copy fails the step.
if ! merge_out=$(ssh "${SSH_OPTS[@]}" "${BASTION_USER}@${BASTION_IP}" -i "${PROJECT_DIR}/temp_ssh_key" \
    "rm -rf '${UPLOAD_JUNIT_DIR}' && mkdir -p '${UPLOAD_JUNIT_DIR}' \
     && sed -e 's/testsuites name=\"[^\"]*\"/testsuites name=\"${PTP_SUITE_LABEL}\"/g' \
            -e 's/testsuite name=\"[^\"]*\"/testsuite name=\"${PTP_SUITE_LABEL}\"/g' \
            '${PTP_JUNIT_DIR}'/*.xml > '${UPLOAD_JUNIT_DIR}/${PTP_SUITE_REPORT}' \
     && if [ -f '${NTO_JUNIT_DIR}/.published' ]; \
        then cp '${NTO_JUNIT_DIR}'/*.xml '${UPLOAD_JUNIT_DIR}/'; fi" 2>&1); then
  redact_bastion "${merge_out}" >&2
  echo "ERROR: failed to prepare the Report Portal upload directory on the bastion"
  exit 1
fi

# The reports stay on the bastion: they exceed the SHARED_DIR Kubernetes
# secret size limit. Only their directory is recorded.
printf '%s\n' "${UPLOAD_JUNIT_DIR}" > "${SHARED_DIR}/bastion_junit_report_dir"
