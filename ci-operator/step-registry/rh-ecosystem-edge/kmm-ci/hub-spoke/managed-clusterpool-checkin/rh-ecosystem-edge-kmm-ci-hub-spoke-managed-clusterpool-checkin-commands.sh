#!/usr/bin/env bash

set -u

log() {
  echo "$(date --iso-8601=seconds)   $*"
}

cleanup_acm_import() {
  local hub_kubeconfig="${KUBECONFIG:-}"
  local spoke_kubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
  local managed_name=""
  local cleanup_rc=0

  if [[ -r "${SHARED_DIR}/managed-cluster-name" ]]; then
    managed_name="$(<"${SHARED_DIR}/managed-cluster-name")"
  fi
  [[ -n "${managed_name}" ]] || return 0

  if [[ ! -r "${SHARED_DIR}/managed-cluster-imported" ]]; then
    log "ACM import was not started; skipping ACM resource cleanup."
    return 0
  fi

  # Remove the ACM agents from the spoke before deleting the ManagedCluster.
  # This prevents the imported cluster from retaining ACM finalizers when the
  # Hive claim is returned to the pool.
  if [[ -r "${spoke_kubeconfig}" ]]; then
    oc --kubeconfig="${spoke_kubeconfig}" delete namespace \
      open-cluster-management-agent-addon \
      open-cluster-management-agent \
      --ignore-not-found --wait=false >/dev/null 2>&1 || cleanup_rc=1
  fi

  if [[ -n "${hub_kubeconfig}" ]]; then
    oc --kubeconfig="${hub_kubeconfig}" delete managedcluster "${managed_name}" \
      --ignore-not-found --wait=false >/dev/null 2>&1 || cleanup_rc=1
    if oc --kubeconfig="${hub_kubeconfig}" get managedcluster "${managed_name}" \
      >/dev/null 2>&1; then
      oc --kubeconfig="${hub_kubeconfig}" wait managedcluster "${managed_name}" \
        --for=delete --timeout="${KMM_ACM_DETACH_TIMEOUT}" >/dev/null 2>&1 || cleanup_rc=1
    fi
    oc --kubeconfig="${hub_kubeconfig}" delete namespace "${managed_name}" \
      --ignore-not-found --wait=false >/dev/null 2>&1 || cleanup_rc=1
  fi

  return "${cleanup_rc}"
}

temp_dir="$(mktemp -d -t kmm-clusterpool-XXXXXX)"
trap 'rm -rf "${temp_dir}"' EXIT
cp "${MAKEFILE}" "${temp_dir}/Makefile" || exit 1
cd "${temp_dir}" || exit 1

token_file="${KMM_CLUSTERPOOL_TOKEN_DIR}/token"
if [[ ! -r "${token_file}" ]]; then
  log "Hosted Management cluster-pool token is not readable: ${token_file}"
  exit 1
fi
export CLUSTERPOOL_HOST_API="${KMM_CLUSTERPOOL_HOST_API}"
export CLUSTERPOOL_HOST_NAMESPACE="${KMM_CLUSTERPOOL_NAMESPACE}"
export CLUSTERPOOL_HOST_PROW_KUBE_SECRET="${CLUSTERPOOL_HOST_PROW_KUBE_SECRET}"
export OC_CLUSTER_URL="${KMM_CLUSTERPOOL_HOST_API}"
OC_CLUSTER_TOKEN="$(<"${token_file}")"
export OC_CLUSTER_TOKEN

cleanup_rc=0
cleanup_acm_import || cleanup_rc=$?

claims_file="${SHARED_DIR}/${CLUSTER_CLAIM_FILE}"
checkin_rc=0
if [[ -r "${claims_file}" ]]; then
  while IFS= read -r claim; do
    [[ -n "${claim}" ]] || continue
    if make clusterpool/checkin CLUSTERPOOL_CLUSTER_CLAIM="${claim}"; then
      log "Checked in cluster claim ${claim}."
    else
      log "Failed to check in cluster claim ${claim}."
      checkin_rc=1
    fi
  done < "${claims_file}"
else
  log "No cluster claim file found; no Hive claim was checked in."
fi

if [[ "${cleanup_rc}" != 0 ]]; then
  log "ACM import cleanup reported an error."
fi
if [[ "${checkin_rc}" != 0 ]]; then
  exit "${checkin_rc}"
fi
exit "${cleanup_rc}"
