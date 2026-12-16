#!/bin/bash
set -euo pipefail
umask 077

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


source_version=$(ocm list versions --channel-group stable | awk '/^4\.22\.[0-9]+$/ {print}' | sort -V | tail -1)
[[ -n "${source_version}" ]] || { echo "No installable stable 4.22 release" >&2; exit 1; }
network=$(<"${SHARED_DIR}/upgrade-network")
suffix=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
project=$(jq -er '.project_id' "${GOOGLE_APPLICATION_CREDENTIALS}")
wif_name="ci-wif-${suffix}"
# OCM limits the role prefix to eight alphanumeric characters.
ocm gcp create wif-config --project "${project}" --name "${wif_name}" --version 4.22 --role-prefix "c${suffix:0:7}" >/dev/null 2>&1 || {
  echo "WIF creation failed" >&2; exit 1
}
printf '%s' "${wif_name}" > "${SHARED_DIR}/wif-config-name"
wif=$(ocm gcp describe wif-config "${wif_name}" | awk '$1 == "ID:" {print $2}')
[[ -n "${wif}" ]] || { echo "WIF ID missing" >&2; exit 1; }
printf '%s' "${wif}" > "${SHARED_DIR}/wif-config-id"

rc=0
ocm create cluster "ci-gcp-${suffix}" --provider gcp --ccs --wif-config "${wif}" \
  --version "${source_version}" --channel-group stable --region us-east1 \
  --vpc-name "${network}" --control-plane-subnet "${network}-master" --compute-subnet "${network}-worker" \
  --machine-cidr 10.0.0.0/16 --compute-nodes 2 --compute-machine-type custom-4-16384 \
  > "${scratch}/create" || rc=$?
# OCM can print the ID before reporting an error. Let teardown use it.
id=$(awk '$1 == "ID:" {print $2; exit}' "${scratch}/create")
if [[ -n "${id}" ]]; then printf '%s' "${id}" > "${SHARED_DIR}/cluster-id"; fi
(( rc == 0 )) || exit "${rc}"
[[ -n "${id}" ]] || { echo "Cluster create returned no ID" >&2; exit 1; }
until (( SECONDS >= 7200 )); do
  state=$(ocm get "/api/clusters_mgmt/v1/clusters/${id}" | jq -er '.state')
  echo "Cluster state: ${state}"
  case "${state}" in
    ready) exit 0 ;;
    error|uninstalling) exit 1 ;;
  esac
  sleep 60
done
echo "Timed out waiting for the source cluster" >&2
exit 1
