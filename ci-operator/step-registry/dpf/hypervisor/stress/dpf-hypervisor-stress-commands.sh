#!/bin/bash
set -euo pipefail

echo "=== Verifying cluster access ==="
oc version
oc get nodes -o wide
oc get co

cd /root/dpf-ci
cp "${SHARED_DIR}/.env" .env

echo "Updating .env file"
sed -i -E "s|^KUBECONFIG=.*$|KUBECONFIG=${KUBECONFIG}|" .env
cat .env | grep KUBECONFIG
echo "KUBECONFIG updated successfully"

echo "=== Fetching hosted cluster kubeconfig ==="
ENV_SH_VALIDATION_ONLY=1 source scripts/env.sh
source scripts/utils.sh
ensure_hosted_kubeconfig
echo "Hosted kubeconfig ready: ${HOSTED_KUBECONFIG}"

echo "=== Running DPF Stress Test ==="
datetime_string=$(date +"%Y-%m-%d_%H-%M-%S")

stress_flags="STRESS_DURATION=${STRESS_DURATION}"
[[ -n "${OPENSEARCH_URL}" ]] && stress_flags+=" OPENSEARCH_URL=${OPENSEARCH_URL}"

if make stress ${stress_flags} 2>&1 | tee "log-dpf-stress-${datetime_string}"; then
  echo "Stress Test Passed"
  exit 0
fi

echo "Stress Test Failed"
exit 1
