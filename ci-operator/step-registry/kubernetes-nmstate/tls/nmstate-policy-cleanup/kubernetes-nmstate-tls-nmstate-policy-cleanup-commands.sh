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
# Delete only the recorded per-run policy; report deletion errors and preserve ownership file on failure
if ! delete_output=$(oc delete networkpolicy "${POLICY_NAME}" -n "${NAMESPACE}" --wait=false 2>&1); then
  if echo "${delete_output}" | grep -qi "not found"; then
    echo "Policy ${POLICY_NAME} not found (already deleted), continuing"
  else
    echo "Failed to delete NetworkPolicy ${POLICY_NAME} in ${NAMESPACE}: ${delete_output}" >&2
    echo "Leaving ownership file ${POLICY_FILE} for inspection; not masking previous scan result but reporting cleanup failure" >&2
    exit 1
  fi
else
  echo "${delete_output}"
  echo "Cleanup done for ${POLICY_NAME}"
fi
# Only remove ownership file on successful delete
rm -f "${POLICY_FILE}" || true
