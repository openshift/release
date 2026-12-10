#!/bin/bash

# ci-operator's step wrapper enables errexit; clear it so a single failed
# probe cannot abort the rest of the diagnostics collection.
set +o errexit
set -o nounset
set -o pipefail

echo "************ vSphere UMLB VM diagnostics gather ************"

# Skip if no external LB was provisioned
if [ ! -f "${SHARED_DIR}/external_lb" ]; then
    echo "No external LB - skipping vSphere diagnostics"
    exit 0
fi

DIAG_DIR="${ARTIFACT_DIR}/vsphere-vm-diagnostics"
mkdir -p "${DIAG_DIR}"

cluster_name="${NAMESPACE}-${UNIQUE_HASH}"
base_domain="${BASE_DOMAIN:-vmc-ci.devcluster.openshift.com}"
api_server_name="api.${cluster_name}.${base_domain}"

# Load vSphere credentials (same pattern as ipi-deprovision-vsphere-lb-external)
# shellcheck source=/dev/null
source "${SHARED_DIR}/govc.sh"
unset SSL_CERT_FILE
unset GOVC_TLS_CA_CERTS

echo "$(date -u --rfc-3339=seconds) - Cluster: ${cluster_name}"
echo "$(date -u --rfc-3339=seconds) - Collecting vCenter VM diagnostics before teardown..."

# 1. List all VMs in the job folder
echo "=== VM Inventory ===" | tee "${DIAG_DIR}/vm-inventory.txt"
VM_LIST=$(govc find . -type m -name "${cluster_name}*" 2>/dev/null) || true
echo "${VM_LIST}" | tee -a "${DIAG_DIR}/vm-inventory.txt"

# 1b. VM power state summary
echo "=== VM Power State Summary ===" | tee "${DIAG_DIR}/vm-power-state.txt"
for vm in ${VM_LIST}; do
    power_state=$(govc vm.info -json "${vm}" 2>/dev/null \
        | python3 -c "
import json,sys
d=json.load(sys.stdin)
vms=d.get('virtualMachines',d.get('VirtualMachines')) or []
print(vms[0].get('runtime',{}).get('powerState','unknown') if vms else 'not-found')
" 2>/dev/null || echo "query-failed")
    echo "  ${vm##*/}: ${power_state}" | tee -a "${DIAG_DIR}/vm-power-state.txt"
done

# 2. Detailed VM info (power state, IP, guest OS, host, resource pool)
echo "=== VM Info ===" | tee "${DIAG_DIR}/vm-info.txt"
for vm in ${VM_LIST}; do
    echo "--- ${vm} ---" | tee -a "${DIAG_DIR}/vm-info.txt"
    # Try text format first
    info_output=$(govc vm.info -e "${vm}" 2>&1) || true
    if [ -n "${info_output}" ]; then
        echo "${info_output}" | tee -a "${DIAG_DIR}/vm-info.txt"
    else
        echo "  (vm.info returned no output - trying JSON)" | tee -a "${DIAG_DIR}/vm-info.txt"
        govc vm.info -json "${vm}" 2>&1 | tee -a "${DIAG_DIR}/vm-info.txt" || true
    fi
done

# 3. VM network adapter details (MAC address, connected state, port group)
echo "=== VM Network Devices ===" | tee "${DIAG_DIR}/vm-network-devices.txt"
for vm in ${VM_LIST}; do
    echo "--- ${vm} ---" | tee -a "${DIAG_DIR}/vm-network-devices.txt"
    govc device.info -vm "${vm}" ethernet-* 2>&1 | tee -a "${DIAG_DIR}/vm-network-devices.txt" || true
done

# 4. VM guest IP addresses (reported by VMware Tools)
echo "=== VM Guest IPs ===" | tee "${DIAG_DIR}/vm-guest-ips.txt"
for vm in ${VM_LIST}; do
    echo "--- ${vm} ---" | tee -a "${DIAG_DIR}/vm-guest-ips.txt"
    govc vm.ip -wait=0s "${vm}" 2>&1 | tee -a "${DIAG_DIR}/vm-guest-ips.txt" || true
done

# 5. Recent vCenter events for the VMs (network changes, reconfigures, etc.)
echo "=== vCenter Events (last 60 min) ===" | tee "${DIAG_DIR}/vcenter-events.txt"
for vm in ${VM_LIST}; do
    echo "--- ${vm} ---" | tee -a "${DIAG_DIR}/vcenter-events.txt"
    govc events "${vm}" 2>&1 | tee -a "${DIAG_DIR}/vcenter-events.txt" || true
done

# 6. Port group and distributed virtual switch info for the network
echo "=== Network / Port Group Info ===" | tee "${DIAG_DIR}/network-info.txt"
if [ -f "${SHARED_DIR}/vsphere_context.sh" ]; then
    # Source context, then re-unset TLS settings (vsphere_context.sh may set vault CA paths)
    # shellcheck source=/dev/null
    source "${SHARED_DIR}/vsphere_context.sh"
    unset SSL_CERT_FILE
    unset GOVC_TLS_CA_CERTS
    govc host.portgroup.info 2>&1 | tee -a "${DIAG_DIR}/network-info.txt" || true
fi

# 7. LB VM specific diagnostics
echo "=== LB VM Diagnostics ===" | tee "${DIAG_DIR}/lb-vm-info.txt"
lb_vm=$(govc find . -type m -name "${cluster_name}-lb" 2>/dev/null | head -1) || true
if [ -n "${lb_vm}" ]; then
    echo "LB VM path: ${lb_vm}" | tee -a "${DIAG_DIR}/lb-vm-info.txt"
    govc vm.info -e "${lb_vm}" 2>&1 | tee -a "${DIAG_DIR}/lb-vm-info.txt" || true
    govc vm.ip -wait=0s "${lb_vm}" 2>&1 | tee -a "${DIAG_DIR}/lb-vm-info.txt" || true
else
    echo "LB VM not found" | tee -a "${DIAG_DIR}/lb-vm-info.txt"
fi

# 8. VIPs and connectivity from CI pod
echo "=== VIP Connectivity Test ===" | tee "${DIAG_DIR}/vip-connectivity.txt"
if [ -f "${SHARED_DIR}/vips.txt" ]; then
    lb_ip=$(head -1 "${SHARED_DIR}/vips.txt")
    echo "LB IP from vips.txt: ${lb_ip}" | tee -a "${DIAG_DIR}/vip-connectivity.txt"

    echo "--- TCP port 6443 (API) ---" | tee -a "${DIAG_DIR}/vip-connectivity.txt"
    (timeout 5 bash -c "echo > /dev/tcp/${lb_ip}/6443" 2>&1 \
        && echo "  Port 6443: OPEN" || echo "  Port 6443: CLOSED/TIMEOUT"
    ) | tee -a "${DIAG_DIR}/vip-connectivity.txt"

    echo "--- TCP port 22623 (MCS) ---" | tee -a "${DIAG_DIR}/vip-connectivity.txt"
    (timeout 5 bash -c "echo > /dev/tcp/${lb_ip}/22623" 2>&1 \
        && echo "  Port 22623: OPEN" || echo "  Port 22623: CLOSED/TIMEOUT"
    ) | tee -a "${DIAG_DIR}/vip-connectivity.txt"

    echo "--- TLS cert on port 6443 (SNI: ${api_server_name}) ---" | tee -a "${DIAG_DIR}/vip-connectivity.txt"
    timeout 5 bash -c "echo | openssl s_client -connect ${lb_ip}:6443 -servername ${api_server_name} 2>&1" \
        | tee -a "${DIAG_DIR}/vip-connectivity.txt" || true

    echo "--- API healthz endpoint ---" | tee -a "${DIAG_DIR}/vip-connectivity.txt"
    curl -sk --connect-timeout 5 --max-time 10 "https://${lb_ip}:6443/healthz" 2>&1 \
        | tee -a "${DIAG_DIR}/vip-connectivity.txt" || true
fi

# 9. Collect VM IPs from terraform state if available
echo "=== Terraform VM IPs ===" | tee "${DIAG_DIR}/terraform-vm-ips.txt"
if [ -f "/usr/local/bin/fix_uid.sh" ]; then
    /usr/local/bin/fix_uid.sh 2>/dev/null || true
fi
if [ -f "${SHARED_DIR}/ssh_config" ]; then
    ssh -o StrictHostKeyChecking=no -F "${SHARED_DIR}/ssh_config" "root@ci_machine" \
        "cd /home/assisted && cat build/terraform/*/terraform.tfstate 2>/dev/null | python3 -c '
import json, sys
state = json.load(sys.stdin)
for r in state.get(\"resources\", []):
    if r.get(\"type\") == \"vsphere_virtual_machine\":
        for inst in r.get(\"instances\", []):
            attrs = inst.get(\"attributes\", {})
            print(\"%s: %s power=%s\" % (attrs.get(\"name\", \"?\"), attrs.get(\"default_ip_address\", \"no-ip\"), attrs.get(\"power_state\", \"?\")))
'" 2>&1 | tee -a "${DIAG_DIR}/terraform-vm-ips.txt" || echo "SSH to ci_machine failed" | tee -a "${DIAG_DIR}/terraform-vm-ips.txt"
fi

# 10. API server certificate SAN analysis
echo "=== API Server Certificate SANs ===" | tee "${DIAG_DIR}/cert-sans.txt"
if [ -f "${SHARED_DIR}/vips.txt" ]; then
    lb_ip=$(head -1 "${SHARED_DIR}/vips.txt")
    echo "Extracting cert SANs from ${lb_ip}:6443 (SNI: ${api_server_name})..." | tee -a "${DIAG_DIR}/cert-sans.txt"
    timeout 5 bash -c "echo | openssl s_client -connect ${lb_ip}:6443 -servername ${api_server_name} 2>/dev/null" \
        | openssl x509 -noout -text 2>/dev/null \
        | grep -A1 "Subject Alternative Name" \
        | tee -a "${DIAG_DIR}/cert-sans.txt" || echo "  Could not extract cert SANs" | tee -a "${DIAG_DIR}/cert-sans.txt"

    # Also show what the kubeconfig server URL is set to
    if [ -f "${SHARED_DIR}/kubeconfig" ]; then
        echo "" | tee -a "${DIAG_DIR}/cert-sans.txt"
        echo "Kubeconfig server URL:" | tee -a "${DIAG_DIR}/cert-sans.txt"
        grep "server:" "${SHARED_DIR}/kubeconfig" 2>/dev/null | head -1 | tee -a "${DIAG_DIR}/cert-sans.txt" || true
    fi
fi

# 11. Direct master node reachability
echo "=== Master Node Reachability ===" | tee "${DIAG_DIR}/master-reachability.txt"
# Guard govc find — unguarded failure previously aborted the step under inherited errexit
master_ips=""
master_vms=$(govc find . -type m -name "${cluster_name}-master*" 2>/dev/null) || true
for vm in ${master_vms}; do
    ip=$(govc vm.ip -wait=0s "${vm}" 2>/dev/null || true)
    if [ -n "${ip}" ]; then
        master_ips="${master_ips} ${ip}"
        echo "  ${vm##*/}: ${ip}" | tee -a "${DIAG_DIR}/master-reachability.txt"
    else
        echo "  ${vm##*/}: no IP available" | tee -a "${DIAG_DIR}/master-reachability.txt"
    fi
done
for ip in ${master_ips}; do
    echo "--- ${ip} ---" | tee -a "${DIAG_DIR}/master-reachability.txt"
    (timeout 3 bash -c "echo > /dev/tcp/${ip}/22" 2>&1 \
        && echo "  SSH (22): OPEN" || echo "  SSH (22): CLOSED/TIMEOUT"
    ) | tee -a "${DIAG_DIR}/master-reachability.txt"
    (timeout 3 bash -c "echo > /dev/tcp/${ip}/6443" 2>&1 \
        && echo "  API (6443): OPEN" || echo "  API (6443): CLOSED/TIMEOUT"
    ) | tee -a "${DIAG_DIR}/master-reachability.txt"
    echo "--- TLS cert via master ${ip} (SNI: ${api_server_name}) ---" | tee -a "${DIAG_DIR}/master-reachability.txt"
    timeout 5 bash -c "echo | openssl s_client -connect ${ip}:6443 -servername ${api_server_name} 2>/dev/null" \
        | openssl x509 -noout -text 2>/dev/null \
        | grep -A1 "Subject Alternative Name" \
        | tee -a "${DIAG_DIR}/master-reachability.txt" || echo "  Could not extract cert SANs" | tee -a "${DIAG_DIR}/master-reachability.txt"
done

# 12. Infrastructure CR (placeholder vs real vCenter values)
echo "=== Infrastructure CR ===" | tee "${DIAG_DIR}/infrastructure-cr.txt"
if [ -f "${SHARED_DIR}/kubeconfig" ]; then
    KUBECONFIG="${SHARED_DIR}/kubeconfig" oc --insecure-skip-tls-verify \
        get infrastructure cluster -o yaml 2>&1 \
        | tee -a "${DIAG_DIR}/infrastructure-cr.txt" || true
fi

# 13. Controller log key lines for quick triage
echo "=== Controller Log Key Events ===" | tee "${DIAG_DIR}/controller-events.txt"
if [ -f "${SHARED_DIR}/kubeconfig" ]; then
    KUBECONFIG="${SHARED_DIR}/kubeconfig" oc --insecure-skip-tls-verify \
        -n assisted-installer logs deploy/assisted-installer-controller 2>/dev/null \
        | grep -E "ready event|error|fatal|waiting for|Hosts status|Sending ready event|Checking if cluster nodes are ready" \
        | tail -50 \
        | tee -a "${DIAG_DIR}/controller-events.txt" || true
fi

# 14. HAProxy reachability via LB VIP port probes
# (govc guest.run needs guest credentials we do not have on the Butane FCOS LB VM)
echo "=== HAProxy State ===" | tee "${DIAG_DIR}/haproxy-state.txt"
if [ -f "${SHARED_DIR}/vips.txt" ]; then
    lb_ip=$(head -1 "${SHARED_DIR}/vips.txt")
    echo "Checking HAProxy backends via port probes on ${lb_ip}:" | tee -a "${DIAG_DIR}/haproxy-state.txt"
    for port in 6443 22623 80 443; do
        (timeout 3 bash -c "echo > /dev/tcp/${lb_ip}/${port}" 2>&1 \
            && echo "  Port ${port}: OPEN" || echo "  Port ${port}: CLOSED/TIMEOUT"
        ) | tee -a "${DIAG_DIR}/haproxy-state.txt"
    done
else
    echo "  vips.txt not found" | tee -a "${DIAG_DIR}/haproxy-state.txt"
fi

echo "$(date -u --rfc-3339=seconds) - vSphere diagnostics collection complete"
echo "Artifacts saved to: ${DIAG_DIR}"
ls -la "${DIAG_DIR}/"
