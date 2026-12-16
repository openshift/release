#!/bin/bash
set -o nounset
set -o errexit
set -o pipefail

POLICY_FILE="${SHARED_DIR}/nmstate-policy-name"
NAMESPACE="openshift-nmstate"

if [[ ! -f "${POLICY_FILE}" ]]; then
  echo "No policy file ${POLICY_FILE} found, nothing to clean (setup may have failed before creation)"
  exit 0
fi

POLICY_NAME=$(cat "${POLICY_FILE}" | tr -d ' \n')
if [[ -z "${POLICY_NAME}" ]]; then
  echo "Policy file empty, nothing to clean"
  exit 0
fi

echo "Cleaning up per-run NetworkPolicy ${POLICY_NAME} in ${NAMESPACE} (only this policy, preserve scan result)..."
# Delete only the recorded per-run policy, ignore errors, don't mask previous exit code
oc delete networkpolicy "${POLICY_NAME}" -n "${NAMESPACE}" --ignore-not-found --wait=false || true
echo "Cleanup done for ${POLICY_NAME}"
# Remove the file to indicate cleanup done
rm -f "${POLICY_FILE}" || true
