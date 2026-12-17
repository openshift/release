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

mcp_configuration() {
  local mcp="$1"
  oc get mcp "${mcp}" -o jsonpath='{.status.configuration.name}'
}

# True when the rendered MachineConfig's kubelet pull secret contains the merged registry auth.
rendered_config_has_merged_auth() {
  local mc="$1"
  local machine_config
  machine_config=$(oc get mc "${mc}" -o json 2>/dev/null) || return 1
  jq -e --arg reg "${QUAY_REGISTRY}" --slurpfile merged "${TMP_DIR}/merged.json" '
    ($merged[0].auths[$reg].auth) as $expected
    | if ($expected | type) != "string" or $expected == "" then false
      else
        any(
          .spec.config.storage.files[]?;
          .path == "/var/lib/kubelet/config.json"
          and ((.contents.source // "") | contains(";base64,"))
          and (
            try (
              (.contents.source | split(",")[1] | @base64d | fromjson | .auths[$reg].auth) == $expected
            ) catch false
          )
        )
      end
  ' <<< "${machine_config}" >/dev/null 2>&1
}

# Snapshot the rendered configuration before mutating the pull secret so a later
# rollout must be a new MachineConfig that actually contains the merged credentials.
WORKER_CONFIG_BEFORE=""
MASTER_CONFIG_BEFORE=""

if ! MASTER_CONFIG_BEFORE="$(mcp_configuration master)"; then
  echo "Failed to read configuration for MCP master" >&2
  exit 1
fi

NUM_WORKERS="$(oc get mcp worker -ojsonpath='{.status.machineCount}')"
if [[ "${NUM_WORKERS}" != "0" ]]; then
  if ! WORKER_CONFIG_BEFORE="$(mcp_configuration worker)"; then
    echo "Failed to read configuration for MCP worker" >&2
    exit 1
  fi
fi

oc set data secret/pull-secret -n openshift-config \
  --from-file=.dockerconfigjson="${TMP_DIR}/merged.json"

wait_for_mcp_rollout() {
  local mcp="$1"
  local config_before="$2"
  local updating updated config_now
  local counter=0
  # 120s observation + 300s for Updating=True + 600s for Updated=True.
  local timeout_seconds=1020

  read_mcp_status() {
    if ! updating=$(mcp_condition "${mcp}" Updating); then
      echo "Failed to read Updating condition for MCP ${mcp}" >&2
      exit 1
    fi
    if ! updated=$(mcp_condition "${mcp}" Updated); then
      echo "Failed to read Updated condition for MCP ${mcp}" >&2
      exit 1
    fi
    if ! config_now=$(mcp_configuration "${mcp}"); then
      echo "Failed to read configuration for MCP ${mcp}" >&2
      exit 1
    fi
  }

  # Succeed only when this pool is converged on a new rendered config that
  # contains the merged pull-secret credentials. A different MachineConfig
  # rollout does not count.
  pull_secret_config_applied() {
    [[ -n "${config_now}" && "${config_now}" != "${config_before}" \
      && "${updating}" == "False" && "${updated}" == "True" ]] || return 1
    rendered_config_has_merged_auth "${config_now}"
  }

  echo "Waiting up to ${timeout_seconds}s for MCP ${mcp} to apply the merged pull secret..."
  while [[ ${counter} -lt ${timeout_seconds} ]]; do
    read_mcp_status
    if pull_secret_config_applied; then
      echo "MCP ${mcp} applied pull-secret configuration (${config_now})"
      return 0
    fi
    sleep 5
    counter=$((counter + 5))
  done

  echo "ERROR: MCP ${mcp} did not converge on a configuration containing the merged pull secret" >&2
  exit 1
}

if [[ "${NUM_WORKERS}" != "0" ]]; then
  wait_for_mcp_rollout worker "${WORKER_CONFIG_BEFORE}"
else
  echo "SNO or compact cluster; skipping worker MCP rollout wait"
fi
wait_for_mcp_rollout master "${MASTER_CONFIG_BEFORE}"