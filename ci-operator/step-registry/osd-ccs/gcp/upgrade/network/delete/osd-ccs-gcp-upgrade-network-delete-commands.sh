#!/bin/bash
set -euo pipefail
umask 077

[[ -e "${SHARED_DIR}/upgrade-network-created" ]] || exit 0
creds="${CLUSTER_PROFILE_DIR}/osd-ccs-gcp.json"
project=$(jq -er '.project_id' "${creds}")
gcloud auth activate-service-account --key-file="${creds}" --quiet >/dev/null 2>&1
gcloud config set project "${project}" --quiet >/dev/null
region=us-east1
network="${NAMESPACE}-${UNIQUE_HASH}-network"
router="${NAMESPACE}-${UNIQUE_HASH}-router"

# Removing the router also removes its NAT configuration.
if [[ -e "${SHARED_DIR}/upgrade-router-created" ]]; then
  gcloud compute routers delete "${router}" --region="${region}" --quiet
fi
for subnet in master worker; do
  if [[ -e "${SHARED_DIR}/upgrade-${subnet}-created" ]]; then
    gcloud compute networks subnets delete "${network}-${subnet}" --region="${region}" --quiet
  fi
done
gcloud compute networks delete "${network}" --quiet
