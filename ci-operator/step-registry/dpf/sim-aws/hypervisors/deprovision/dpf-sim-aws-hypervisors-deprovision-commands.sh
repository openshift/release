#!/bin/bash
set -uo pipefail

ENV_FILE="${SHARED_DIR}/dpf-sim-hypervisors.env"
[[ -f "${ENV_FILE}" ]] || { echo "No hypervisors were launched"; exit 0; }

# shellcheck disable=SC1091
source "${SHARED_DIR}/init-fn.sh" || true
install_awscli

REGION=$(sed -n 's/^REGION=//p' "${ENV_FILE}")
SG_ID=$(sed -n 's/^SG_ID=//p' "${ENV_FILE}")
export AWS_DEFAULT_REGION="${REGION}"
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
mapfile -t instances < <(sed -n 's/^[A-Z0-9]*_INSTANCE_ID=//p' "${ENV_FILE}")

if [[ -f ${SHARED_DIR}/dpf-sim-routes ]]; then
  while read -r table cidr arm; do
    [[ $table =~ ^rtb-[0-9a-f]+$ && $cidr =~ ^[0-9.]+/[0-9]+$ && $arm =~ ^i-[0-9a-f]+$ ]] || continue
    target=$(aws ec2 describe-route-tables --route-table-ids "$table" \
      --query "RouteTables[0].Routes[?DestinationCidrBlock=='$cidr'].InstanceId | [0]" --output text) || continue
    if [[ $target == "$arm" ]]; then
      aws ec2 delete-route --route-table-id "$table" --destination-cidr-block "$cidr"
    fi
  done < "${SHARED_DIR}/dpf-sim-routes"
fi

if [[ ${#instances[@]} -gt 0 ]]; then
  echo "Terminating ${instances[*]}"
  aws ec2 terminate-instances --instance-ids "${instances[@]}" >/dev/null
  aws ec2 wait instance-terminated --instance-ids "${instances[@]}"
fi
if [[ -f "${SHARED_DIR}/dpf-sim-nodeport-rules" ]]; then
  while read -r group rule; do
    if [[ ${group} == sg-* && ${rule} == sgr-* ]]; then
      aws ec2 revoke-security-group-ingress --group-id "${group}" --security-group-rule-ids "${rule}" >/dev/null
    fi
  done < "${SHARED_DIR}/dpf-sim-nodeport-rules"
fi
if [[ -n "${SG_ID}" ]]; then
  echo "Deleting ${SG_ID}"
  for _ in $(seq 10); do
    aws ec2 delete-security-group --group-id "${SG_ID}" && break
    sleep 15
  done
fi
