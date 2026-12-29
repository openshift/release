#!/bin/bash
set -euo pipefail

echo "=== Verifying cluster access ==="
oc version
oc get nodes -o wide
oc get co

REMOTE_HOST=$(cat "${CLUSTER_PROFILE_DIR}/remote-host")
CLUSTER_NAME=$(cat "${CLUSTER_PROFILE_DIR}/cluster-name")
REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION="/root/${CLUSTER_NAME}/ci/last-openshift-dpf-dir.sh"

echo "Setting up SSH access to DPF hypervisor"
cat "${CLUSTER_PROFILE_DIR}/private-key" | base64 -d > /tmp/id_rsa
echo "" >> /tmp/id_rsa
chmod 600 /tmp/id_rsa

SSH_OPTS="-i /tmp/id_rsa -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=30 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 -o BatchMode=yes"

echo "Testing SSH connection to DPF hypervisor..."
if ssh ${SSH_OPTS} root@${REMOTE_HOST} echo 'SSH connection successful'; then
  echo "SSH setup complete and tested successfully"
else
  echo "ERROR: Failed to connect to DPF hypervisor"
  exit 1
fi

echo "=== Locating last openshift-dpf install dir on hypervisor ==="
scp ${SSH_OPTS} root@${REMOTE_HOST}:${REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION} /tmp

if [ -f /tmp/last-openshift-dpf-dir.sh ]; then
  cat /tmp/last-openshift-dpf-dir.sh
  set -a
  source /tmp/last-openshift-dpf-dir.sh
  set +a
  echo "Last openshift-dpf dir is: '${LAST_OPENSHIFT_DPF}'"
else
  echo "ERROR: Failed to find scp-ed file '/tmp/last-openshift-dpf-dir.sh'"
  exit 1
fi

echo "=== Running DPF Stress Test on hypervisor ==="

stress_flags="STRESS_DURATION=$(printf '%q' "${STRESS_DURATION}")"
[[ -n "${OPENSEARCH_URL}" ]] && stress_flags+=" OPENSEARCH_URL=$(printf '%q' "${OPENSEARCH_URL}")"

if ssh ${SSH_OPTS} root@${REMOTE_HOST} "cd ${LAST_OPENSHIFT_DPF} && make stress ${stress_flags}" 2>&1; then
  echo "Stress Test Passed"
  exit 0
fi

echo "Stress Test Failed"
exit 1
