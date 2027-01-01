#!/bin/bash
set -euo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/init-fn.sh" || true
install_awscli
install_jq
export KUBECONFIG="${SHARED_DIR}/kubeconfig"
export AWS_DEFAULT_REGION
AWS_DEFAULT_REGION=$(cat "${SHARED_DIR}/AWS_REGION" 2>/dev/null || echo "${LEASED_RESOURCE}")
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
VPC_ID=$(cat "${SHARED_DIR}/vpc_id")
INFRA_ID=$(jq -r .infraID "${SHARED_DIR}/metadata.json")
DEVICE=/dev/sdf

# Without a cloud controller the nodes have no provider IDs: find each
# management storage node's instance by IP, before the simulated host joins.
nodes=$(oc get nodes -l node-role.kubernetes.io/worker -o name)
if [[ -z $nodes ]]; then
  infra=$(oc get infrastructure cluster -o json)
  jq -e '.status.controlPlaneTopology == "SingleReplica" and .status.platformStatus.type == "External"' <<< "$infra" >/dev/null
  nodes=$(oc get nodes -l node-role.kubernetes.io/master -o name)
  [[ $nodes == node/* && $nodes != *$'\n'* ]] || { echo 'Expected one External SNO storage node'; exit 1; }
fi
for node in $nodes; do
  ip=$(oc get "${node}" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
  read -r instance zone < <(aws ec2 describe-instances \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=private-ip-address,Values=${ip}" \
    --query 'Reservations[0].Instances[0].[InstanceId,Placement.AvailabilityZone]' --output text)
  if aws ec2 describe-instances --instance-ids "${instance}" \
      --query "Reservations[0].Instances[0].BlockDeviceMappings[?DeviceName=='${DEVICE}']" --output text | grep -q .; then
    echo "${node} (${instance}) already has its volume"
  else
    echo "${node}: ${instance} in ${zone}"
    volume=$(aws ec2 create-volume --availability-zone "${zone}" --size "${DPF_SIM_STORAGE_VOLUME_GB}" \
      --volume-type gp3 --tag-specifications \
      "ResourceType=volume,Tags=[{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned},{Key=Name,Value=${INFRA_ID}-dpf-sim-lvms}]" \
      --query VolumeId --output text)
    aws ec2 wait volume-available --volume-ids "${volume}"
    aws ec2 attach-volume --volume-id "${volume}" --instance-id "${instance}" --device "${DEVICE}" >/dev/null
    aws ec2 wait volume-in-use --volume-ids "${volume}"
    aws ec2 modify-instance-attribute --instance-id "${instance}" \
      --block-device-mappings "[{\"DeviceName\":\"${DEVICE}\",\"Ebs\":{\"DeleteOnTermination\":true}}]"
  fi
  oc label "${node}" dpf-sim/storage=true --overwrite
done

# On Nitro instances the volume is the second NVMe disk.
oc apply -f - <<YAML
apiVersion: lvm.topolvm.io/v1alpha1
kind: LVMCluster
metadata:
  name: lvmcluster
  namespace: openshift-storage
spec:
  storage:
    deviceClasses:
    - name: vg1
      default: true
      deviceSelector:
        paths:
        - /dev/nvme1n1
      nodeSelector:
        nodeSelectorTerms:
        - matchExpressions:
          - key: dpf-sim/storage
            operator: In
            values: ["true"]
      thinPoolConfig:
        name: thin-pool-1
        sizePercent: 90
        overprovisionRatio: 10
YAML
oc wait lvmcluster/lvmcluster -n openshift-storage --for=jsonpath='{.status.state}'=Ready --timeout=20m
oc get storageclass lvms-vg1
