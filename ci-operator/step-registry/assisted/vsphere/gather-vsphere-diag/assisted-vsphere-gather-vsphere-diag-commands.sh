#!/bin/bash

set -o nounset
set -o pipefail
# NOTE: do NOT set -o errexit - we want to collect as much as possible
# even if individual commands fail

echo "************ vSphere UMLB VM diagnostics gather ************"

# Skip if no external LB was provisioned
if [ ! -f "${SHARED_DIR}/external_lb" ]; then
    echo "No external LB - skipping vSphere diagnostics"
    exit 0
fi

DIAG_DIR="${ARTIFACT_DIR}/vsphere-vm-diagnostics"
mkdir -p "${DIAG_DIR}"

cluster_name="${NAMESPACE}-${UNIQUE_HASH}"

# Load vSphere credentials (same pattern as ipi-deprovision-vsphere-lb-external)
# shellcheck source=/dev/null
source "${SHARED_DIR}/govc.sh"
unset SSL_CERT_FILE
unset GOVC_TLS_CA_CERTS

echo "$(date -u --rfc-3339=seconds) - Cluster: ${cluster_name}"
echo "$(date -u --rfc-3339=seconds) - Collecting vCenter VM diagnostics before teardown..."

# 1. List all VMs in the job folder
echo "=== VM Inventory ===" | tee "${DIAG_DIR}/vm-inventory.txt"
govc find . -type m -name "${cluster_name}*" 2>&1 | tee -a "${DIAG_DIR}/vm-inventory.txt" || true

# 2. Detailed VM info (power state, IP, guest OS, host, resource pool)
echo "=== VM Info ===" | tee "${DIAG_DIR}/vm-info.txt"
for vm in $(govc find . -type m -name "${cluster_name}*" 2>/dev/null); do
    echo "--- ${vm} ---" | tee -a "${DIAG_DIR}/vm-info.txt"
    govc vm.info -e "${vm}" 2>&1 | tee -a "${DIAG_DIR}/vm-info.txt" || true
done

# 3. VM network adapter details (MAC address, connected state, port group)
echo "=== VM Network Devices ===" | tee "${DIAG_DIR}/vm-network-devices.txt"
for vm in $(govc find . -type m -name "${cluster_name}*" 2>/dev/null); do
    echo "--- ${vm} ---" | tee -a "${DIAG_DIR}/vm-network-devices.txt"
    govc device.info -vm "${vm}" ethernet-* 2>&1 | tee -a "${DIAG_DIR}/vm-network-devices.txt" || true
done

# 4. VM guest networking info (IP addresses reported by VMware Tools)
echo "=== VM Guest Info ===" | tee "${DIAG_DIR}/vm-guest-info.txt"
for vm in $(govc find . -type m -name "${cluster_name}*" 2>/dev/null); do
    echo "--- ${vm} ---" | tee -a "${DIAG_DIR}/vm-guest-info.txt"
    govc guest.net "${vm}" 2>&1 | tee -a "${DIAG_DIR}/vm-guest-info.txt" || true
done

# 5. Recent vCenter events for the VMs (network changes, reconfigures, etc.)
echo "=== vCenter Events (last 60 min) ===" | tee "${DIAG_DIR}/vcenter-events.txt"
for vm in $(govc find . -type m -name "${cluster_name}*" 2>/dev/null); do
    echo "--- ${vm} ---" | tee -a "${DIAG_DIR}/vcenter-events.txt"
    govc events "${vm}" 2>&1 | tee -a "${DIAG_DIR}/vcenter-events.txt" || true
done

# 6. Port group and distributed virtual switch info for the network
echo "=== Network / Port Group Info ===" | tee "${DIAG_DIR}/network-info.txt"
if [ -f "${SHARED_DIR}/vsphere_context.sh" ]; then
    # shellcheck source=/dev/null
    source "${SHARED_DIR}/vsphere_context.sh"
    govc host.portgroup.info 2>&1 | tee -a "${DIAG_DIR}/network-info.txt" || true
fi

# 7. LB VM diagnostics (is the LB itself still up?)
LB_VMNAME="${cluster_name}-lb"
echo "=== LB VM Info ===" | tee "${DIAG_DIR}/lb-vm-info.txt"
govc vm.info -e "${LB_VMNAME}" 2>&1 | tee -a "${DIAG_DIR}/lb-vm-info.txt" || true
govc guest.net "${LB_VMNAME}" 2>&1 | tee -a "${DIAG_DIR}/lb-vm-info.txt" || true

# 8. VIPs and connectivity from CI pod
echo "=== VIP Connectivity Test ===" | tee "${DIAG_DIR}/vip-connectivity.txt"
if [ -f "${SHARED_DIR}/vips.txt" ]; then
    lb_ip=$(head -1 "${SHARED_DIR}/vips.txt")
    echo "LB IP from vips.txt: ${lb_ip}" | tee -a "${DIAG_DIR}/vip-connectivity.txt"
    echo "--- Ping LB IP ---" | tee -a "${DIAG_DIR}/vip-connectivity.txt"
    ping -c 3 -W 5 "${lb_ip}" 2>&1 | tee -a "${DIAG_DIR}/vip-connectivity.txt" || true
    echo "--- Port 6443 test ---" | tee -a "${DIAG_DIR}/vip-connectivity.txt"
    timeout 5 bash -c "echo | openssl s_client -connect ${lb_ip}:6443 2>&1" | tee -a "${DIAG_DIR}/vip-connectivity.txt" || true
fi

# 9. Collect VM IPs from terraform state if available
echo "=== Terraform VM IPs ===" | tee "${DIAG_DIR}/terraform-vm-ips.txt"
ssh -F "${SHARED_DIR}/ssh_config" "root@ci_machine" \
    "cd /home/assisted && cat build/terraform/*/terraform.tfstate 2>/dev/null | python3 -m json.tool" \
    2>&1 | tee -a "${DIAG_DIR}/terraform-vm-ips.txt" || true

echo "$(date -u --rfc-3339=seconds) - vSphere diagnostics collection complete"
echo "Artifacts saved to: ${DIAG_DIR}"
ls -la "${DIAG_DIR}/"
