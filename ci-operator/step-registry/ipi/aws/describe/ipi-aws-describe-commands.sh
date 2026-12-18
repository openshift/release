#!/usr/bin/env bash
# Describe AWS Cluster resources which were created by a previous install.
#
# This script queries AWS using the Resource Groups Tagging API to discover all
# cluster resources, then fetches details for each resource type.

set -o nounset
set -o errexit
set -o pipefail

# Set up AWS credentials from the cluster profile
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"

if [[ -f "${SHARED_DIR}/install-config.yaml" ]]; then
  AWS_REGION=$(yq-go r "${SHARED_DIR}/install-config.yaml" 'platform.aws.region')
else
  echo "WARNING: install-config.yaml not found, falling back to LEASED_RESOURCE"
  AWS_REGION="${LEASED_RESOURCE}"
fi

if [[ -z "${AWS_REGION}" || "${AWS_REGION}" == "null" ]]; then
  echo "ERROR: Could not determine AWS region"
  exit 1
fi

export AWS_DEFAULT_REGION="${AWS_REGION}"
echo "AWS Region: ${AWS_REGION}"

# Get the cluster infrastructure name to filter instances
INFRA_ID=$(jq -r '.infraID' "${SHARED_DIR}/metadata.json")

if [[ -z "${INFRA_ID}" || "${INFRA_ID}" == "null" ]]; then
  echo "ERROR: Could not determine cluster infrastructure ID from metadata.json"
  exit 1
fi

echo "Cluster Infrastructure ID: ${INFRA_ID}"
echo "Discovering all AWS resources for cluster: ${INFRA_ID}"

JSON_FILE="${ARTIFACT_DIR}/aws-cluster-describe.json"
SUMMARY_FILE="${ARTIFACT_DIR}/aws-cluster-describe.log"

# Helper function to execute AWS API calls with error logging and account ID redaction
# Usage: aws_query_safe "description" "aws command args..."
# Returns: AWS command output on success, empty string on failure (with logged warning)
aws_query_safe() {
  local description="$1"
  shift
  local exit_code
  local aws_stdout
  local aws_stderr
  # The description may embed an ARN (e.g. an ELBv2 ARN) containing the account ID.
  local redacted_description
  redacted_description=$(printf '%s' "${description}" | sed -E 's/[0-9]{12}/REDACTED/g')

  set +e
  aws_stderr=$(mktemp)
  aws_stdout=$("$@" 2>"${aws_stderr}")
  exit_code=$?
  set -e

  if [[ ${exit_code} -ne 0 ]]; then
    local redacted_error
    redacted_error=$(sed -E 's/[0-9]{12}/REDACTED/g' "${aws_stderr}")
    echo "WARNING: Failed to ${redacted_description}: ${redacted_error}" >&2
    rm -f "${aws_stderr}"
    echo ""
    return 1
  fi

  # Log stderr warnings if present (redacted), but return only stdout for JSON parsing
  if [[ -s "${aws_stderr}" ]]; then
    local redacted_stderr
    redacted_stderr=$(sed -E 's/[0-9]{12}/REDACTED/g' "${aws_stderr}")
    echo "INFO: AWS CLI warning for ${redacted_description}: ${redacted_stderr}" >&2
  fi
  rm -f "${aws_stderr}"

  echo "${aws_stdout}"
  return 0
}

# Discover all resources using Resource Groups Tagging API
echo "Querying regional tagged resources via Resource Groups Tagging API..."
# Temporarily disable errexit for command substitution to allow error handling
set +e
TAGGED_RESOURCES_STDERR=$(mktemp)
TAGGED_RESOURCES_OUTPUT=$(aws resourcegroupstaggingapi get-resources \
    --tag-filters "Key=kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json 2>"${TAGGED_RESOURCES_STDERR}")
TAGGED_RESOURCES_EXIT_CODE=$?
set -e

if [[ ${TAGGED_RESOURCES_EXIT_CODE} -ne 0 ]]; then
  echo "ERROR: Failed to query resource tagging API in region ${AWS_REGION} (exit code: ${TAGGED_RESOURCES_EXIT_CODE})"
  # Redact account IDs from error message before logging
  REDACTED_ERROR=$(sed -E 's/[0-9]{12}/REDACTED/g' "${TAGGED_RESOURCES_STDERR}")
  rm -f "${TAGGED_RESOURCES_STDERR}"
  echo "WARNING: Regional resource discovery failed: ${REDACTED_ERROR}" >&2
  echo "This may indicate missing tag:GetResources permission or API unavailability" >&2
  echo "Continuing with direct queries; ARN-based collections will be incomplete" >&2
  TAGGED_RESOURCES=""
else
  # Log any warnings from stderr (redacted)
  if [[ -s "${TAGGED_RESOURCES_STDERR}" ]]; then
    REDACTED_WARNING=$(sed -E 's/[0-9]{12}/REDACTED/g' "${TAGGED_RESOURCES_STDERR}")
    echo "INFO: AWS CLI warning during regional discovery: ${REDACTED_WARNING}" >&2
  fi
  rm -f "${TAGGED_RESOURCES_STDERR}"

  TAGGED_RESOURCES=$(echo "${TAGGED_RESOURCES_OUTPUT}" | jq -r '.ResourceTagMappingList[] | .ResourceARN' 2>/dev/null) || TAGGED_RESOURCES=""
  if [[ -z "${TAGGED_RESOURCES}" ]]; then
    echo "WARNING: No regional resources found with tag kubernetes.io/cluster/${INFRA_ID}=owned"
    echo "This may indicate the cluster has no tagged resources, or resources were already cleaned up"
  fi
fi

# Query global IAM and Route53 resources from the partition's global region
# Determine global region based on partition (us-east-1 for commercial, us-gov-west-1 for GovCloud)
if [[ "${AWS_REGION}" =~ ^us-gov- ]]; then
  GLOBAL_REGION="us-gov-west-1"
elif [[ "${AWS_REGION}" =~ ^cn- ]]; then
  GLOBAL_REGION="cn-northwest-1"
else
  GLOBAL_REGION="us-east-1"
fi
echo "Querying global IAM and Route53 resources from ${GLOBAL_REGION}..."
# Temporarily disable errexit for command substitution to allow error handling
set +e
GLOBAL_TAGGED_RESOURCES_STDERR=$(mktemp)
GLOBAL_TAGGED_RESOURCES_OUTPUT=$(aws resourcegroupstaggingapi get-resources \
    --region "${GLOBAL_REGION}" \
    --resource-type-filters iam:instance-profile route53:hostedzone \
    --tag-filters "Key=kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json 2>"${GLOBAL_TAGGED_RESOURCES_STDERR}")
GLOBAL_EXIT_CODE=$?
set -e

if [[ ${GLOBAL_EXIT_CODE} -ne 0 ]]; then
  echo "WARNING: Failed to query global resources from ${GLOBAL_REGION} (exit code: ${GLOBAL_EXIT_CODE})"
  # Redact account IDs from error message before logging
  REDACTED_GLOBAL_ERROR=$(sed -E 's/[0-9]{12}/REDACTED/g' "${GLOBAL_TAGGED_RESOURCES_STDERR}")
  rm -f "${GLOBAL_TAGGED_RESOURCES_STDERR}"
  echo "${REDACTED_GLOBAL_ERROR}"
  echo "This may indicate missing permissions - IAM instance profiles and Route53 zones will be missing from inventory"
  echo "Continuing with regional resources only..."
  GLOBAL_TAGGED_RESOURCES=""
else
  # Log any warnings from stderr (redacted)
  if [[ -s "${GLOBAL_TAGGED_RESOURCES_STDERR}" ]]; then
    REDACTED_GLOBAL_WARNING=$(sed -E 's/[0-9]{12}/REDACTED/g' "${GLOBAL_TAGGED_RESOURCES_STDERR}")
    echo "INFO: AWS CLI warning during global discovery: ${REDACTED_GLOBAL_WARNING}" >&2
  fi
  rm -f "${GLOBAL_TAGGED_RESOURCES_STDERR}"

  GLOBAL_TAGGED_RESOURCES=$(echo "${GLOBAL_TAGGED_RESOURCES_OUTPUT}" | jq -r '.ResourceTagMappingList[] | .ResourceARN' 2>/dev/null) || GLOBAL_TAGGED_RESOURCES=""
  if [[ -z "${GLOBAL_TAGGED_RESOURCES}" ]]; then
    echo "No global IAM/Route53 resources found with cluster ownership tag"
  fi
fi

# Extract resource IDs/names needed for detail queries that cannot use a tag
# filter (S3 buckets by name, KMS keys by ID). Other resource types are queried
# directly with the ownership tag filter, so their IDs are not extracted here.
S3_BUCKETS=$(echo "${TAGGED_RESOURCES}" | grep -E '^arn:aws[a-z-]*:s3:::' | sed 's|^arn:[^:]*:s3:::||' | tr '\n' ' ') || S3_BUCKETS=""
KMS_KEY_IDS=$(echo "${TAGGED_RESOURCES}" | grep ':key/' | sed 's|.*/||' | tr '\n' ' ') || KMS_KEY_IDS=""

# IAM instance profiles and Route53 hosted zones are global resources in us-east-1
IAM_PROFILE_NAMES=$(echo "${GLOBAL_TAGGED_RESOURCES}" | grep ':instance-profile/' | sed 's|.*/||' | tr '\n' ' ') || IAM_PROFILE_NAMES=""
HOSTED_ZONE_IDS=$(echo "${GLOBAL_TAGGED_RESOURCES}" | grep 'route53:::hostedzone/' | sed 's|.*/||' | tr '\n' ' ') || HOSTED_ZONE_IDS=""

# IAM roles are not returned by GetResources API, and list-roles doesn't return tags
# Use list-roles to get all role names, then filter by tags using list-role-tags
# To avoid timeout with large role counts, pre-filter by name pattern containing INFRA_ID
echo "Discovering IAM roles via IAM API..."
IAM_ROLE_NAMES=""
set +e
LIST_ROLES_OUTPUT=$(aws_query_safe "list IAM roles" \
    aws iam list-roles --output json)
LIST_ROLES_EXIT=$?
set -e
if [[ ${LIST_ROLES_EXIT} -ne 0 ]]; then
  # aws_query_safe already logged the redacted failure reason
  echo "IAM roles will be missing from inventory"
  ALL_ROLES=""
else
  ALL_ROLES=$(echo "${LIST_ROLES_OUTPUT}" | jq -r --arg infra "${INFRA_ID}" '.Roles[] | select(.RoleName | contains($infra)) | .RoleName' 2>/dev/null) || ALL_ROLES=""
fi
if [[ -n "${ALL_ROLES}" ]]; then
  ROLE_COUNT=$(echo "${ALL_ROLES}" | wc -l)
  echo "Found ${ROLE_COUNT} roles matching name pattern '${INFRA_ID}', checking tags..."
  for role_name in ${ALL_ROLES}; do
    set +e
    ROLE_TAGS_OUTPUT=$(aws_query_safe "read tags for role ${role_name}" \
        aws iam list-role-tags --role-name="${role_name}" --output json)
    ROLE_TAGS_EXIT=$?
    set -e
    if [[ ${ROLE_TAGS_EXIT} -ne 0 ]]; then
      # aws_query_safe already logged the redacted failure reason
      continue
    fi
    ROLE_TAGS=$(echo "${ROLE_TAGS_OUTPUT}" | jq -r --arg cluster "kubernetes.io/cluster/${INFRA_ID}" --arg value "owned" \
        '.Tags[] | select(.Key == $cluster and .Value == $value) | .Key' 2>/dev/null) || ROLE_TAGS=""
    if [[ -n "${ROLE_TAGS}" ]]; then
      IAM_ROLE_NAMES="${IAM_ROLE_NAMES}${role_name} "
    fi
  done
fi

# Query EC2 instances
# Use tag filter only to avoid failures when discovered instance IDs become stale
echo "Fetching EC2 instance details..."
INSTANCES_JSON=$(aws_query_safe "describe EC2 instances" \
    aws ec2 describe-instances \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
        .Reservations[].Instances[] |
        if .PublicIpAddress then .PublicIpAddress = "REDACTED" else . end |
        if .PublicDnsName then .PublicDnsName = "REDACTED" else . end |
        if .Ipv6Address then .Ipv6Address = "REDACTED" else . end |
        if .IamInstanceProfile then
          .IamInstanceProfile.Arn |= gsub(":[0-9]{12}:"; ":REDACTED:")
        else . end |
        if .OutpostArn then
          .OutpostArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
        else . end |
        if .NetworkInterfaces then
          .NetworkInterfaces |= map(
            .OwnerId = "REDACTED" |
            if .Association then
              .Association |= (
                if .PublicIp then .PublicIp = "REDACTED" else . end |
                if .CarrierIp then .CarrierIp = "REDACTED" else . end |
                if .CustomerOwnedIp then .CustomerOwnedIp = "REDACTED" else . end |
                if .PublicDnsName then .PublicDnsName = "REDACTED" else . end |
                if .IpOwnerId then .IpOwnerId = "REDACTED" else . end
              )
            else . end |
            if .Ipv6Addresses then
              .Ipv6Addresses |= map(if .Ipv6Address then .Ipv6Address = "REDACTED" else . end)
            else . end |
            if .PrivateIpAddresses then
              .PrivateIpAddresses |= map(
                if .Association then
                  .Association |= (
                    if .PublicIp then .PublicIp = "REDACTED" else . end |
                    if .CarrierIp then .CarrierIp = "REDACTED" else . end |
                    if .CustomerOwnedIp then .CustomerOwnedIp = "REDACTED" else . end |
                    if .PublicDnsName then .PublicDnsName = "REDACTED" else . end |
                    if .IpOwnerId then .IpOwnerId = "REDACTED" else . end
                  )
                else . end
              )
            else . end
          )
        else . end
      ]') || INSTANCES_JSON="[]"

# Query EBS volumes
# Use tag filter instead of volume IDs to handle deleted volumes gracefully
echo "Fetching EBS volume details..."
VOLUMES_JSON=$(aws_query_safe "describe EBS volumes" \
    aws ec2 describe-volumes \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .Volumes[] |
      .OwnerId = "REDACTED" |
      if .VolumeArn then
        .VolumeArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
      else . end |
      if .KmsKeyId then
        .KmsKeyId |= gsub(":[0-9]{12}:"; ":REDACTED:")
      else . end |
      if .OutpostArn then
        .OutpostArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
      else . end
    ]') || VOLUMES_JSON="[]"

# Query VPCs
echo "Fetching VPC details..."
VPCS_JSON=$(aws_query_safe "describe VPCs" \
    aws ec2 describe-vpcs \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .Vpcs[] |
      .OwnerId = "REDACTED"
    ]') || VPCS_JSON="[]"

# Query Subnets
echo "Fetching subnet details..."
SUBNETS_JSON=$(aws_query_safe "describe subnets" \
    aws ec2 describe-subnets \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .Subnets[] |
      .OwnerId = "REDACTED" |
      if .SubnetArn then
        .SubnetArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
      else . end
    ]') || SUBNETS_JSON="[]"

# Query Security Groups
echo "Fetching security group details..."
SECURITY_GROUPS_JSON=$(aws_query_safe "describe security groups" \
    aws ec2 describe-security-groups \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .SecurityGroups[] |
      .OwnerId = "REDACTED" |
      if .SecurityGroupArn then
        .SecurityGroupArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
      else . end |
      if .IpPermissions then
        .IpPermissions |= map(
          if .UserIdGroupPairs then
            .UserIdGroupPairs |= map(if .UserId then .UserId = "REDACTED" else . end)
          else . end
        )
      else . end |
      if .IpPermissionsEgress then
        .IpPermissionsEgress |= map(
          if .UserIdGroupPairs then
            .UserIdGroupPairs |= map(if .UserId then .UserId = "REDACTED" else . end)
          else . end
        )
      else . end
    ]') || SECURITY_GROUPS_JSON="[]"

# Query Route Tables
echo "Fetching route table details..."
ROUTE_TABLES_JSON=$(aws_query_safe "describe route tables" \
    aws ec2 describe-route-tables \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .RouteTables[] |
      .OwnerId = "REDACTED" |
      if .Routes then
        .Routes |= map(if .InstanceOwnerId then .InstanceOwnerId = "REDACTED" else . end)
      else . end
    ]') || ROUTE_TABLES_JSON="[]"

# Query Internet Gateways
echo "Fetching internet gateway details..."
INTERNET_GATEWAYS_JSON=$(aws_query_safe "describe internet gateways" \
    aws ec2 describe-internet-gateways \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .InternetGateways[] |
      if .OwnerId then .OwnerId = "REDACTED" else . end
    ]') || INTERNET_GATEWAYS_JSON="[]"

# Query NAT Gateways
echo "Fetching NAT gateway details..."
NAT_GATEWAYS_JSON=$(aws_query_safe "describe NAT gateways" \
    aws ec2 describe-nat-gateways \
    --filter "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .NatGateways[] |
      if .NatGatewayAddresses then
        .NatGatewayAddresses |= map(
          if .PublicIp then .PublicIp = "REDACTED" else . end
        )
      else . end
    ]') || NAT_GATEWAYS_JSON="[]"

# Query Elastic IPs
echo "Fetching Elastic IP details..."
ELASTIC_IPS_JSON=$(aws_query_safe "describe Elastic IPs" \
    aws ec2 describe-addresses \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .Addresses[] |
      if .PublicIp then .PublicIp = "REDACTED" else . end |
      if .CarrierIp then .CarrierIp = "REDACTED" else . end |
      if .CustomerOwnedIp then .CustomerOwnedIp = "REDACTED" else . end |
      if .NetworkInterfaceOwnerId then .NetworkInterfaceOwnerId = "REDACTED" else . end
    ]') || ELASTIC_IPS_JSON="[]"

# Query Network Interfaces
echo "Fetching network interface details..."
NETWORK_INTERFACES_JSON=$(aws_query_safe "describe network interfaces" \
    aws ec2 describe-network-interfaces \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .NetworkInterfaces[] |
      .OwnerId = "REDACTED" |
      if .OutpostArn then
        .OutpostArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
      else . end |
      if .RequesterId then
        .RequesterId |= (if test("^[0-9]{12}$") then "REDACTED" else . end)
      else . end |
      if .Attachment then
        .Attachment |= (if .InstanceOwnerId then .InstanceOwnerId = "REDACTED" else . end)
      else . end |
      if .Association then
        .Association |= (
          if .PublicIp then .PublicIp = "REDACTED" else . end |
          if .CarrierIp then .CarrierIp = "REDACTED" else . end |
          if .CustomerOwnedIp then .CustomerOwnedIp = "REDACTED" else . end |
          if .PublicDnsName then .PublicDnsName = "REDACTED" else . end |
          if .IpOwnerId then .IpOwnerId = "REDACTED" else . end
        )
      else . end |
      if .PublicDnsName then .PublicDnsName = "REDACTED" else . end |
      if .PublicIpDnsNameOptions then
        .PublicIpDnsNameOptions |= (
          if .PublicIpv4DnsName then .PublicIpv4DnsName = "REDACTED" else . end |
          if .PublicIpv6DnsName then .PublicIpv6DnsName = "REDACTED" else . end |
          if .PublicDualStackDnsName then .PublicDualStackDnsName = "REDACTED" else . end
        )
      else . end |
      if .Ipv6Address then .Ipv6Address = "REDACTED" else . end |
      if .Ipv6Addresses then
        .Ipv6Addresses |= map(
          if .Ipv6Address then .Ipv6Address = "REDACTED" else . end |
          if .PublicIpv6DnsName then .PublicIpv6DnsName = "REDACTED" else . end
        )
      else . end |
      if .PrivateIpAddresses then
        .PrivateIpAddresses |= map(
          if .Association then
            .Association |= (
              if .PublicIp then .PublicIp = "REDACTED" else . end |
              if .CarrierIp then .CarrierIp = "REDACTED" else . end |
              if .CustomerOwnedIp then .CustomerOwnedIp = "REDACTED" else . end |
              if .PublicDnsName then .PublicDnsName = "REDACTED" else . end |
              if .IpOwnerId then .IpOwnerId = "REDACTED" else . end
            )
          else . end
        )
      else . end
    ]') || NETWORK_INTERFACES_JSON="[]"

# Query VPC Endpoints
echo "Fetching VPC endpoint details..."
VPC_ENDPOINTS_JSON=$(aws_query_safe "describe VPC endpoints" \
    aws ec2 describe-vpc-endpoints \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .VpcEndpoints[] |
      .OwnerId = "REDACTED" |
      if .PolicyDocument then .PolicyDocument = "REDACTED" else . end |
      if .ResourceConfigurationArn then
        .ResourceConfigurationArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
      else . end |
      if .ServiceNetworkArn then
        .ServiceNetworkArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
      else . end |
      if .DnsEntries then
        .DnsEntries |= map(if .HostedZoneId then .HostedZoneId |= gsub(":[0-9]{12}:"; ":REDACTED:") else . end)
      else . end
    ]') || VPC_ENDPOINTS_JSON="[]"

# Query Network ACLs
echo "Fetching network ACL details..."
NETWORK_ACLS_JSON=$(aws_query_safe "describe network ACLs" \
    aws ec2 describe-network-acls \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .NetworkAcls[] |
      .OwnerId = "REDACTED"
    ]') || NETWORK_ACLS_JSON="[]"

# Query DHCP Option Sets
echo "Fetching DHCP option set details..."
DHCP_OPTIONS_JSON=$(aws_query_safe "describe DHCP option sets" \
    aws ec2 describe-dhcp-options \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .DhcpOptions[] |
      .OwnerId = "REDACTED"
    ]') || DHCP_OPTIONS_JSON="[]"

# Query VPC Peering Connections
echo "Fetching VPC peering connection details..."
VPC_PEERINGS_JSON=$(aws_query_safe "describe VPC peering connections" \
    aws ec2 describe-vpc-peering-connections \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
    --output json | jq '[
      .VpcPeeringConnections[] |
      .AccepterVpcInfo.OwnerId = "REDACTED" |
      .RequesterVpcInfo.OwnerId = "REDACTED" |
      if .Status.Message then
        .Status.Message |= gsub("[0-9]{12}"; "REDACTED")
      else . end
    ]') || VPC_PEERINGS_JSON="[]"

# Query Load Balancers (Classic) - verify ownership by tag
echo "Fetching classic load balancers..."
# First get all classic ELBs, then filter by tags
ALL_CLASSIC_ELBS=$(aws_query_safe "list classic load balancers" \
    aws elb describe-load-balancers --output json | \
    jq -r '.LoadBalancerDescriptions[].LoadBalancerName' | tr '\n' ' ') || ALL_CLASSIC_ELBS=""

if [[ -n "${ALL_CLASSIC_ELBS}" ]]; then
  # Get tags for all ELBs in batches of 20 (API limit) and filter by ownership tag
  OWNED_ELB_NAMES=""
  read -ra ELB_ARRAY <<< "${ALL_CLASSIC_ELBS}"
  for ((i=0; i<${#ELB_ARRAY[@]}; i+=20)); do
    BATCH=("${ELB_ARRAY[@]:i:20}")
    BATCH_NAMES="${BATCH[*]}"

    # Try batch query first
    set +e
    BATCH_TAGS_OUTPUT=$(aws_query_safe "describe tags for Classic ELB batch" \
        aws elb describe-tags --load-balancer-names ${BATCH_NAMES} --output json)
    BATCH_EXIT=$?
    set -e

    if [[ ${BATCH_EXIT} -eq 0 ]]; then
      # Batch succeeded, extract owned ELBs
      BATCH_OWNED=$(echo "${BATCH_TAGS_OUTPUT}" | jq -r --arg infra "kubernetes.io/cluster/${INFRA_ID}" --arg value "owned" \
        '.TagDescriptions[] | select((.Tags // []) | any(.Key == $infra and .Value == $value)) | .LoadBalancerName' | tr '\n' ' ') || BATCH_OWNED=""
      OWNED_ELB_NAMES="${OWNED_ELB_NAMES} ${BATCH_OWNED}"
    else
      # Batch failed (possibly LoadBalancerNotFound), retry one-by-one
      echo "INFO: Batch ELB tag query failed, retrying individually for batch starting at index $i"
      for elb_name in ${BATCH_NAMES}; do
        set +e
        SINGLE_TAG_OUTPUT=$(aws_query_safe "query tags for Classic ELB ${elb_name}" \
            aws elb describe-tags --load-balancer-names "${elb_name}" --output json)
        SINGLE_EXIT=$?
        set -e

        if [[ ${SINGLE_EXIT} -eq 0 ]]; then
          SINGLE_OWNED=$(echo "${SINGLE_TAG_OUTPUT}" | jq -r --arg infra "kubernetes.io/cluster/${INFRA_ID}" --arg value "owned" \
            '.TagDescriptions[] | select((.Tags // []) | any(.Key == $infra and .Value == $value)) | .LoadBalancerName' | tr '\n' ' ') || SINGLE_OWNED=""
          OWNED_ELB_NAMES="${OWNED_ELB_NAMES} ${SINGLE_OWNED}"
        fi
        # On failure, aws_query_safe already logged the redacted reason
      done
    fi
  done

  # Trim whitespace
  OWNED_ELB_NAMES=$(echo ${OWNED_ELB_NAMES} | xargs)

  if [[ -n "${OWNED_ELB_NAMES}" ]]; then
    # Try batch request first
    set +e
    BATCH_ELB_OUTPUT=$(aws_query_safe "describe owned classic load balancers" \
        aws elb describe-load-balancers --load-balancer-names ${OWNED_ELB_NAMES} --output json)
    BATCH_ELB_EXIT=$?
    set -e

    if [[ ${BATCH_ELB_EXIT} -eq 0 ]]; then
      # Batch succeeded
      LOAD_BALANCERS_JSON=$(echo "${BATCH_ELB_OUTPUT}" | jq '[
        .LoadBalancerDescriptions[] |
        if .SourceSecurityGroup then
          .SourceSecurityGroup.OwnerAlias |= (if type == "string" and test("^[0-9]{12}$") then "REDACTED" else . end)
        else . end |
        if .ListenerDescriptions then
          .ListenerDescriptions |= map(
            if .Listener.SSLCertificateId then
              .Listener.SSLCertificateId |= gsub(":[0-9]{12}:"; ":REDACTED:")
            else . end
          )
        else . end
      ]') || LOAD_BALANCERS_JSON="[]"
    else
      # Batch failed (possibly LoadBalancerNotFound), retry one-by-one
      echo "INFO: Batch Classic ELB describe failed, retrying individually"
      LOAD_BALANCERS_JSON="[]"
      for elb_name in ${OWNED_ELB_NAMES}; do
        set +e
        SINGLE_ELB_OUTPUT=$(aws_query_safe "describe classic load balancer ${elb_name}" \
            aws elb describe-load-balancers --load-balancer-names "${elb_name}" --output json)
        SINGLE_ELB_EXIT=$?
        set -e

        if [[ ${SINGLE_ELB_EXIT} -eq 0 ]]; then
          SINGLE_ELB_JSON=$(echo "${SINGLE_ELB_OUTPUT}" | jq '[
            .LoadBalancerDescriptions[] |
            if .SourceSecurityGroup then
              .SourceSecurityGroup.OwnerAlias |= (if type == "string" and test("^[0-9]{12}$") then "REDACTED" else . end)
            else . end |
            if .ListenerDescriptions then
              .ListenerDescriptions |= map(
                if .Listener.SSLCertificateId then
                  .Listener.SSLCertificateId |= gsub(":[0-9]{12}:"; ":REDACTED:")
                else . end
              )
            else . end
          ]') || SINGLE_ELB_JSON="[]"
          LOAD_BALANCERS_JSON=$(echo "${LOAD_BALANCERS_JSON}" | jq --argjson single "${SINGLE_ELB_JSON}" '. + $single')
        else
          echo "WARNING: Failed to describe Classic ELB ${elb_name}, skipping" >&2
        fi
      done
    fi
  else
    LOAD_BALANCERS_JSON="[]"
  fi
else
  LOAD_BALANCERS_JSON="[]"
fi

# Query Load Balancers V2 (ALB/NLB) - check tags via ARNs
echo "Fetching application/network load balancers..."
# Determine the set of owned ELBv2 ARNs. When regional tag discovery succeeded,
# use the exact ARNs it returned. When it failed, fall back to enumerating all
# ELBv2 load balancers and verifying ownership via native tags (never by name).
OWNED_LB_V2_ARNS=$(echo "${TAGGED_RESOURCES}" | grep 'elasticloadbalancing:[^:]*:[^:]*:loadbalancer/' || true)
if [[ -z "${OWNED_LB_V2_ARNS}" && ${TAGGED_RESOURCES_EXIT_CODE} -ne 0 ]]; then
  echo "INFO: Regional discovery unavailable; enumerating ELBv2 and verifying ownership via native tags"
  ALL_LB_V2_ARNS=$(aws_query_safe "list application/network load balancers" \
      aws elbv2 describe-load-balancers --output json | \
      jq -r '.LoadBalancers[].LoadBalancerArn') || ALL_LB_V2_ARNS=""
  if [[ -n "${ALL_LB_V2_ARNS}" ]]; then
    mapfile -t LB_V2_ARRAY <<< "${ALL_LB_V2_ARNS}"
    # describe-tags accepts up to 20 resource ARNs per call
    for ((i=0; i<${#LB_V2_ARRAY[@]}; i+=20)); do
      LB_BATCH=("${LB_V2_ARRAY[@]:i:20}")
      LB_TAGS_OUTPUT=$(aws_query_safe "describe tags for ELBv2 batch" \
          aws elbv2 describe-tags --resource-arns "${LB_BATCH[@]}" --output json) || LB_TAGS_OUTPUT=""
      if [[ -n "${LB_TAGS_OUTPUT}" ]]; then
        BATCH_OWNED=$(echo "${LB_TAGS_OUTPUT}" | jq -r --arg infra "kubernetes.io/cluster/${INFRA_ID}" --arg value "owned" \
          '.TagDescriptions[] | select((.Tags // []) | any(.Key == $infra and .Value == $value)) | .ResourceArn') || BATCH_OWNED=""
        if [[ -n "${BATCH_OWNED}" ]]; then
          OWNED_LB_V2_ARNS="${OWNED_LB_V2_ARNS}${BATCH_OWNED}"$'\n'
        fi
      else
        # Batch failed (e.g. one ARN became stale / LoadBalancerNotFound);
        # retry each ARN individually so surviving owned LBs are not dropped.
        echo "INFO: ELBv2 tag batch failed; retrying ARNs individually"
        for lb_arn in "${LB_BATCH[@]}"; do
          SINGLE_LB_TAGS=$(aws_query_safe "describe tags for ELBv2 ${lb_arn}" \
              aws elbv2 describe-tags --resource-arns "${lb_arn}" --output json) || SINGLE_LB_TAGS=""
          if [[ -n "${SINGLE_LB_TAGS}" ]]; then
            SINGLE_OWNED=$(echo "${SINGLE_LB_TAGS}" | jq -r --arg infra "kubernetes.io/cluster/${INFRA_ID}" --arg value "owned" \
              '.TagDescriptions[] | select((.Tags // []) | any(.Key == $infra and .Value == $value)) | .ResourceArn') || SINGLE_OWNED=""
            if [[ -n "${SINGLE_OWNED}" ]]; then
              OWNED_LB_V2_ARNS="${OWNED_LB_V2_ARNS}${SINGLE_OWNED}"$'\n'
            fi
          fi
        done
      fi
    done
    # Drop any blank lines introduced while accumulating
    OWNED_LB_V2_ARNS=$(echo "${OWNED_LB_V2_ARNS}" | grep -v '^[[:space:]]*$' || true)
  fi
fi
if [[ -n "${OWNED_LB_V2_ARNS}" ]]; then
  # Use temp file to avoid 128KB kernel arg limit with large ARN lists
  LB_ARNS_FILE=$(mktemp)
  echo "${OWNED_LB_V2_ARNS}" | jq -R -s 'split("\n") | map(select(length > 0))' > "${LB_ARNS_FILE}"
  LOAD_BALANCERS_V2_JSON=$(aws_query_safe "describe application/network load balancers" \
      aws elbv2 describe-load-balancers --output json | \
      jq --slurpfile arns "${LB_ARNS_FILE}" '[
        .LoadBalancers[] |
        select(.LoadBalancerArn as $arn | $arns[0] | index($arn)) |
        .LoadBalancerArn |= gsub(":[0-9]{12}:"; ":REDACTED:") |
        if .AvailabilityZones then
          .AvailabilityZones |= map(
            if .LoadBalancerAddresses then
              .LoadBalancerAddresses |= map(
                if .IpAddress then .IpAddress = "REDACTED" else . end |
                if .IPv6Address then .IPv6Address = "REDACTED" else . end
              )
            else . end
          )
        else . end
      ]') || LOAD_BALANCERS_V2_JSON="[]"
  rm -f "${LB_ARNS_FILE}"
else
  LOAD_BALANCERS_V2_JSON="[]"
fi

# Query Target Groups
echo "Fetching target groups..."
TG_ARNS=$(echo "${TAGGED_RESOURCES}" | grep 'elasticloadbalancing:[^:]*:[^:]*:targetgroup/' || true)
if [[ -n "${TG_ARNS}" ]]; then
  # Use temp file to avoid 128KB kernel arg limit with large ARN lists
  TG_ARNS_FILE=$(mktemp)
  echo "${TG_ARNS}" | jq -R -s 'split("\n") | map(select(length > 0))' > "${TG_ARNS_FILE}"
  TARGET_GROUPS_JSON=$(aws_query_safe "describe target groups" \
      aws elbv2 describe-target-groups --output json | \
      jq --slurpfile arns "${TG_ARNS_FILE}" '[
        .TargetGroups[] |
        select(.TargetGroupArn as $arn | $arns[0] | index($arn)) |
        .TargetGroupArn |= gsub(":[0-9]{12}:"; ":REDACTED:") |
        if .LoadBalancerArns then
          .LoadBalancerArns |= map(gsub(":[0-9]{12}:"; ":REDACTED:"))
        else . end
      ]') || TARGET_GROUPS_JSON="[]"
  rm -f "${TG_ARNS_FILE}"
else
  TARGET_GROUPS_JSON="[]"
fi

# Query S3 Buckets
if [[ -n "${S3_BUCKETS}" ]]; then
  echo "Fetching S3 bucket details..."
  S3_BUCKETS_JSON="[]"
  for bucket in ${S3_BUCKETS}; do
    BUCKET_OUTPUT=$(aws_query_safe "get location for S3 bucket ${bucket}" \
        aws s3api get-bucket-location --bucket "${bucket}" --output json) || BUCKET_OUTPUT=""
    if [[ -n "${BUCKET_OUTPUT}" ]]; then
      # Normalize the location constraint to a region: a null constraint means
      # us-east-1 and the "EU" alias means eu-west-1; other values are regions.
      BUCKET_INFO=$(echo "${BUCKET_OUTPUT}" | jq --arg name "${bucket}" '{
        BucketName: $name,
        Location: (if .LocationConstraint == null then "us-east-1"
                   elif .LocationConstraint == "EU" then "eu-west-1"
                   else .LocationConstraint end)
      }' 2>/dev/null) || BUCKET_INFO=""
    else
      BUCKET_INFO=""
    fi

    if [[ -n "${BUCKET_INFO}" ]]; then
      S3_BUCKETS_JSON=$(echo "${S3_BUCKETS_JSON}" | jq --argjson bucket "${BUCKET_INFO}" '. + [$bucket]')
    else
      # Keep bucket even if location lookup failed, mark location as unknown
      BUCKET_INFO=$(jq -n --arg name "${bucket}" '{BucketName: $name, Location: "unknown"}')
      S3_BUCKETS_JSON=$(echo "${S3_BUCKETS_JSON}" | jq --argjson bucket "${BUCKET_INFO}" '. + [$bucket]')
    fi
  done
else
  S3_BUCKETS_JSON="[]"
fi

# Query KMS Keys
if [[ -n "${KMS_KEY_IDS}" ]]; then
  echo "Fetching KMS key details..."
  KMS_KEYS_JSON="[]"
  for key_id in ${KMS_KEY_IDS}; do
    KEY_OUTPUT=$(aws_query_safe "describe KMS key ${key_id}" \
        aws kms describe-key --key-id "${key_id}" --output json) || KEY_OUTPUT=""
    if [[ -n "${KEY_OUTPUT}" ]]; then
      KEY_INFO=$(echo "${KEY_OUTPUT}" | jq '.KeyMetadata |
        .AWSAccountId = "REDACTED" |
        .Arn |= gsub(":[0-9]{12}:"; ":REDACTED:") |
        if .MultiRegionConfiguration then
          .MultiRegionConfiguration |= (
            if .PrimaryKey then
              .PrimaryKey.Arn |= gsub(":[0-9]{12}:"; ":REDACTED:")
            else . end |
            if .ReplicaKeys then
              .ReplicaKeys |= map(.Arn |= gsub(":[0-9]{12}:"; ":REDACTED:"))
            else . end
          )
        else . end
      ' 2>/dev/null) || KEY_INFO="{}"
      if [[ "${KEY_INFO}" != "{}" ]]; then
        KMS_KEYS_JSON=$(echo "${KMS_KEYS_JSON}" | jq --argjson key "${KEY_INFO}" '. + [$key]')
      fi
    fi
  done
else
  KMS_KEYS_JSON="[]"
fi

# Query IAM Roles
if [[ -n "${IAM_ROLE_NAMES}" ]]; then
  echo "Fetching IAM role details..."
  IAM_ROLES_JSON="[]"
  for role_name in ${IAM_ROLE_NAMES}; do
    ROLE_OUTPUT=$(aws_query_safe "get IAM role ${role_name}" \
        aws iam get-role --role-name="${role_name}" --output json) || ROLE_OUTPUT=""
    if [[ -n "${ROLE_OUTPUT}" ]]; then
      # Verify ownership tag is still present in the get-role response
      ROLE_HAS_TAG=$(echo "${ROLE_OUTPUT}" | jq -r --arg cluster "kubernetes.io/cluster/${INFRA_ID}" --arg value "owned" \
        '.Role.Tags // [] | any(.Key == $cluster and .Value == $value)' 2>/dev/null) || ROLE_HAS_TAG="false"
      if [[ "${ROLE_HAS_TAG}" == "true" ]]; then
        ROLE_INFO=$(echo "${ROLE_OUTPUT}" | jq '.Role |
          .Arn |= gsub(":[0-9]{12}:"; ":REDACTED:") |
          .AssumeRolePolicyDocument = "REDACTED" |
          if .PermissionsBoundary then
            .PermissionsBoundary.PermissionsBoundaryArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
          else . end
        ' 2>/dev/null) || ROLE_INFO="{}"
        if [[ "${ROLE_INFO}" != "{}" ]]; then
          IAM_ROLES_JSON=$(echo "${IAM_ROLES_JSON}" | jq --argjson role "${ROLE_INFO}" '. + [$role]')
        fi
      fi
    fi
  done
else
  IAM_ROLES_JSON="[]"
fi

# Query IAM Instance Profiles
if [[ -n "${IAM_PROFILE_NAMES}" ]]; then
  echo "Fetching IAM instance profile details..."
  IAM_PROFILES_JSON="[]"
  for profile_name in ${IAM_PROFILE_NAMES}; do
    PROFILE_OUTPUT=$(aws_query_safe "get IAM instance profile ${profile_name}" \
        aws iam get-instance-profile --instance-profile-name="${profile_name}" --output json) || PROFILE_OUTPUT=""
    if [[ -n "${PROFILE_OUTPUT}" ]]; then
      PROFILE_INFO=$(echo "${PROFILE_OUTPUT}" | jq '.InstanceProfile |
        .Arn |= gsub(":[0-9]{12}:"; ":REDACTED:") |
        .Roles |= map(
          .Arn |= gsub(":[0-9]{12}:"; ":REDACTED:") |
          .AssumeRolePolicyDocument = "REDACTED" |
          if .PermissionsBoundary then
            .PermissionsBoundary.PermissionsBoundaryArn |= gsub(":[0-9]{12}:"; ":REDACTED:")
          else . end
        )
      ' 2>/dev/null) || PROFILE_INFO="{}"
      if [[ "${PROFILE_INFO}" != "{}" ]]; then
        IAM_PROFILES_JSON=$(echo "${IAM_PROFILES_JSON}" | jq --argjson profile "${PROFILE_INFO}" '. + [$profile]')
      fi
    fi
  done
else
  IAM_PROFILES_JSON="[]"
fi

# Query Route53 Hosted Zones
if [[ -n "${HOSTED_ZONE_IDS}" ]]; then
  echo "Fetching Route53 hosted zone details..."
  HOSTED_ZONES_JSON="[]"
  for zone_id in ${HOSTED_ZONE_IDS}; do
    ZONE_OUTPUT=$(aws_query_safe "get Route53 hosted zone ${zone_id}" \
        aws route53 get-hosted-zone --id "${zone_id}" --output json) || ZONE_OUTPUT=""
    if [[ -n "${ZONE_OUTPUT}" ]]; then
      ZONE_INFO=$(echo "${ZONE_OUTPUT}" | jq '.HostedZone' 2>/dev/null) || ZONE_INFO="{}"
      if [[ "${ZONE_INFO}" != "{}" ]]; then
        HOSTED_ZONES_JSON=$(echo "${HOSTED_ZONES_JSON}" | jq --argjson zone "${ZONE_INFO}" '. + [$zone]')
      fi
    fi
  done
else
  HOSTED_ZONES_JSON="[]"
fi

# Combine all collections into a single JSON object.
# Each collection's JSON is written to a temp file and read via --slurpfile so
# large inventories are never passed as command-line args (128KB kernel limit).
# Each entry is "Key=<json>"; the key (which never contains '=') is split off on
# the first '='. The order below determines the key order in the combined
# artifact.
COLLECTIONS=(
    "Instances=${INSTANCES_JSON}"
    "Volumes=${VOLUMES_JSON}"
    "VPCs=${VPCS_JSON}"
    "Subnets=${SUBNETS_JSON}"
    "SecurityGroups=${SECURITY_GROUPS_JSON}"
    "LoadBalancers=${LOAD_BALANCERS_JSON}"
    "LoadBalancersV2=${LOAD_BALANCERS_V2_JSON}"
    "TargetGroups=${TARGET_GROUPS_JSON}"
    "RouteTables=${ROUTE_TABLES_JSON}"
    "InternetGateways=${INTERNET_GATEWAYS_JSON}"
    "NatGateways=${NAT_GATEWAYS_JSON}"
    "ElasticIps=${ELASTIC_IPS_JSON}"
    "NetworkInterfaces=${NETWORK_INTERFACES_JSON}"
    "VpcEndpoints=${VPC_ENDPOINTS_JSON}"
    "NetworkAcls=${NETWORK_ACLS_JSON}"
    "DhcpOptions=${DHCP_OPTIONS_JSON}"
    "VpcPeerings=${VPC_PEERINGS_JSON}"
    "S3Buckets=${S3_BUCKETS_JSON}"
    "KmsKeys=${KMS_KEYS_JSON}"
    "IamRoles=${IAM_ROLES_JSON}"
    "IamProfiles=${IAM_PROFILES_JSON}"
    "HostedZones=${HOSTED_ZONES_JSON}"
)

TEMP_JSON_DIR=$(mktemp -d)
trap 'rm -rf "${TEMP_JSON_DIR}"' EXIT

FRAGMENT_FILES=()
idx=0
for entry in "${COLLECTIONS[@]}"; do
    key="${entry%%=*}"
    value="${entry#*=}"
    value_file="${TEMP_JSON_DIR}/${key}.json"
    # Default to an empty array if a collection is unset/empty.
    printf '%s' "${value:-[]}" > "${value_file}"
    fragment_file=$(printf '%s/fragment-%02d.json' "${TEMP_JSON_DIR}" "${idx}")
    jq -n --arg key "${key}" --slurpfile value "${value_file}" \
        '{($key): ($value[0] // [])}' > "${fragment_file}"
    FRAGMENT_FILES+=("${fragment_file}")
    idx=$((idx + 1))
done

# Merge and redact entirely within the private temp dir, then publish the
# sanitized result to the artifact path in a single move. This ensures an
# interrupted or failed sweep can never leave a less-redacted file at
# ${JSON_FILE} for Prow to collect.
MERGED_TMP="${TEMP_JSON_DIR}/merged.json"
SWEEP_TMP="${TEMP_JSON_DIR}/swept.json"

# Merge fragments in order (jq objects preserve insertion order).
jq -s 'add' "${FRAGMENT_FILES[@]}" > "${MERGED_TMP}"

# Defense-in-depth: sweep the assembled inventory for account IDs embedded in
# ARNs (":<12 digits>:") that the per-field rules above might miss, e.g. a new
# ARN-bearing field added by AWS, or an ARN carried verbatim in a resource tag
# value (e.g. the aws:cloudformation:stack-id tag). Scoped to ARN colons to
# avoid false positives on bare 12-digit numbers (counts, epoch-ms timestamps).
# Fail closed: the sweep is the only redaction covering tag-embedded ARNs, so if
# it fails we do NOT publish the detailed JSON rather than risk leaking account
# IDs into public Prow artifacts.
if jq '(.. | strings) |= gsub(":(?<acct>[0-9]{12}):"; ":REDACTED:")' "${MERGED_TMP}" > "${SWEEP_TMP}" 2>/dev/null; then
    mv "${SWEEP_TMP}" "${JSON_FILE}"
    echo "Raw JSON written to ${JSON_FILE}"
else
    # Remove any pre-existing file so a stale inventory is never reported by the
    # summary or propagated to ${SHARED_DIR} as if it were current.
    rm -f "${JSON_FILE}"
    echo "ERROR: ARN account-ID sweep failed; withholding detailed JSON to avoid leaking account IDs" >&2
fi

# Parse JSON into human-readable summary. Only runs when the detailed JSON was
# published (i.e. the redaction sweep succeeded); otherwise record why it was
# withheld. Counts are integers and carry no sensitive data.
{
    echo "============================================"
    echo "AWS Cluster Resource Summary"
    echo "Infra ID:       ${INFRA_ID}"
    echo "Region:         ${AWS_REGION}"
    echo "Timestamp:      $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "============================================"
    echo ""

    if [[ -f "${JSON_FILE}" ]]; then
        # Resource counts by type, derived generically from the JSON keys.
        echo "--- Resource Inventory ---"
        jq -r '
          (to_entries | map(.key | length) | max + 2) as $w
          | to_entries[]
          | "  " + ((.key + ":") | . + (" " * ($w - length))) + "\(.value | length)"
        ' "${JSON_FILE}"
        echo ""
        echo "Full per-resource detail: aws-cluster-describe.json"
    else
        echo "Detailed inventory withheld: the account-ID redaction sweep failed,"
        echo "so aws-cluster-describe.json was not published to avoid leaking account IDs."
    fi
    echo "============================================"

} > "${SUMMARY_FILE}" 2>&1

# Copy the output file to a shared directory so that it can be read by later
# Steps (only if it was published).
if [[ -f "${JSON_FILE}" ]]; then
    cp "${JSON_FILE}" "${SHARED_DIR}/aws-cluster-describe.json"
fi

echo "Summary written to ${SUMMARY_FILE}"
