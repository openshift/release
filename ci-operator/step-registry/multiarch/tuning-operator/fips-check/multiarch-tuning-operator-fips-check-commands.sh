#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

REPORT="${ARTIFACT_DIR}/fips-runtime-check.txt"
FAILED=0

echo "FIPS runtime check on the Multiarch Tuning Operator pods" | tee "${REPORT}"

oc wait pods -n "${MTO_NAMESPACE}" \
  -l control-plane=controller-manager \
  --for=condition=Ready --timeout=5m
oc wait pods -n "${MTO_NAMESPACE}" \
  -l app=enoexec-event-daemon \
  --for=condition=Ready --timeout=5m

# The eNoExecEvent daemon runs one pod per node, so the daemon pods cover every node the operator schedules on.
PODS=$(oc get pods -n "${MTO_NAMESPACE}" -o name \
  -l 'control-plane=controller-manager' \
  --no-headers)
PODS="${PODS} $(oc get pods -n "${MTO_NAMESPACE}" -o name -l 'app=enoexec-event-daemon' --no-headers)"

if [[ -z "${PODS// /}" ]]; then
  echo "ERROR: no Multiarch Tuning Operator pods found in ${MTO_NAMESPACE}" | tee -a "${REPORT}"
  exit 1
fi

for pod in ${PODS}; do
  node=$(oc get "${pod}" -n "${MTO_NAMESPACE}" -o jsonpath='{.spec.nodeName}')
  fips=$(oc exec -n "${MTO_NAMESPACE}" "${pod}" -- cat /proc/sys/crypto/fips_enabled)
  echo "${pod} on ${node}: fips_enabled=${fips}" | tee -a "${REPORT}"
  if [[ "${fips}" != "1" ]]; then
    FAILED=1
  fi
done

if (( FAILED != 0 )); then
  echo "ERROR: the Multiarch Tuning Operator ran on nodes that are not in FIPS mode" | tee -a "${REPORT}"
  exit 1
fi

echo "All Multiarch Tuning Operator pods ran on FIPS-enabled nodes" | tee -a "${REPORT}"
