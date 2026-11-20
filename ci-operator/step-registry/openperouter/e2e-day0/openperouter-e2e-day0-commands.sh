#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ openperouter day0 e2e test ************"

echo "DEPLOYMENT_MODE: ${DEPLOYMENT_MODE:-standard}"
echo "DATAPLANE: ${DATAPLANE:-kernel}"

# SHARED_DIR is the CI-provided workspace shared by all steps in the workflow.
# The ofcir-acquire step writes packet-conf.sh there; it defines the leased
# host's IP and SSHOPTS and verifies root SSH access.
# shellcheck source=/dev/null
source "${SHARED_DIR}/packet-conf.sh"

remote_test_script="$(mktemp /tmp/openperouter-caas-test.XXXXXX.sh)"

echo "### Generating remote test script with substituted variables"
cat << REMOTE_TESTS > "${remote_test_script}"
set -euo pipefail

echo "  ===> Waiting for the OpenShift cluster to become available"
export KUBECONFIG="/root/kubeconfig"

request_timeout="--request-timeout=10s"
oc="oc \${request_timeout}"

cluster_json="\$(\${oc} get clusterversion -o json 2>/dev/null || true)"
available="\$(echo "\${cluster_json}" | jq -r '.items[0].status.conditions[] | select(.type=="Available").status' || true)"
progressing="\$(echo "\${cluster_json}" | jq -r '.items[0].status.conditions[] | select(.type=="Progressing").status' || true)"
echo "clusterversion: Available=\${available:-<unset>} Progressing=\${progressing:-<unset>}"

if [[ "\${available}" == "True" && "\${progressing}" == "False" ]]; then
  echo "  ===> OpenShift cluster is ready"
  exit 0
fi

echo "ERROR: OpenShift cluster did not become ready"
exit 1
REMOTE_TESTS

echo "### Copying remote test script to remote host"
scp "${SSHOPTS[@]}" "${remote_test_script}" "root@${IP}:/tmp/openperouter-caas-test.sh"
rm -f "${remote_test_script}"

echo "### Running remote test script"
ssh "${SSHOPTS[@]}" "root@${IP}" bash /tmp/openperouter-caas-test.sh
test_rc="$?"
if [[ "${test_rc}" -ne 0 ]]; then
  echo "### openperouter caas wait FAILED"
fi
exit "${test_rc}"
