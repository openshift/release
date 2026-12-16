#!/bin/bash
set -euo pipefail
umask 077

[[ -s "${SHARED_DIR}/cluster-id" || -s "${SHARED_DIR}/wif-config-name" ]] || exit 0
scratch=$(mktemp -d)
trap 'rm -rf "${scratch}"' EXIT
export OCM_CONFIG="${scratch}/ocm.json"
export GOOGLE_APPLICATION_CREDENTIALS="${CLUSTER_PROFILE_DIR}/osd-ccs-gcp.json"
if [[ -s "${CLUSTER_PROFILE_DIR}/sso-client-id" && -s "${CLUSTER_PROFILE_DIR}/sso-client-secret" ]]; then
  ocm login --url staging --client-id "$(<"${CLUSTER_PROFILE_DIR}/sso-client-id")" \
    --client-secret "$(<"${CLUSTER_PROFILE_DIR}/sso-client-secret")" >/dev/null
else
  ocm login --url staging --token "$(<"${CLUSTER_PROFILE_DIR}/ocm-token")" >/dev/null
fi


if [[ -s "${SHARED_DIR}/cluster-id" ]]; then
  id=$(<"${SHARED_DIR}/cluster-id")
  base=/api/clusters_mgmt/v1/clusters
  ocm delete "${base}/${id}" >/dev/null
  # A successful empty list confirms deletion even if the API is intermittently unavailable.
  until ocm get "${base}" -p "search=id = '${id}'" | jq -e '.total == 0' >/dev/null; do
    sleep 60
  done
fi
if [[ -s "${SHARED_DIR}/wif-config-name" ]]; then
  ocm gcp delete wif-config "$(<"${SHARED_DIR}/wif-config-name")" >/dev/null 2>&1 || {
    echo "WIF cleanup failed" >&2; exit 1
  }
fi
