#!/bin/bash
set -euo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-hypervisors.env"
SSH_OPTS=(-i "${SHARED_DIR}/dpf-sim-ssh-key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o ConnectTimeout=30 -o BatchMode=yes)
api() {
  local remote
  printf -v remote '%q ' curl -sS --fail-with-body "$@"
  ssh "${SSH_OPTS[@]}" "root@${ARM_PUBLIC_IP}" "$remote" </dev/null
}

leases="${SHARED_DIR}/dpf-sim-leases.json"
echo '[]' > "${leases}"
workers="${SHARED_DIR}/dpf-sim-workers.env"
echo "WORKER_COUNT=${DPF_SIM_WORKERS}" > "${workers}"
request='{"owner": "openshift-ci", "cluster": "ci", "mode": "host-trusted"}'
for n in $(seq "${DPF_SIM_WORKERS}"); do
  echo "Leasing DPU host ${n}"
  lease=$(api -X POST -H 'Content-Type: application/json' -d "${request}" localhost/v1/dpus)
  jq --argjson lease "${lease}" '. + [$lease]' "${leases}" > "${leases}.new" && mv "${leases}.new" "${leases}"
  jq -r --arg n "${n}" '
    "SIM_WORKER_\($n)_NAME=sim-\(.id)",
    "SIM_WORKER_\($n)_BMC_IP=\(.ip)",
    "SIM_WORKER_\($n)_BMC_USER=\(.ipmi_user)",
    "SIM_WORKER_\($n)_BMC_PASSWORD=\(.ipmi_password)",
    "SIM_WORKER_\($n)_BOOT_MAC=\(.host.boot_mac)",
    "SIM_WORKER_\($n)_ROOT_DEVICE=\(.host.root_device)"' <<< "${lease}" >> "${workers}"
  jq -r '"  sim-\(.id): BMC \(.ip), boot MAC \(.host.boot_mac), DPU \(.serial), state \(.state)"' <<< "${lease}"
done
jq 'map(del(.bmc_password, .ipmi_password))' "${leases}" > "${ARTIFACT_DIR}/leases.json"
api 'localhost/v1/fabric?cluster=ci'
