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

echo "### Generating remote test script"
cat << 'REMOTE_TESTS' > "${remote_test_script}"
set -euo pipefail

export KUBECONFIG="/root/kubeconfig"

echo "  ===> Extracting openshift-tests from the installed release"
# Setup copies the cluster pull secret to this path on the remote host.
export REGISTRY_AUTH_FILE="/opt/pull_secret.json"
release_image="$(oc --request-timeout=10s get clusterversion version -o jsonpath='{.status.desired.image}')"
if [[ -z "${release_image}" ]]; then
  echo "ERROR: Could not determine the installed OpenShift release image" >&2
  exit 1
fi
tests_image="$(oc adm release info --registry-config="${REGISTRY_AUTH_FILE}" --image-for=tests "${release_image}")"
tests_dir="$(mktemp -d)"
trap 'rm -rf -- "${tests_dir}"' EXIT
oc image extract --registry-config="${REGISTRY_AUTH_FILE}" --path="/usr/bin/openshift-tests:${tests_dir}" "${tests_image}"
chmod +x "${tests_dir}/openshift-tests"

echo "  ===> Selecting the following OpenShift minimal conformance tests"
"${tests_dir}/openshift-tests" run openshift/conformance/parallel --dry-run 2>/dev/null \
  | grep 'parallel/minimal' \
  > /tmp/minimal_tests.txt
cat /tmp/minimal_tests.txt

echo "  ===> Running tests"
"${tests_dir}/openshift-tests" run -f /tmp/minimal_tests.txt
REMOTE_TESTS

echo "### Copying remote test script to remote host"
scp "${SSHOPTS[@]}" "${remote_test_script}" "root@${IP}:/tmp/openperouter-caas-test.sh"
rm -f "${remote_test_script}"

echo "### Running remote test script"
ssh "${SSHOPTS[@]}" "root@${IP}" bash /tmp/openperouter-caas-test.sh
test_rc="$?"
if [[ "${test_rc}" -ne 0 ]]; then
  ssh "${SSHOPTS[@]}" "root@${IP}" journalctl --since "2 minutes ago" | cat
  echo "### openperouter day0 e2e FAILED"
fi
exit "${test_rc}"
