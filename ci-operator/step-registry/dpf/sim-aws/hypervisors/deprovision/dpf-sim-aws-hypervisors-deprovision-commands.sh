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
  aws ec2 terminate-instances --instance-ids "${instances[@]}" >/dev/null || exit 1
  # The stock waiter gives up after 10 minutes; metal shutdown can take longer.
  deadline=$((SECONDS + 24 * 60))
  while :; do
    states=$(aws ec2 describe-instances --instance-ids "${instances[@]}" \
      --query 'Reservations[].Instances[].[InstanceId,State.Name]' --output text) || exit 1
    if [[ -n $states ]] && awk 'NF != 2 || $2 != "terminated" {bad=1} END {exit (bad || NR != count)}' \
      count="${#instances[@]}" <<< "$states"; then
      break
    fi
    if (( SECONDS >= deadline )); then
      printf 'Timed out waiting for simulator termination:\n%s\n' "$states" >&2
      exit 1
    fi
    sleep 20
  done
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
    if err=$(aws ec2 delete-security-group --group-id "${SG_ID}" 2>&1) || [[ $err == *InvalidGroup.NotFound* ]]; then
      exit 0
    fi
    printf '%s\n' "$err" >&2
    sleep 15
  done
  exit 1
fi
