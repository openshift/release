#!/bin/bash

set -o errtrace
set -o errexit
set -o pipefail
set -o nounset

bm_namespace="openshift-machine-api"

co_condition() {
  local type="${1}"
  oc get clusteroperator baremetal -o jsonpath="{.status.conditions[?(@.type==\"${type}\")].status}"
}

pods_ready() {
  local pod_data metal3_count ironic_count
  pod_data=$(oc get pods -n "${bm_namespace}" --no-headers 2>/dev/null || true)
  metal3_count=$(echo "${pod_data}" | awk '$1 ~ /^metal3/ && $3 == "Running" {count++} END {print count+0}')
  ironic_count=$(echo "${pod_data}" | awk '$1 ~ /^ironic/ && $3 == "Running" {count++} END {print count+0}')
  echo "Status: Metal3 Running: ${metal3_count}/3 | Ironic Running: ${ironic_count}/3"
  [[ "${metal3_count}" -ge 3 && "${ironic_count}" -ge 3 ]]
}

day2_ready() {
  local bmhost name state node ready found=0 failed=0
  if [[ ! -f "${SHARED_DIR}/hosts.yaml" ]]; then
    echo "hosts.yaml is missing from SHARED_DIR"
    return 1
  fi
  while IFS= read -r bmhost; do
    # shellcheck disable=SC1090
    . <(echo "${bmhost}" | yq e 'to_entries | .[] | (.key + "=\"" + .value + "\"")')
    if [[ "${name}" != *-a-* ]]; then
      continue
    fi
    found=1
    state=$(oc get baremetalhost "${name}" -n "${bm_namespace}" -o jsonpath='{.status.provisioning.state}' 2>/dev/null || true)
    echo "BareMetalHost ${name} state=${state}"
    if [[ "${state}" != "provisioned" ]]; then
      failed=1
      continue
    fi
    node=$(oc get nodes -o name | grep "${name}" | awk -F/ '{print $2}' || true)
    if [[ -z "${node}" ]]; then
      echo "Node for ${name} is missing"
      failed=1
      continue
    fi
    ready=$(oc get node "${node}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
    echo "Node ${node} Ready=${ready}"
    if [[ "${ready}" != "True" ]]; then
      failed=1
    fi
  done < <(yq e -o=j -I=0 '.[]' "${SHARED_DIR}/hosts.yaml")
  if [[ "${found}" -eq 0 ]]; then
    echo "No day-2 hosts matching *-a-* in hosts.yaml"
    return 1
  fi
  [[ "${failed}" -eq 0 ]]
}

checks_ok() {
  local platform platform_type network available degraded disabled progressing available_reason
  platform=$(oc get infrastructure cluster -o jsonpath='{.status.platform}')
  platform_type=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.type}')
  echo "platform=${platform} type=${platform_type}"
  if [[ "${platform}" != "None" || "${platform_type}" != "None" ]]; then
    return 1
  fi
  if ! oc get provisioning provisioning-configuration >/dev/null 2>&1; then
    echo "Provisioning CR provisioning-configuration is missing"
    return 1
  fi
  network=$(oc get provisioning provisioning-configuration -o jsonpath='{.spec.provisioningNetwork}')
  echo "provisioningNetwork=${network}"
  if [[ "${network}" != "Disabled" ]]; then
    return 1
  fi
  available=$(co_condition Available)
  degraded=$(co_condition Degraded)
  disabled=$(co_condition Disabled)
  progressing=$(co_condition Progressing)
  available_reason=$(oc get clusteroperator baremetal -o jsonpath='{.status.conditions[?(@.type=="Available")].reason}')
  echo "baremetal CO Available=${available} (${available_reason}) Progressing=${progressing} Degraded=${degraded} Disabled=${disabled}"
  if [[ "${available}" != "True" || "${available_reason}" != "DeployComplete" || "${progressing}" != "False" || "${degraded}" != "False" || "${disabled}" != "False" ]]; then
    return 1
  fi
  pods_ready || return 1
  day2_ready || return 1
}

echo "--- Post-upgrade platform none checks ---"
ok=0
for ((i = 1; i <= 10; i++)); do
  if checks_ok; then
    ok=1
    break
  fi
  if [[ "${i}" -lt 10 ]]; then
    echo "Checks are not passing yet. Retrying in 30s... (${i}/10)"
    sleep 30
  fi
done

echo "--- ClusterOperator baremetal ---"
oc get clusteroperator baremetal -o yaml
echo "--- Pods ---"
oc get pods -n "${bm_namespace}" -o wide
echo "--- BareMetalHosts ---"
oc get baremetalhost -n "${bm_namespace}"

if [[ "${ok}" -ne 1 ]]; then
  echo "Platform none upgrade checks failed"
  exit 1
fi
echo "Platform none upgrade checks passed"
