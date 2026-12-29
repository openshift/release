#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

read_profile_file() {
  local file="${1}"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

save_cluster_credentials() (
  local cluster_id="$1" kubeconfig_file="$2" cluster_id_file="$3" kubeconfig

  # Keep credential values out of shell tracing and restrict the shared files.
  set +x
  umask 077
  if ! kubeconfig=$(ocm get "/api/clusters_mgmt/v1/clusters/${cluster_id}/credentials" 2>/dev/null \
    | jq -er '.kubeconfig | strings | select(length > 0)'); then
    return 1
  fi
  if ! printf '%s\n' "${cluster_id}" > "${cluster_id_file}" \
    || ! printf '%s\n' "${kubeconfig}" > "${kubeconfig_file}"; then
    rm -f -- "${kubeconfig_file}" "${cluster_id_file}"
    return 1
  fi
)

configure_management_cluster_access() {
  local mc_name="$1" mc_cluster_id
  local mc_kubeconfig="${SHARED_DIR}/hs-mc.kubeconfig"

  printf '%s\n' "${mc_name}" > "${SHARED_DIR}/mc-cluster-name"
  if ! mc_cluster_id=$(ocm get /api/clusters_mgmt/v1/clusters \
    --parameter search="name is '${mc_name}'" \
    | jq -er '.items[0].id | strings | select(length > 0)'); then
    echo "Failed to get the OCM cluster ID for management cluster ${mc_name}"
    return 1
  fi
  if ! save_cluster_credentials "${mc_cluster_id}" "${mc_kubeconfig}" "${SHARED_DIR}/mc-cluster-id"; then
    echo "Failed to save direct management cluster credentials"
    return 1
  fi

  echo "MGMT ClusterName: ${mc_name}"
  echo "MGMT ClusterID: ${mc_cluster_id}"
  echo "MGMT Kubeconfig File: ${mc_kubeconfig}"
}

configure_service_cluster_access() {
  local mc_name="$1" sc_fleet_id sc_cluster_id
  local sc_kubeconfig="${SHARED_DIR}/sc-kubeconfig"

  if [[ -s "${sc_kubeconfig}" ]]; then
    echo "Using the existing service cluster kubeconfig"
    return 0
  fi

  # The management cluster's OSDFM parent identifies the service cluster.
  # Resolve its OCM cluster ID to request credentials.
  if ! sc_fleet_id=$(ocm get /api/osd_fleet_mgmt/v1/management_clusters \
    --parameter search="name='${mc_name}'" --parameter size=1 2>/dev/null \
    | jq -er '.items[0].parent | select(.kind == "ServiceCluster") | .id | strings | select(length > 0)'); then
    echo "WARNING: could not resolve the parent service cluster for ${mc_name}, skipping SC access"
    return 1
  fi
  if ! sc_cluster_id=$(ocm get "/api/osd_fleet_mgmt/v1/service_clusters/${sc_fleet_id}" 2>/dev/null \
    | jq -er '.cluster_management_reference.cluster_id | strings | select(length > 0)'); then
    echo "WARNING: could not resolve the OCM cluster ID for the service cluster, skipping SC access"
    return 1
  fi

  if ! save_cluster_credentials "${sc_cluster_id}" "${sc_kubeconfig}" "${SHARED_DIR}/sc-cluster-id"; then
    echo "WARNING: could not save direct service cluster credentials, skipping SC access"
    return 1
  fi

  echo "Direct service cluster kubeconfig saved"
}

# Log in
OCM_VERSION=$(ocm version)
SSO_CLIENT_ID=$(read_profile_file "sso-client-id")
SSO_CLIENT_SECRET=$(read_profile_file "sso-client-secret")
OCM_TOKEN=$(read_profile_file "ocm-token")
if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
  ocm login --url "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
elif [[ -n "${OCM_TOKEN}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with offline token using ocm cli ${OCM_VERSION}"
  ocm login --url "${OCM_LOGIN_ENV}" --token "${OCM_TOKEN}"
else
  echo "Cannot login! You need to securely supply SSO credentials or an ocm-token!"
  exit 1
fi

# Find the management cluster for this hosted cluster.
HOSTED_CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
MC_NAME=$(ocm get "/api/clusters_mgmt/v1/clusters/${HOSTED_CLUSTER_ID}/provision_shard" | jq -r .management_cluster)
if [[ -z "$MC_NAME" || "$MC_NAME" == "null" ]]; then
  echo "Failed to get the name of the management cluster!"
  exit 1
fi

configure_service_cluster_access "${MC_NAME}" || true
configure_management_cluster_access "${MC_NAME}"
