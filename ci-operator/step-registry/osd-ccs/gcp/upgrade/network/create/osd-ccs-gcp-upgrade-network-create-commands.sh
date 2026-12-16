#!/bin/bash
set -euo pipefail
umask 077

creds="${CLUSTER_PROFILE_DIR}/osd-ccs-gcp.json"
project=$(jq -er '.project_id' "${creds}")
gcloud auth activate-service-account --key-file="${creds}" --quiet >/dev/null 2>&1
gcloud config set project "${project}" --quiet >/dev/null
region=us-east1
network="${NAMESPACE}-${UNIQUE_HASH}-network"
router="${NAMESPACE}-${UNIQUE_HASH}-router"

gcloud compute networks create "${network}" --subnet-mode=custom
touch "${SHARED_DIR}/upgrade-network-created"
gcloud compute networks subnets create "${network}-master" --region="${region}" --network="${network}" --range=10.0.0.0/19 --enable-private-ip-google-access
touch "${SHARED_DIR}/upgrade-master-created"
gcloud compute networks subnets create "${network}-worker" --region="${region}" --network="${network}" --range=10.0.32.0/19 --enable-private-ip-google-access
touch "${SHARED_DIR}/upgrade-worker-created"
gcloud compute routers create "${router}" --region="${region}" --network="${network}"
touch "${SHARED_DIR}/upgrade-router-created"
gcloud compute routers nats create upgrade-nat --region="${region}" --router="${router}" --auto-allocate-nat-external-ips --nat-custom-subnet-ip-ranges="${network}-master,${network}-worker"
printf '%s\n' "${network}" > "${SHARED_DIR}/upgrade-network"
