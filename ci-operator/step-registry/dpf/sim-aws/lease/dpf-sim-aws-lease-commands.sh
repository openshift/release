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

request='{"owner": "openshift-ci", "cluster": "ci", "mode": "host-trusted"}'
count=${DPF_SIM_HOST_COUNT:-1}
[[ $count == 1 || $count == 2 ]]
leases=${SHARED_DIR}/dpf-sim-leases.json
workers=${SHARED_DIR}/dpf-sim-workers.env
printf '[]\n' > "$leases"
: > "$workers"
for ((i=1; i<=count; i++)); do
  echo "Leasing DPU host $i/$count"
  lease=$(api --max-time 120 -X POST -H 'Content-Type: application/json' -d "${request}" localhost/v1/dpus)
  # Save each successful lease before probing it, so failure on a later host
  # cannot erase teardown state for an earlier one.
  tmp=$(mktemp "${SHARED_DIR}/.dpf-sim-leases.XXXXXX")
  jq --slurpfile previous "$leases" '$previous[0] + [.]' <<< "$lease" > "$tmp"
  mv -f "$tmp" "$leases"
  jq '[.[] | del(.bmc_password, .ipmi_password)]' "$leases" > "${ARTIFACT_DIR}/leases.json"
  jq -e --argjson count "$i" 'length==$count and ([.[].id]|unique|length)==$count and
    ([.[].serial]|unique|length)==$count and all(.[]; .mode=="host-trusted" and .host!=null)' "$leases" >/dev/null

  # Match the kubelet by SMBIOS UUID rather than its DHCP-selected name.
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
  jq -r --arg uuid "$uuid" --arg i "$i" '
    "SIM_WORKER_\($i)_NAME=\(("sim-" + .id)|@sh)",
    "SIM_WORKER_\($i)_BMC_IP=\(.ip|@sh)",
    "SIM_WORKER_\($i)_BMC_USER=\(.ipmi_user|@sh)",
    "SIM_WORKER_\($i)_BMC_PASSWORD=\(.ipmi_password|@sh)",
    "SIM_WORKER_\($i)_SYSTEM_UUID=\($uuid|@sh)",
    "SIM_WORKER_\($i)_ROOT_DEVICE=\(.host.root_device|@sh)"' <<< "$lease" >> "$workers"
  jq -r '"  sim-\(.id): DPU \(.serial), state \(.state)"' <<< "$lease"
done
fabric=$(api 'localhost/v1/fabric?cluster=ci')
printf '%s\n' "$fabric"
leaf=$(jq -er .gateway <<< "$fabric")
[[ $leaf =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
[[ $VTEP_CIDR =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]
# VPC route tables send simulator tunnel traffic to this Arm instance. Send it
# on to the simulated leaf, which owns the route to each DPU's VTEP.
ssh "${SSH_OPTS[@]}" "root@${ARM_PUBLIC_IP}" "ip route add ${VTEP_CIDR} via ${leaf} dev mgmt-br" </dev/null
