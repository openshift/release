#!/bin/bash
set -euo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-workers.env"
NAMESPACE=dpf-operator-system
deadline=$(( SECONDS + DPF_SIM_SANITY_TIMEOUT_MINUTES * 60 ))

count=${DPF_SIM_HOST_COUNT:-1}
[[ $count == 1 || $count == 2 ]]

host_ready() {
  local ready var=SIM_WORKER_${1}_SYSTEM_UUID
  worker=$(oc get nodes -o json | jq -er --arg uuid "${!var,,}" '
    [.items[] | select((.status.nodeInfo.systemUUID // "" | ascii_downcase) == $uuid) | .metadata.name]
    | select(length == 1) | .[0]') || return 1
  ready=$(oc get node "$worker" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}') || return 1
  echo "Node ${worker}: Ready=${ready:-missing}"
  [[ $ready == True ]]
}

dpu_ready() {
  local dpus
  dpus=$(oc get dpu -n "$NAMESPACE" -o json) || return 1
  jq -r '.items[] | "DPU \(.metadata.name): \(.status.phase // "no phase")"' <<< "$dpus"
  jq -e --arg worker "$worker" '
    [.items[] | select(.spec.dpuNodeName == $worker)]
    | length == 1 and .[0].status.phase == "Ready"' <<< "$dpus" >/dev/null
}

dpudeployment_ready() {
  local ready
  ready=$(oc get dpudeployment dpudeployment -n "${NAMESPACE}" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  echo "DPUDeployment Ready=${ready:-missing}"
  [[ "${ready}" == "True" ]]
}

wait_check() {
  local check=$1
  shift
  echo "== ${check} $*"
  until "$check" "$@"; do
    if (( SECONDS > deadline )); then
      echo "Timed out on ${check}"
      oc get dpu -n "${NAMESPACE}" -o yaml > "${ARTIFACT_DIR}/dpus.yaml" || true
      oc get dpudeployment,dpuservice -A -o yaml > "${ARTIFACT_DIR}/dpudeployments.yaml" || true
      exit 1
    fi
    sleep 30
  done
}
for ((i=1; i<=count; i++)); do
  wait_check host_ready "$i"
  wait_check dpu_ready
done
wait_check dpudeployment_ready
oc get nodes -o wide
oc get dpu,dpuservice -A
echo "The simulated DPUs are Ready"
