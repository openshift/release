#!/bin/bash
set -euo pipefail

# Only a guest cluster built in the account and region leased by a cluster
# profile set (for example openshift-org-aws) needs a zone picked here.
if [[ "${HYPERSHIFT_GUEST_INFRA_OCP_ACCOUNT}" != "true" || -z "${CLUSTER_PROFILE_SET_NAME:-}" ]]; then
  echo "The guest cluster is not built in a leased cluster profile set; nothing to do"
  exit 0
fi

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
if [[ -n "${HYPERSHIFT_CLUSTER_ROLE:-}" ]]; then
  if [[ ! "${HYPERSHIFT_CLUSTER_ROLE}" =~ ^[a-z0-9-]+$ ]]; then
    echo "HYPERSHIFT_CLUSTER_ROLE must contain only lowercase letters, digits, or hyphens" >&2
    exit 1
  fi
  KUBECONFIG="${SHARED_DIR}/management_cluster_kubeconfig_${HYPERSHIFT_CLUSTER_ROLE}"
fi
if [[ ! -s "${KUBECONFIG}" ]]; then
  echo "Management cluster kubeconfig ${KUBECONFIG} is missing or empty" >&2
  exit 1
fi

REGION="${LEASED_RESOURCE}"
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"

# Standard zones only: local and wavelength zones offer instance types too.
zones="$(aws ec2 describe-availability-zones --region "${REGION}" \
  --filters Name=zone-type,Values=availability-zone Name=state,Values=available \
  --query 'AvailabilityZones[].[ZoneName]' --output text | sort -u)"
offered="$(aws ec2 describe-instance-type-offerings --region "${REGION}" \
  --location-type availability-zone \
  --filters Name=instance-type,Values="${HYPERSHIFT_INSTANCE_TYPE}" \
  --query 'InstanceTypeOfferings[].[Location]' --output text | sort -u)"
candidates="$(comm -12 <(echo "${zones}") <(echo "${offered}") | grep -v '^$' || true)"
echo "Zones in ${REGION} that offer ${HYPERSHIFT_INSTANCE_TYPE}: $(tr '\n' ' ' <<<"${candidates}")"

# A nested management cluster runs in the leased account and region: keep the
# zone of its first node. The shared root management cluster runs in another
# account, often in another region, so its zone is kept only when the leased
# region has a zone of that name that offers the instance type.
MGMT_ZONE="$(oc get node -o jsonpath='{.items[0].metadata.labels.topology\.kubernetes\.io/zone}')"
if [[ -n "${MGMT_ZONE}" ]] && grep -qxF "${MGMT_ZONE}" <<<"${candidates}"; then
  zone="${MGMT_ZONE}"
elif [[ -n "${candidates}" ]]; then
  zone="$(head -n1 <<<"${candidates}")"
else
  echo "No zone in ${REGION} offers ${HYPERSHIFT_INSTANCE_TYPE}" >&2
  exit 1
fi

echo "${zone}" > "${SHARED_DIR}/hc_zones"
echo "The guest cluster will be created in ${REGION}, zone ${zone}"
