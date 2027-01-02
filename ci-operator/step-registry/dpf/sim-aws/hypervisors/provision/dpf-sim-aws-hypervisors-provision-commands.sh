#!/bin/bash
set -euo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/init-fn.sh" || true
install_awscli
install_jq

REGION=$(cat "${SHARED_DIR}/AWS_REGION" 2>/dev/null || echo "${LEASED_RESOURCE}")
export AWS_DEFAULT_REGION="${REGION}"
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
VPC_ID=$(cat "${SHARED_DIR}/vpc_id")
INFRA_ID=$(jq -r .infraID "${SHARED_DIR}/metadata.json")
VPC_CIDR=$(aws ec2 describe-vpcs --vpc-ids "${VPC_ID}" --query 'Vpcs[0].CidrBlock' --output text)
CLUSTER_TAG="Key=kubernetes.io/cluster/${INFRA_ID},Value=owned"
ENV_FILE="${SHARED_DIR}/dpf-sim-hypervisors.env"
echo "VPC ${VPC_ID} (${VPC_CIDR}) of ${INFRA_ID} in ${REGION}"

record() {
  echo "$1=$2" >> "${ENV_FILE}"
}
: > "${ENV_FILE}"
record REGION "${REGION}"
record VPC_CIDR "${VPC_CIDR}"
record PRIVATE_LAN_CIDR "${DPF_SIM_PRIVATE_LAN_CIDR}"
record VTEP_CIDR "${DPF_SIM_VTEP_CIDR}"

# Both hypervisors use the same absolute deadline, even across host reboots.
TTL_HOURS=${DPF_SIM_HYPERVISOR_TTL_HOURS:-8}
[[ ${TTL_HOURS} =~ ^([1-9]|1[0-2])$ ]] || { echo 'Expected a hypervisor TTL from 1 to 12 hours'; exit 1; }
expires_epoch=$(( $(date +%s) + TTL_HOURS * 3600 ))
expires_at=$(date -u -d "@${expires_epoch}" +%Y-%m-%dT%H:%M:%SZ)
shutdown_at=$(date -u -d "@${expires_epoch}" '+%Y-%m-%d %H:%M:%S UTC')
record HYPERVISOR_EXPIRES_AT "${expires_at}"
echo "Simulator hypervisors expire at ${expires_at}"

# As in ipi-conf-sshkey, OpenSSH needs the pod's random UID in /etc/passwd.
# The UPI installer image makes passwd group-writable. Each step is a new pod.
cat > "${SHARED_DIR}/dpf-sim-ssh-user.sh" <<'SSH_USER'
if ! whoami >/dev/null 2>&1; then
  [[ -w /etc/passwd ]] || { echo 'Cannot register the CI SSH user in /etc/passwd' >&2; return 1; }
  printf 'dpf-ci:x:%s:0:DPF CI SSH user:%s:/sbin/nologin\n' "$(id -u)" "${HOME:-/tmp}" >> /etc/passwd
fi
# CI projects SHARED_DIR from a Secret with mode 0644. OpenSSH rejects that
# for private keys, so copy it to private scratch storage in each pod.
dpf_sim_ssh_key() {
  local key
  key=$(mktemp) || return
  install -m 0600 "${SHARED_DIR}/dpf-sim-ssh-key" "$key" || { rm -f "$key"; return 1; }
  printf '%s\n' "$key"
}
SSH_USER
# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-ssh-user.sh"

# Root SSH into both, with a key of this job's own.
ssh-keygen -q -t ed25519 -N "" -C "dpf-sim-${INFRA_ID}" -f "${SHARED_DIR}/dpf-sim-ssh-key"
user_data=$(mktemp)
cat > "${user_data}" <<CLOUDCONFIG
#cloud-config
disable_root: false
ssh_authorized_keys:
- $(cat "${SHARED_DIR}/dpf-sim-ssh-key.pub")
write_files:
- path: /etc/systemd/system/dpf-sim-expire.service
  content: |
    [Unit]
    Description=Power off expired DPF CI hypervisor (EC2 terminates on shutdown)

    [Service]
    Type=oneshot
    ExecStart=/usr/bin/systemctl --no-block poweroff
- path: /etc/systemd/system/dpf-sim-expire.timer
  content: |
    [Unit]
    Description=DPF CI hypervisor expiration deadline

    [Timer]
    OnCalendar=${shutdown_at}
    AccuracySec=1s
    Persistent=true

    [Install]
    WantedBy=timers.target
runcmd:
- [systemctl, daemon-reload]
- [systemctl, enable, --now, dpf-sim-expire.timer]
CLOUDCONFIG

newest_centos_ami() {
  aws ec2 describe-images --owners 125523088429 \
    --filters "Name=name,Values=CentOS Stream 10 *" "Name=architecture,Values=$1" "Name=state,Values=available" \
    --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text
}
ARM_AMI=${DPF_SIM_ARM_AMI:-$(newest_centos_ami arm64)}
X86_AMI=''
need_x86=false
case "${DPF_DEPLOYMENT_MODE:-host-trusted}" in
  host-trusted) need_x86=true ;;
  zero-trust)
    case "${DPF_SIM_ZERO_TRUST_X86_PCI:-false}" in
      true) need_x86=true ;;
      false) ;;
      *) echo 'Invalid zero-trust PCIe workload selection' >&2; exit 1 ;;
    esac
    ;;
  *) echo 'Invalid DPF deployment mode' >&2; exit 1 ;;
esac
types=("${DPF_SIM_ARM_INSTANCE_TYPE}")
if [[ $need_x86 == true ]]; then
  X86_AMI=${DPF_SIM_X86_AMI:-$(newest_centos_ami x86_64)}
  types+=("${DPF_SIM_X86_INSTANCE_TYPE}")
fi
instance_types=$(IFS=,; echo "${types[*]}")
echo "AMIs: aarch64 ${ARM_AMI}${X86_AMI:+, x86 ${X86_AMI}}"

# Choose a public subnet offering every hypervisor required by this mode.
mapfile -t zones < <(aws ec2 describe-instance-type-offerings --location-type availability-zone \
  --filters "Name=instance-type,Values=${instance_types}" \
  --query 'InstanceTypeOfferings[].[Location,InstanceType]' --output text |
  awk -v wanted="${#types[@]}" '{n[$1]++} END {for (z in n) if (n[z] == wanted) print z}')
[[ ${#zones[@]} -gt 0 ]] || { echo "No zone in ${REGION} offers ${instance_types}"; exit 1; }
mapfile -t subnets < <(tr -d "[]' " < "${SHARED_DIR}/public_subnet_ids" | tr , '\n')
mapfile -t candidates < <(aws ec2 describe-subnets --subnet-ids "${subnets[@]}" \
  --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text |
  awk -v zones=" ${zones[*]} " 'index(zones, " " $2 " ") {print $1}')
[[ ${#candidates[@]} -gt 0 ]] || { echo "None of the public subnets is in ${zones[*]}"; exit 1; }

SG_ID=$(aws ec2 create-security-group --vpc-id "${VPC_ID}" --group-name "${INFRA_ID}-dpf-sim" \
  --description "dpusimaas hypervisors" \
  --tag-specifications "ResourceType=security-group,Tags=[{${CLUSTER_TAG}},{Key=Name,Value=${INFRA_ID}-dpf-sim}]" \
  --query GroupId --output text)
record SG_ID "${SG_ID}"
aws ec2 authorize-security-group-ingress --group-id "${SG_ID}" --ip-permissions \
  "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=0.0.0.0/0}]" \
  "IpProtocol=-1,IpRanges=[{CidrIp=${VPC_CIDR}},{CidrIp=${DPF_SIM_PRIVATE_LAN_CIDR}}]" >/dev/null

# The ISO and hosted API choose NodePorts dynamically. Permit connections only
# from this job's simulator security group to the management node groups.
node_groups=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=${VPC_ID}" \
  'Name=description,Values=Cluster Master Security Group,Cluster Worker Security Group' \
  --query 'SecurityGroups[].GroupId' --output text)
read -r -a groups <<< "${node_groups}"
[[ ${#groups[@]} -gt 0 ]]
for sg in "${groups[@]}"; do
  rule=$(aws ec2 authorize-security-group-ingress --group-id "${sg}" --ip-permissions \
    "IpProtocol=tcp,FromPort=30000,ToPort=32767,UserIdGroupPairs=[{GroupId=${SG_ID}}]" \
    --query 'SecurityGroupRules[0].SecurityGroupRuleId' --output text)
  [[ ${rule} == sgr-* ]]
  printf '%s %s\n' "${sg}" "${rule}" >> "${SHARED_DIR}/dpf-sim-nodeport-rules"
  # Simulated OVN chassis source Geneve from their separate VTEP addresses.
  rule=$(aws ec2 authorize-security-group-ingress --group-id "${sg}" --ip-permissions \
    "IpProtocol=udp,FromPort=6081,ToPort=6081,IpRanges=[{CidrIp=${DPF_SIM_VTEP_CIDR},Description=dpf-simulator-geneve}]" \
    --query 'SecurityGroupRules[0].SecurityGroupRuleId' --output text)
  [[ ${rule} == sgr-* ]]
  printf '%s %s\n' "${sg}" "${rule}" >> "${SHARED_DIR}/dpf-sim-nodeport-rules"
done

# The API servers call the host-network DPU resource injector on port 19443.
master_groups=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=${VPC_ID}" \
  'Name=description,Values=Cluster Master Security Group' --query 'SecurityGroups[].GroupId' --output text)
read -r -a masters <<< "${master_groups}"
[[ ${#masters[@]} -eq 1 ]]
master_sg=${masters[0]}
rule=$(aws ec2 authorize-security-group-ingress --group-id "${master_sg}" --ip-permissions \
  "IpProtocol=tcp,FromPort=19443,ToPort=19443,UserIdGroupPairs=[{GroupId=${master_sg}}]" \
  --query 'SecurityGroupRules[0].SecurityGroupRuleId' --output text)
[[ ${rule} == sgr-* ]]
printf '%s %s\n' "${master_sg}" "${rule}" >> "${SHARED_DIR}/dpf-sim-nodeport-rules"

# The simulated hosts talk to the cluster's nodes from their own addresses (no NAT within the VPC).
for sg in $(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=${VPC_ID}" \
    --query "SecurityGroups[?GroupId!='${SG_ID}'].GroupId" --output text); do
  aws ec2 authorize-security-group-ingress --group-id "${sg}" --ip-permissions \
    "IpProtocol=-1,IpRanges=[{CidrIp=${DPF_SIM_PRIVATE_LAN_CIDR},Description=dpf-sim}]" >/dev/null 2>&1 || true
done

launch() {
  local role=$1 type=$2 ami=$3 subnet=$4
  local root_device
  local -a cpu_options=()
  if [[ ${role} == x86 && ${DPF_SIM_X86_NESTED_VIRTUALIZATION} == enabled ]]; then
    cpu_options=(--cpu-options NestedVirtualization=enabled)
  fi
  root_device=$(aws ec2 describe-images --image-ids "${ami}" --query 'Images[0].RootDeviceName' --output text)
  aws ec2 run-instances --image-id "${ami}" --instance-type "${type}" --count 1 "${cpu_options[@]}" \
    --network-interfaces "DeviceIndex=0,SubnetId=${subnet},Groups=${SG_ID},AssociatePublicIpAddress=true" \
    --block-device-mappings "DeviceName=${root_device},Ebs={VolumeSize=${DPF_SIM_ROOT_VOLUME_GB},VolumeType=gp3,DeleteOnTermination=true}" \
    --user-data "file://${user_data}" \
    --metadata-options HttpTokens=required \
    --instance-initiated-shutdown-behavior terminate \
    --tag-specifications \
      "ResourceType=instance,Tags=[{${CLUSTER_TAG}},{Key=Name,Value=${INFRA_ID}-dpf-sim-${role}},{Key=DpfSimExpiresAt,Value=${expires_at}}]" \
      "ResourceType=volume,Tags=[{${CLUSTER_TAG}},{Key=Name,Value=${INFRA_ID}-dpf-sim-${role}}]" \
    --query 'Instances[0].InstanceId' --output text
}

# Metal capacity runs out by zone: try candidate subnets until all required hosts launch.
ARM_ID=''
X86_ID=''
for subnet in "${candidates[@]}"; do
  echo "Launching in ${subnet}"
  if [[ -z "${ARM_ID}" ]]; then
    ARM_ID=$(launch arm "${DPF_SIM_ARM_INSTANCE_TYPE}" "${ARM_AMI}" "${subnet}") || ARM_ID=
    [[ -n "${ARM_ID}" ]] && record ARM_INSTANCE_ID "${ARM_ID}"
  fi
  [[ $need_x86 == false && -n ${ARM_ID} ]] && break
  if [[ $need_x86 == true && -n "${ARM_ID}" && -z "${X86_ID}" ]]; then
    X86_ID=$(launch x86 "${DPF_SIM_X86_INSTANCE_TYPE}" "${X86_AMI}" "${subnet}") || X86_ID=
    [[ -n "${X86_ID}" ]] && record X86_INSTANCE_ID "${X86_ID}"
  fi
  [[ -n "${ARM_ID}" && -n "${X86_ID}" ]] && break
  # Both in one subnet: start over in the next one.
  if [[ -n "${ARM_ID}" ]]; then
    aws ec2 terminate-instances --instance-ids "${ARM_ID}" >/dev/null
    ARM_ID=
  fi
done
[[ -n ${ARM_ID} && ( $need_x86 == false || -n ${X86_ID} ) ]] || { echo "Couldn't launch required hypervisors in any of ${candidates[*]}"; exit 1; }
ids=("$ARM_ID")
[[ -z $X86_ID ]] || ids+=("$X86_ID")
echo "Instances: aarch64 ${ARM_ID}${X86_ID:+, x86 ${X86_ID}}"

echo 'Waiting for simulator hypervisor status checks (bare metal boots slowly)'
aws ec2 wait instance-running --instance-ids "${ids[@]}"
aws ec2 wait instance-status-ok --instance-ids "${ids[@]}"

# The aarch64 one routes the private LAN and the routed simulator VTEPs.
aws ec2 modify-instance-attribute --instance-id "${ARM_ID}" --no-source-dest-check
for rt in $(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=${VPC_ID}" \
    --query 'RouteTables[].RouteTableId' --output text); do
  for cidr in "${DPF_SIM_PRIVATE_LAN_CIDR}" "${DPF_SIM_VTEP_CIDR}"; do
    aws ec2 create-route --route-table-id "${rt}" --destination-cidr-block "${cidr}" \
      --instance-id "${ARM_ID}" >/dev/null
    printf '%s %s %s\n' "${rt}" "${cidr}" "${ARM_ID}" >> "${SHARED_DIR}/dpf-sim-routes"
  done
done

addresses() {
  aws ec2 describe-instances --instance-ids "$1" \
    --query 'Reservations[0].Instances[0].[PublicIpAddress,PrivateIpAddress]' --output text
}
read -r ARM_PUBLIC_IP ARM_PRIVATE_IP < <(addresses "${ARM_ID}")
record ARM_PUBLIC_IP "${ARM_PUBLIC_IP}"
record ARM_PRIVATE_IP "${ARM_PRIVATE_IP}"
public_ips=("$ARM_PUBLIC_IP")
if [[ -n $X86_ID ]]; then
  read -r X86_PUBLIC_IP X86_PRIVATE_IP < <(addresses "${X86_ID}")
  record X86_PUBLIC_IP "${X86_PUBLIC_IP}"
  record X86_PRIVATE_IP "${X86_PRIVATE_IP}"
  public_ips+=("$X86_PUBLIC_IP")
fi

SSH_OPTS=(-i "${SHARED_DIR}/dpf-sim-ssh-key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes)
if [[ ${DPF_SIM_ZERO_TRUST_X86_PCI:-false} == true ]]; then
  # Pin the first observed deploy keys for subsequent pods and the x86 runner.
  install -m 0600 /dev/null "${SHARED_DIR}/dpf-sim-known-hosts"
  SSH_OPTS=(-i "${SHARED_DIR}/dpf-sim-ssh-key" -o StrictHostKeyChecking=accept-new
    -o "UserKnownHostsFile=${SHARED_DIR}/dpf-sim-known-hosts" -o BatchMode=yes -o ConnectTimeout=10)
fi
for ip in "${public_ips[@]}"; do
  for _ in $(seq 60); do
    ssh "${SSH_OPTS[@]}" "root@${ip}" true && break
    sleep 10
  done
  ssh "${SSH_OPTS[@]}" "root@${ip}" 'cloud-init status --wait && systemctl is-active dpf-sim-expire.timer && uname -m && nproc && free -g && ls -l /dev/kvm'
done
cat "${ENV_FILE}"
