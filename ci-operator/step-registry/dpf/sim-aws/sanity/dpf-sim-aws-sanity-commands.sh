#!/bin/bash
set -euo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-workers.env"
NAMESPACE=dpf-operator-system
deadline=$(( SECONDS + DPF_SIM_SANITY_TIMEOUT_MINUTES * 60 ))

hosts_ready() {
  local n name ready
  for n in $(seq "${WORKER_COUNT}"); do
    name_var="SIM_WORKER_${n}_NAME"
    name=${!name_var}
    ready=$(oc get node "${name}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    echo "Node ${name}: Ready=${ready:-missing}"
    [[ "${ready}" == "True" ]] || return 1
  done
}

dpus_ready() {
  local dpus ready
  dpus=$(oc get dpu -n "${NAMESPACE}" -o json)
  jq -r '.items[] | "DPU \(.metadata.name): \(.status.phase // "no phase")"' <<< "${dpus}"
  ready=$(jq '[.items[] | select(.status.phase == "Ready")] | length' <<< "${dpus}")
  [[ "${ready}" -ge "${WORKER_COUNT}" ]]
}

dpudeployment_ready() {
  local ready
  ready=$(oc get dpudeployment dpudeployment -n "${NAMESPACE}" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  echo "DPUDeployment Ready=${ready:-missing}"
  [[ "${ready}" == "True" ]]
}

for check in hosts_ready dpus_ready dpudeployment_ready; do
  echo "== ${check}"
  until "${check}"; do
    if (( SECONDS > deadline )); then
      echo "Timed out on ${check}"
      oc get dpu -n "${NAMESPACE}" -o yaml > "${ARTIFACT_DIR}/dpus.yaml" || true
      oc get dpudeployment,dpuservice -A -o yaml > "${ARTIFACT_DIR}/dpudeployments.yaml" || true
      exit 1
    fi
    sleep 30
  done
done
oc get nodes -o wide
oc get dpu,dpuservice -A
echo "The simulated DPUs are Ready"
