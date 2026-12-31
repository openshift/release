#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

export CLOUDSDK_PYTHON=python3

# The installer's own "${INFRA_ID}-internal-cluster" rule already allows
# tcp/udp:30000-32767, but only with --source-tags of the node tags, so it
# covers node-to-node traffic only. OTE allocates host ports in that range and
# drives them from the provisioned bastion host, which is not a cluster node,
# so its traffic is dropped. This step adds an equivalent rule whose source is
# the cluster network's own subnets, which is where the bastion lives.
GOOGLE_PROJECT_ID="$(< "${CLUSTER_PROFILE_DIR}/openshift_gcp_project")"
export GCP_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/gce.json"
gcloud auth activate-service-account --key-file="${GCP_SHARED_CREDENTIALS_FILE}"
gcloud config set project "${GOOGLE_PROJECT_ID}"

INFRA_ID=$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureName}')
echo "Infra ID: ${INFRA_ID}"

CLUSTER_NETWORK="${INFRA_ID}-network"

# Scope the source to the subnets of the cluster network rather than 0.0.0.0/0.
# The bastion host is provisioned into the control-plane subnet of this same
# network, so these ranges cover bastion-to-node traffic.
SOURCE_RANGES=$(gcloud compute networks subnets list \
  --filter="network~/${CLUSTER_NETWORK}\$" \
  --format="value(ipCidrRange)" | paste -sd, -)
if [[ -z "${SOURCE_RANGES}" ]]; then
  echo "ERROR: could not find any subnet on network ${CLUSTER_NETWORK}" >&2
  exit 1
fi

# Scope the target to the cluster nodes rather than every instance on the
# network. These are the tags the installer applies to master/worker instances.
TARGET_TAGS="${INFRA_ID}-master,${INFRA_ID}-worker"

echo "Opening 30000-32767 on network ${CLUSTER_NETWORK}"
echo "  source ranges: ${SOURCE_RANGES}"
echo "  target tags:   ${TARGET_TAGS}"
gcloud compute firewall-rules create "${INFRA_ID}-ote-hostports" \
  --network "${CLUSTER_NETWORK}" --direction INGRESS --priority 101 \
  --rules tcp:30000-32767,udp:30000-32767 --action allow \
  --source-ranges "${SOURCE_RANGES}" --target-tags "${TARGET_TAGS}"
