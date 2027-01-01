#!/bin/bash
set -e
set -o pipefail

PROJECT_DIR=/tmp

echo "Set CLUSTER_NAME env var"
if [[ -f "${SHARED_DIR}/cluster_name" ]]; then
    CLUSTER_NAME=$(cat "${SHARED_DIR}/cluster_name")
fi
export CLUSTER_NAME=${CLUSTER_NAME}
echo CLUSTER_NAME="${CLUSTER_NAME}"

echo "Set bastion ssh configuration"
cat /var/group_variables/common/all/ansible_ssh_private_key > $PROJECT_DIR/temp_ssh_key
chmod 600 $PROJECT_DIR/temp_ssh_key
BASTION_IP=$(cat /var/host_variables/"${CLUSTER_NAME}"/bastion/ansible_host)
BASTION_USER=$(cat /var/group_variables/common/all/ansible_user)

echo "Create artifacts directory"
mkdir "${PROJECT_DIR}"/artifacts

echo "Store content from phase 1 run in SHARED_DIR"
scp -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i /tmp/temp_ssh_key "${BASTION_USER}@${BASTION_IP}":~/build-artifiacts/* "${PROJECT_DIR}"/artifacts/

echo "Gather inventory files"
for file in "${PROJECT_DIR}"/artifacts/*; do
  [[ "$file" == *.xml ]] && continue
  cp "${file}" "${SHARED_DIR}"/
done

echo "Copy reports for reporter step"
cp "${PROJECT_DIR}"/artifacts/report_*.xml "${SHARED_DIR}"/
cp "${PROJECT_DIR}"/artifacts/junit_*.xml "${SHARED_DIR}"/

mkdir "${ARTIFACT_DIR}/junit"
for file in "${PROJECT_DIR}"/artifacts/*.xml; do
  [[ $(basename "$file") == "report_polarion.xml" ]] && continue
  echo "${file}"
  cp "${file}" "${ARTIFACT_DIR}"/junit/
done

if [[ -n "${JUNIT_REPORT_DIR_FILE:-}" ]]; then
  trap 'rm -f -- "${PROJECT_DIR}/temp_ssh_key"' EXIT
  [[ "${BUILD_ID:-}" =~ ^[0-9]+$ ]] || {
    echo "A numeric BUILD_ID is required for networking reports." >&2
    exit 1
  }
  [[ "${JUNIT_REPORT_DIR_FILE}" == "bastion_junit_report_dir" ]] || {
    echo "JUNIT_REPORT_DIR_FILE must be bastion_junit_report_dir." >&2
    exit 1
  }

  marker="${SHARED_DIR}/${JUNIT_REPORT_DIR_FILE}"
  rm -f -- "${marker}"

  # Keep the legacy Polarion inputs above; stage raw JUnit separately.
  report_dir=$(
    ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -i "${PROJECT_DIR}/temp_ssh_key" "${BASTION_USER}@${BASTION_IP}" \
      bash -s -- "${BUILD_ID}" <<'REMOTE'
set -euo pipefail
umask 077
shopt -s nullglob

cache="${HOME}/build-artifiacts"
downstream_reports=()
for source in "${cache}"/*_suite_test.xml; do
  [[ "${source##*/}" == report_* ]] && continue
  downstream_reports+=("${source}")
done
if (( ${#downstream_reports[@]} == 0 )); then
  echo "No phase1 downstream raw *_suite_test.xml reports found." >&2
  exit 1
fi

report_dir=$(mktemp -d "/tmp/cnf-network-junit-${1}.XXXXXX")
trap 'rm -rf -- "${report_dir}"' EXIT

for source in \
  "${cache}/junit_nmd_report.xml" \
  "${cache}/junit_test-result.xml" \
  "${downstream_reports[@]}"; do
  [[ -s "${source}" ]] || {
    echo "Missing or empty phase1 report: ${source##*/}" >&2
    exit 1
  }
  cp -- "${source}" "${report_dir}/phase1_${source##*/}"
done

printf '%s\n' "${report_dir}"
trap - EXIT
REMOTE
  )

  [[ "${report_dir}" =~ ^/tmp/cnf-network-junit-${BUILD_ID}\.[[:alnum:]]{6}$ ]] || {
    echo "Invalid current-build networking report directory." >&2
    exit 1
  }
  printf '%s\n' "${report_dir}" > "${marker}"
fi
