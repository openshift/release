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

mode=${DPF_DEPLOYMENT_MODE:-host-trusted}
case "$mode" in
  host-trusted|zero-trust) ;;
  *) echo 'Invalid DPF deployment mode' >&2; exit 1 ;;
esac
request=$(jq -cn --arg mode "$mode" '{owner:"openshift-ci",cluster:"ci",mode:$mode}')
echo "Leasing one simulated DPU in ${mode} mode"
lease=$(api -X POST -H 'Content-Type: application/json' -d "${request}" localhost/v1/dpus)
# Keep the existing array format for the manual launcher's lease recovery.
jq '[.]' <<< "$lease" > "${SHARED_DIR}/dpf-sim-leases.json"
jq '[del(.bmc_password, .ipmi_password)]' <<< "$lease" > "${ARTIFACT_DIR}/leases.json"
jq -e --arg mode "$mode" '.mode == $mode' <<< "$lease" >/dev/null

if [[ $mode == zero-trust ]]; then
  # A zero-trust lease has no x86 host VM, but its emulated chassis IPMI
  # and DPU Redfish endpoints share the allocated management address.
  # Preserve the uppercase BlueField serial as reported by Redfish.
  if ! jq -er '
    select(.host == null and (.ip | test("^[0-9]+(\\.[0-9]+){3}$")) and
      (.serial | test("^[A-Za-z0-9-]+$")) and
      all(.bmc_password,.ipmi_user,.ipmi_password; type == "string" and length > 0)) |
    "SIM_DPU_SERIAL=\(.serial|@sh)",
    "SIM_DPU_REDFISH_ADDRESS=\(.ip|@sh)",
    "SIM_DPU_REDFISH_PASSWORD=\(.bmc_password|@sh)",
    "SIM_CHASSIS_IPMI_USER=\(.ipmi_user|@sh)",
    "SIM_CHASSIS_IPMI_PASSWORD=\(.ipmi_password|@sh)"
  ' <<< "$lease" > "${SHARED_DIR}/dpf-sim-zero-trust.env"; then
    rm -f -- "${SHARED_DIR}/dpf-sim-zero-trust.env"
    echo 'Zero-trust lease inventory is missing fields or has an unexpected format' >&2
    exit 1
  fi
  echo 'Zero-trust lease inventory is ready; no x86 VM or worker UUID was requested.'
else
# DHCP can supply a different node name. Match the Node by SMBIOS UUID.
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
jq -r --arg uuid "$uuid" '
  "SIM_WORKER_1_NAME=sim-\(.id)",
  "SIM_WORKER_1_BMC_IP=\(.ip)",
  "SIM_WORKER_1_BMC_USER=\(.ipmi_user)",
  "SIM_WORKER_1_BMC_PASSWORD=\(.ipmi_password)",
  "SIM_WORKER_1_SYSTEM_UUID=\($uuid)",
  "SIM_WORKER_1_ROOT_DEVICE=\(.host.root_device)"' <<< "$lease" > "${SHARED_DIR}/dpf-sim-workers.env"
fi
jq -r '"  sim-\(.id): BMC \(.ip), DPU \(.serial), state \(.state)"' <<< "$lease"
fabric=$(api 'localhost/v1/fabric?cluster=ci')
printf '%s\n' "$fabric"
leaf=$(jq -er .gateway <<< "$fabric")
[[ $leaf =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
[[ $VTEP_CIDR =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]
# VPC route tables send simulator tunnel traffic to this Arm instance. Send it
# on to the simulated leaf, which owns the route to each DPU's VTEP.
ssh "${SSH_OPTS[@]}" "root@${ARM_PUBLIC_IP}" "ip route add ${VTEP_CIDR} via ${leaf} dev mgmt-br" </dev/null
