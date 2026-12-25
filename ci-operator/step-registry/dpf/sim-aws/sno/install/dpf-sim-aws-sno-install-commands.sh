#!/bin/bash
set -euo pipefail
umask 077

# shellcheck disable=SC1091
source "${SHARED_DIR}/init-fn.sh"
install_awscli
install_jq
install_yq4
export AWS_DEFAULT_REGION="${LEASED_RESOURCE:?AWS region lease required}"
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
assets=$work/assets
mkdir -p "$assets"
profile_secret="${CLUSTER_PROFILE_DIR}/pull-secret"
release=${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE:?release payload required}
# Prow mirrors the configured stable payload by digest. Fetch that exact
# digest from the public release repository so both the Agent builder and
# EC2 can use the normal pull secret without a build-farm registry token.
if [[ $release == registry.build*.ci.openshift.org/* ]]; then
  digest=${release##*@}
  [[ $digest =~ ^sha256:[a-f0-9]{64}$ ]] || { echo 'Expected a digest-pinned stable release mirror' >&2; exit 1; }
  release="quay.io/openshift-release-dev/ocp-release@$digest"
fi
export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE=$release
oc adm release extract -a "$profile_secret" "$release" --command=openshift-install --to="$work"
installer=$work/openshift-install

config=$assets/install-config.yaml
cp "${SHARED_DIR}/install-config.yaml" "$config"
export SNO_IP=10.0.0.20 SNO_NETWORK=10.0.0.0/16
export SNO_DOMAIN=${BASE_DOMAIN:?AWS base domain required}
if [[ -r ${CLUSTER_PROFILE_DIR}/baseDomain ]]; then
  SNO_DOMAIN=$(<"${CLUSTER_PROFILE_DIR}/baseDomain")
fi
name=$(yq4 eval -e '.metadata.name' "$config")
[[ $name =~ ^[a-z0-9][a-z0-9-]{0,31}$ && $SNO_DOMAIN =~ ^[a-z0-9][a-z0-9.-]+[a-z0-9]$ ]]
yq4 eval -i '
  .baseDomain = strenv(SNO_DOMAIN) |
  .platform = {"external":{"platformName":"aws","cloudControllerManager":""}} |
  .compute = [{"name":"worker","architecture":"amd64","replicas":0}] |
  .controlPlane = {"name":"master","architecture":"amd64","replicas":1} |
  .networking.networkType = "OVNKubernetes" |
  .networking.machineNetwork = [{"cidr":strenv(SNO_NETWORK)}]
' "$config"
printf 'apiVersion: v1alpha1\nkind: AgentConfig\nmetadata:\n  name: %s\nrendezvousIP: %s\n' "$name" "$SNO_IP" > "$assets/agent-config.yaml"

# The Agent PXE initramfs contains the pull secret and must remain private.
# Use the installer-generated kernel arguments, not a hand-written live command line.
"$installer" agent create pxe-files --dir "$assets" > "$work/pxe.log" 2>&1 || {
  echo 'OpenShift Agent PXE generation failed; safe stage summaries only:' >&2
  grep -E 'Downloading base ISO|cannot generate PXE assets|unauthorized: access' "$work/pxe.log" \
    | grep -Eiv 'pull.secret|password|token|authorization|credential' | cut -c1-200 >&2 || true
  exit 1
}
mapfile -t kernels < <(find "$assets" -type f -name '*x86_64-vmlinuz')
mapfile -t initrds < <(find "$assets" -type f -name '*x86_64-initrd.img')
mapfile -t rootfs < <(find "$assets" -type f -name '*x86_64-rootfs.img')
[[ ${#kernels[@]} == 1 && ${#initrds[@]} == 1 && ${#rootfs[@]} == 1 ]]
args=$(awk -F 'Kernel parameters for PXE boot: ' 'NF==2 {sub(/"$/, "", $2); print $2}' "$work/pxe.log")
[[ -n $args && $args != *$'\n'* ]]
[[ $args == *'rd.neednet='* ]] || args+=' rd.neednet=1'
[[ $args == *'ip='* ]] || args+=' ip=dhcp'

# Never put the signed initrd URL in the kernel command line. Only the public
# RHCOS root filesystem URL is needed after switching to the live kernel.
stream=$("$installer" coreos print-stream-json | jq -ec '.architectures.x86_64.artifacts.metal.formats.pxe')
rootfs_url=$(jq -er '.rootfs.location | select(startswith("https://"))' <<< "$stream")
rootfs_sha=$(jq -er '.rootfs.sha256 | select(test("^[a-f0-9]{64}$"))' <<< "$stream")
kernel_url=$(jq -er '.kernel.location | select(startswith("https://"))' <<< "$stream")
kernel_sha=$(jq -er '.kernel.sha256 | select(test("^[a-f0-9]{64}$"))' <<< "$stream")
printf '%s  %s\n%s  %s\n' "$rootfs_sha" "${rootfs[0]}" "$kernel_sha" "${kernels[0]}" | sha256sum --check --status
args+=" coreos.live.rootfs_url=$rootfs_url console=ttyS0"

bucket="${name}-agent-boot-${AWS_DEFAULT_REGION}"
[[ ${#bucket} -le 63 ]]
aws s3 mb "s3://$bucket" >/dev/null
printf '%s\n' "$bucket" > "${SHARED_DIR}/dpf-sno-boot-bucket"
aws s3api put-public-access-block --bucket "$bucket" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-lifecycle-configuration --bucket "$bucket" --lifecycle-configuration \
  '{"Rules":[{"ID":"ExpireBootArtifacts","Status":"Enabled","Filter":{"Prefix":""},"Expiration":{"Days":1},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":1}}]}'
aws s3 cp --only-show-errors --sse AES256 "${initrds[0]}" "s3://$bucket/initrd.img"
initrd_url=$(aws s3 presign "s3://$bucket/initrd.img" --expires-in 1800)
initrd_sha=$(sha256sum "${initrds[0]}" | cut -d' ' -f1)
# Verify the signed URL before launching EC2, without printing the URL or
# spending time downloading a second copy of the whole initramfs.
if ! curl --silent --fail --location --proto '=https' --proto-redir '=https' \
    --range 0-0 --max-filesize 1 --max-time 15 --output /dev/null "$initrd_url"; then
  echo 'The private Agent initramfs is not readable through its signed S3 URL' >&2
  exit 1
fi

# EC2 cannot boot an ISO as a CD-ROM. Start CentOS on its root EBS volume,
# then kexec into the Agent live system in RAM; the Agent installs to that EBS.
user_data=$work/user-data
{
  echo '#!/bin/bash'
  printf '%s\n' 'set -euo pipefail' 'umask 077'
  printf 'kernel_url=%q\ninitrd_url=%q\nkernel_sha=%q\ninitrd_sha=%q\nargs=%q\n' \
    "$kernel_url" "$initrd_url" "$kernel_sha" "$initrd_sha" "$args"
  cat <<'BOOT'
stage=install-kexec-tools
mark() { printf 'DPF SNO boot: %s\n' "$*" > /dev/console; }
trap 'rc=$?; if ((rc)); then mark "failed stage=$stage status=$rc"; fi' EXIT
mark "starting stage=$stage"
dnf -q -y install kexec-tools
cd "$(mktemp -d)"
fetch() {
  # Do not send the signed initramfs URL or curl diagnostics to the console.
  curl --silent --fail --location --proto '=https' --proto-redir '=https' \
    --retry 3 --max-time 240 --output "$1" "$2"
}
stage=download-kernel
mark "starting stage=$stage"
fetch vmlinuz "$kernel_url"
stage=download-initramfs
mark "starting stage=$stage"
fetch initrd.img "$initrd_url"
stage=verify-boot-files
mark "starting stage=$stage"
printf '%s  vmlinuz\n%s  initrd.img\n' "$kernel_sha" "$initrd_sha" | sha256sum --check --status
stage=load-live-kernel
mark "starting stage=$stage"
kexec -l vmlinuz --initrd=initrd.img --command-line="$args"
sync
stage=switch-to-live-kernel
mark "starting stage=$stage"
systemctl --no-block kexec
BOOT
} > "$user_data"
unset initrd_url
[[ $(wc -c < "$user_data") -le 4096 ]] || { echo 'EC2 boot parameters exceed the CloudFormation size limit' >&2; exit 1; }

zone=$(aws route53 list-hosted-zones-by-name --dns-name "$SNO_DOMAIN" --output json | jq -er --arg domain "$SNO_DOMAIN." '
  [.HostedZones[] | select(.Config.PrivateZone == false and .Name == $domain) | .Id | split("/")[-1]]
  | select(length == 1) | .[0]')
ami=$(aws ec2 describe-images --owners 125523088429 \
  --filters 'Name=name,Values=CentOS Stream 10 *' 'Name=architecture,Values=x86_64' 'Name=state,Values=available' \
  --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text)
[[ $ami == ami-* ]]
root_device=$(aws ec2 describe-images --image-ids "$ami" --query 'Images[0].RootDeviceName' --output text)
[[ $root_device == /dev/* ]]

# Do not print stack input parameters: UserData contains short-lived S3 URLs.
cat > "$work/stack.yaml" <<'YAML'
AWSTemplateFormatVersion: '2010-09-09'
Parameters:
  ClusterDNS: {Type: String}
  PublicZone: {Type: String}
  Ami: {Type: 'AWS::EC2::Image::Id'}
  RootDevice: {Type: String}
  InstanceType: {Type: String}
  UserData: {Type: String, NoEcho: true}
Resources:
  VPC:
    Type: AWS::EC2::VPC
    Properties: {CidrBlock: 10.0.0.0/16, EnableDnsSupport: true, EnableDnsHostnames: true}
  Gateway:
    Type: AWS::EC2::InternetGateway
  GatewayAttachment:
    Type: AWS::EC2::VPCGatewayAttachment
    Properties: {VpcId: !Ref VPC, InternetGatewayId: !Ref Gateway}
  Subnet0:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref VPC
      CidrBlock: 10.0.0.0/24
      AvailabilityZone: !Select [0, !GetAZs '']
      MapPublicIpOnLaunch: true
  Subnet1:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref VPC
      CidrBlock: 10.0.1.0/24
      AvailabilityZone: !Select [1, !GetAZs '']
      MapPublicIpOnLaunch: true
  RouteTable:
    Type: AWS::EC2::RouteTable
    Properties: {VpcId: !Ref VPC}
  DefaultRoute:
    Type: AWS::EC2::Route
    DependsOn: GatewayAttachment
    Properties: {RouteTableId: !Ref RouteTable, DestinationCidrBlock: 0.0.0.0/0, GatewayId: !Ref Gateway}
  Subnet0RouteTable:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref Subnet0, RouteTableId: !Ref RouteTable}
  Subnet1RouteTable:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref Subnet1, RouteTableId: !Ref RouteTable}
  SecurityGroup:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: Cluster Master Security Group
      VpcId: !Ref VPC
      SecurityGroupIngress:
        - {IpProtocol: '-1', CidrIp: 10.0.0.0/16}
        - {IpProtocol: tcp, FromPort: 6443, ToPort: 6443, CidrIp: 0.0.0.0/0}
        - {IpProtocol: tcp, FromPort: 443, ToPort: 443, CidrIp: 0.0.0.0/0}
  Node:
    Type: AWS::EC2::Instance
    DependsOn: [DefaultRoute, Subnet0RouteTable]
    Properties:
      ImageId: !Ref Ami
      InstanceType: !Ref InstanceType
      SubnetId: !Ref Subnet0
      SecurityGroupIds: [!Ref SecurityGroup]
      PrivateIpAddress: 10.0.0.20
      MetadataOptions: {HttpTokens: required}
      BlockDeviceMappings:
        - DeviceName: !Ref RootDevice
          Ebs: {VolumeSize: 120, VolumeType: gp3, DeleteOnTermination: true, Encrypted: true}
      UserData: !Base64 {Ref: UserData}
  PrivateZone:
    Type: AWS::Route53::HostedZone
    Properties:
      Name: !Ref ClusterDNS
      VPCs: [{VPCId: !Ref VPC, VPCRegion: !Ref 'AWS::Region'}]
  PrivateDNS:
    Type: AWS::Route53::RecordSetGroup
    Properties:
      HostedZoneId: !Ref PrivateZone
      RecordSets:
        - {Name: !Sub 'api.${ClusterDNS}', Type: A, TTL: '30', ResourceRecords: ['10.0.0.20']}
        - {Name: !Sub 'api-int.${ClusterDNS}', Type: A, TTL: '30', ResourceRecords: ['10.0.0.20']}
        - {Name: !Sub '*.apps.${ClusterDNS}', Type: A, TTL: '30', ResourceRecords: ['10.0.0.20']}
  PublicDNS:
    Type: AWS::Route53::RecordSetGroup
    Properties:
      HostedZoneId: !Ref PublicZone
      RecordSets:
        - {Name: !Sub 'api.${ClusterDNS}', Type: A, TTL: '30', ResourceRecords: [!GetAtt Node.PublicIp]}
        - {Name: !Sub '*.apps.${ClusterDNS}', Type: A, TTL: '30', ResourceRecords: [!GetAtt Node.PublicIp]}
Outputs:
  VpcId: {Value: !Ref VPC}
  PublicSubnets: {Value: !Join [',', [!Ref Subnet0, !Ref Subnet1]]}
YAML
params=$work/params.json
jq -n --arg dns "$name.$SNO_DOMAIN" --arg zone "$zone" --arg ami "$ami" \
  --arg instance "$DPF_SIM_SNO_INSTANCE_TYPE" --arg root "$root_device" --rawfile data "$user_data" '
  {ClusterDNS:$dns,PublicZone:$zone,Ami:$ami,RootDevice:$root,InstanceType:$instance,UserData:$data}
  | to_entries | map({ParameterKey:.key,ParameterValue:.value})' > "$params"
stack="$name-sno"
printf '%s\n' "$stack" >> "${SHARED_DIR}/aws_cfn_stacks"
aws cloudformation create-stack --stack-name "$stack" --template-body "file://$work/stack.yaml" --parameters "file://$params" \
  --tags "Key=expirationDate,Value=$(date -u -d '5 hours' +%FT%R%z)" >/dev/null
aws cloudformation wait stack-create-complete --stack-name "$stack"
outputs=$(aws cloudformation describe-stacks --stack-name "$stack" --query 'Stacks[0].Outputs' --output json)
jq -er '.[] | select(.OutputKey=="VpcId") | .OutputValue' <<< "$outputs" > "${SHARED_DIR}/vpc_id"
jq -cer '.[] | select(.OutputKey=="PublicSubnets") | .OutputValue | split(",")' <<< "$outputs" \
  | tr '"' "'" > "${SHARED_DIR}/public_subnet_ids"
printf '%s\n' "$AWS_DEFAULT_REGION" > "${SHARED_DIR}/AWS_REGION"
printf '%s\n' "$name" > "${SHARED_DIR}/CLUSTER_NAME"
# The simulator uses infraID only to scope resource names and cleanup tags.
jq -n --arg name "$name" '{infraID:$name}' > "${SHARED_DIR}/metadata.json"

install -m 0600 "$assets/auth/kubeconfig" "${SHARED_DIR}/kubeconfig"
export KUBECONFIG="${SHARED_DIR}/kubeconfig"

# Agent wait-for contacts the rendezvous node's private IP on port 8090.
# CI is outside this VPC; wait through the authenticated OpenShift API instead
# of exposing Assisted Service or requiring a separate bastion.
echo 'Waiting for External SNO to complete installation through the OpenShift API'
node_id=$(aws cloudformation describe-stack-resource --stack-name "$stack" --logical-resource-id Node \
  --query 'StackResourceDetail.PhysicalResourceId' --output text)
[[ $node_id =~ ^i-[a-f0-9]+$ ]]
deadline=$((SECONDS + 80 * 60))
next_console_check=$SECONDS
while ((SECONDS < deadline)); do
  if ((SECONDS >= next_console_check)); then
    next_console_check=$((SECONDS + 60))
    # Do not retain the guest console: report only our explicit stage marker.
    if boot_error=$(aws --cli-connect-timeout 5 --cli-read-timeout 8 ec2 get-console-output \
      --latest --instance-id "$node_id" --query Output --output text 2>/dev/null \
      | grep -aoE 'DPF SNO boot: failed stage=[a-z-]+ status=[0-9]+' | tail -1); then
      if [[ -n $boot_error ]]; then
        printf '%s\n' "$boot_error" >&2
        exit 1
      fi
    fi
  fi
  if oc --request-timeout=15s get clusterversion version -o json 2>/dev/null | jq -e '
    any(.status.conditions[]?; .type == "Available" and .status == "True") and
    any(.status.conditions[]?; .type == "Progressing" and .status == "False") and
    .status.history[0].state == "Completed"
  ' >/dev/null; then
    break
  fi
  sleep 25
done
if ((SECONDS >= deadline)); then
  echo 'External SNO did not finish its initial rollout before the deadline' >&2
  oc --request-timeout=15s get clusterversion,clusteroperators,nodes || true
  exit 1
fi
oc --request-timeout=15s get infrastructure cluster -o json | jq -e '
  .status.controlPlaneTopology == "SingleReplica" and .status.platformStatus.type == "External"
' >/dev/null
oc --request-timeout=15s get nodes -o json | jq -e '
  (.items | length) == 1 and
  (.items[0] | .spec.unschedulable != true and
    any(.status.conditions[]?; .type == "Ready" and .status == "True"))
' >/dev/null
oc get nodes
