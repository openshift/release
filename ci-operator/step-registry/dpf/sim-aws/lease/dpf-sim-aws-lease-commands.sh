#!/bin/bash
set -euo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-ssh-user.sh"

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-hypervisors.env"
ssh_key=$(dpf_sim_ssh_key)
SSH_OPTS=(-i "$ssh_key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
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
  # DHCP can supply a different node name. Join the lease to the Node by
  # SMBIOS UUID, as exported by both Redfish and the kubelet.
  uuid=$(jq -c '{ip, user: .ipmi_user, password: .ipmi_password}' <<< "$lease" |
    ssh "${SSH_OPTS[@]}" "root@${ARM_PUBLIC_IP}" 'bash -c '\''
      set -euo pipefail
      read -r lease
      ip=$(jq -er .ip <<< "$lease")
      auth=$(jq -er "[.user,.password]|join(\":\")" <<< "$lease")
      redfish() { curl -kfSs --max-time 30 --retry 3 --user "$auth" "https://$ip$1"; }
      system=$(redfish /redfish/v1/Systems | jq -er ".Members | select(length == 1) | .[0][\"@odata.id\"]")
      [[ $system == /redfish/v1/Systems/* ]]
      redfish "$system" | jq -er .UUID
    '\''')
  [[ $uuid =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]]
  jq -r --arg n "${n}" --arg uuid "$uuid" '
    "SIM_WORKER_\($n)_NAME=sim-\(.id)",
    "SIM_WORKER_\($n)_BMC_IP=\(.ip)",
    "SIM_WORKER_\($n)_BMC_USER=\(.ipmi_user)",
    "SIM_WORKER_\($n)_BMC_PASSWORD=\(.ipmi_password)",
    "SIM_WORKER_\($n)_BOOT_MAC=\(.host.boot_mac)",
    "SIM_WORKER_\($n)_SYSTEM_UUID=\($uuid)",
    "SIM_WORKER_\($n)_ROOT_DEVICE=\(.host.root_device)"' <<< "${lease}" >> "${workers}"
  jq -r '"  sim-\(.id): BMC \(.ip), boot MAC \(.host.boot_mac), DPU \(.serial), state \(.state)"' <<< "${lease}"
done
jq 'map(del(.bmc_password, .ipmi_password))' "${leases}" > "${ARTIFACT_DIR}/leases.json"
fabric=$(api 'localhost/v1/fabric?cluster=ci')
printf '%s\n' "$fabric"
leaf=$(jq -er .gateway <<< "$fabric")
[[ $leaf =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
[[ $VTEP_CIDR =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]
# VPC route tables send simulator tunnel traffic to this Arm instance. Send it
# on to the simulated leaf, which owns the route to each DPU's VTEP.
ssh "${SSH_OPTS[@]}" "root@${ARM_PUBLIC_IP}" "ip route add ${VTEP_CIDR} via ${leaf} dev mgmt-br" </dev/null
