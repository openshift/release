#!/bin/bash
set -euo pipefail

AUTH_FILE="/var/run/secrets/gitops-quay-credentials/auth"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

if [[ ! -r "${AUTH_FILE}" ]]; then
  echo "ERROR: Missing Quay credentials at ${AUTH_FILE}"
  exit 1
fi

if ! oc get secret pull-secret -n openshift-config &>/dev/null; then
  echo "ERROR: openshift-config/pull-secret does not exist"
  exit 255
fi

oc get secret pull-secret -n openshift-config \
  --template='{{index .data ".dockerconfigjson" | base64decode}}' \
  > "${TMP_DIR}/cluster.json"

# Disable tracing while handling credentials
[[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
set +x

if ! jq -e -n --rawfile auth "${AUTH_FILE}" \
  --arg reg "${QUAY_REGISTRY}" \
  '($auth | rtrimstr("\n") | gsub("\r"; "")) as $a
   | if ($a | length) == 0 then error("Quay credentials file is empty") else
     {auths: {($reg): {auth: $a, email: ""}}} end' \
  > "${TMP_DIR}/extra.json" 2>/dev/null; then
  echo "ERROR: Quay credentials file is empty or invalid"
  exit 1
fi

jq -s '.[0] * .[1]' "${TMP_DIR}/cluster.json" "${TMP_DIR}/extra.json" \
  > "${TMP_DIR}/merged.json"

$WAS_TRACING && set -x

mcp_condition() {
  local mcp="$1"
  local condition="$2"
  oc get mcp "${mcp}" -o "jsonpath={.status.conditions[?(@.type==\"${condition}\")].status}"
}

# Snapshot MCP conditions before mutating the pull secret so rollout waits require
# post-update evidence rather than a pre-existing converged state.
WORKER_UPDATING_BEFORE=""
WORKER_UPDATED_BEFORE=""
MASTER_UPDATING_BEFORE=""
MASTER_UPDATED_BEFORE=""

if ! MASTER_UPDATING_BEFORE="$(mcp_condition master Updating)"; then
  echo "Failed to read Updating condition for MCP master" >&2
  exit 1
fi
if ! MASTER_UPDATED_BEFORE="$(mcp_condition master Updated)"; then
  echo "Failed to read Updated condition for MCP master" >&2
  exit 1
fi

NUM_WORKERS="$(oc get mcp worker -ojsonpath='{.status.machineCount}')"
if [[ "${NUM_WORKERS}" != "0" ]]; then
  if ! WORKER_UPDATING_BEFORE="$(mcp_condition worker Updating)"; then
    echo "Failed to read Updating condition for MCP worker" >&2
    exit 1
  fi
  if ! WORKER_UPDATED_BEFORE="$(mcp_condition worker Updated)"; then
    echo "Failed to read Updated condition for MCP worker" >&2
    exit 1
  fi
fi

oc set data secret/pull-secret -n openshift-config \
  --from-file=.dockerconfigjson="${TMP_DIR}/merged.json"

wait_for_mcp_rollout() {
  local mcp="$1"
  local updating_before="$2"
  local updated_before="$3"
  local updating updated
  local counter=0
  local observation_seconds=120

  echo "Waiting up to ${observation_seconds}s for MCP ${mcp} to react to pull-secret update..."
  while [[ ${counter} -lt ${observation_seconds} ]]; do
    if ! updating=$(mcp_condition "${mcp}" Updating); then
      echo "Failed to read Updating condition for MCP ${mcp}" >&2
      exit 1
    fi
    if ! updated=$(mcp_condition "${mcp}" Updated); then
      echo "Failed to read Updated condition for MCP ${mcp}" >&2
      exit 1
    fi

    if [[ "${updating}" == "True" && "${updating_before}" != "True" ]]; then
      echo "MCP ${mcp} rollout started (Updating=True after pull-secret update)"
      oc wait "mcp/${mcp}" --for=condition=UPDATED=True --timeout=600s
      return 0
    fi

    if [[ "${updating}" != "${updating_before}" || "${updated}" != "${updated_before}" ]]; then
      echo "MCP ${mcp} conditions changed after pull-secret update; waiting for rollout..."
      oc wait "mcp/${mcp}" --for=condition=UPDATING=True --timeout=300s
      oc wait "mcp/${mcp}" --for=condition=UPDATED=True --timeout=600s
      return 0
    fi

    sleep 5
    counter=$((counter + 5))
  done

  echo "MCP ${mcp} did not show rollout activity during observation; waiting for rollout to start and complete..."
  oc wait "mcp/${mcp}" --for=condition=UPDATING=True --timeout=300s
  oc wait "mcp/${mcp}" --for=condition=UPDATED=True --timeout=600s
}

if [[ "${NUM_WORKERS}" != "0" ]]; then
  wait_for_mcp_rollout worker "${WORKER_UPDATING_BEFORE}" "${WORKER_UPDATED_BEFORE}"
else
  echo "SNO or compact cluster; skipping worker MCP rollout wait"
fi
wait_for_mcp_rollout master "${MASTER_UPDATING_BEFORE}" "${MASTER_UPDATED_BEFORE}"