#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

STS=${STS:-true}
HOSTED_CP=${HOSTED_CP:-false}
COMPUTE_MACHINE_TYPE=${COMPUTE_MACHINE_TYPE:-"m5.xlarge"}
OPENSHIFT_VERSION=${OPENSHIFT_VERSION:-}
EC_BUILD=${EC_BUILD:-false}
MULTI_AZ=${MULTI_AZ:-false}
EC2_METADATA_HTTP_TOKENS=${EC2_METADATA_HTTP_TOKENS:-"optional"}
ENABLE_AUTOSCALING=${ENABLE_AUTOSCALING:-false}
ETCD_ENCRYPTION=${ETCD_ENCRYPTION:-false}
STORAGE_ENCRYPTION=${STORAGE_ENCRYPTION:-false}
DISABLE_WORKLOAD_MONITORING=${DISABLE_WORKLOAD_MONITORING:-false}
DISABLE_SCP_CHECKS=${DISABLE_SCP_CHECKS:-false}
EXTERNAL_AUTH_PROVIDERS_ENABLED=${EXTERNAL_AUTH_PROVIDERS_ENABLED:-false}
ENABLE_BYOVPC=${ENABLE_BYOVPC:-false}
ENABLE_PROXY=${ENABLE_PROXY:-false}
BYO_OIDC=${BYO_OIDC:-false}
ENABLE_AUDIT_LOG=${ENABLE_AUDIT_LOG:-false}
FIPS=${FIPS:-false}
POD_CIDR=${POD_CIDR:-""}
PRIVATE=${PRIVATE:-false}
PRIVATE_LINK=${PRIVATE_LINK:-false}
PRIVATE_DEFAULT_INGRESS=${PRIVATE_DEFAULT_INGRESS:-false}
PRIVATE_SUBNET_ONLY="false"
ENABLE_SHARED_VPC=${ENABLE_SHARED_VPC:-"no"}
CLUSTER_SECTOR=${CLUSTER_SECTOR:-}
ADDITIONAL_SECURITY_GROUP=${ADDITIONAL_SECURITY_GROUP:-false}
NO_CNI=${NO_CNI:-false}
CONFIGURE_CLUSTER_AUTOSCALER=${CONFIGURE_CLUSTER_AUTOSCALER:-false}
CLUSTER_PREFIX=$(head -n 1 "${SHARED_DIR}/cluster-prefix")

log(){
    echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

get_channel_versions() {
  local channel="$1"
  local cmd="rosa list versions --channel-group ${channel} -o json"
  if [[ "$HOSTED_CP" == "true" ]]; then
    cmd="$cmd --hosted-cp"
  fi

  if [[ ${AVAILABLE_UPGRADE} == "yes" ]] ; then
    cmd="$cmd | jq -r '.[] | select(.available_upgrades!=null) .raw_id'"
  else

    cmd="$cmd | jq -r '.[].raw_id'"
  fi
  eval $cmd
}

find_version_in_channel() {
  local channel="$1"
  local target_version="$2"
  local search_type="$3"

  log "Checking ${channel} channel${target_version:+ for ${search_type} version ${target_version}}..."

  local channel_versions
  channel_versions=$(get_channel_versions "${channel}")

  if [[ -z "${channel_versions}" ]]; then
    log "No versions found in ${channel} channel"
    return 1
  fi

  log "Found versions in ${channel} channel"

  local found_version=""
  case "${search_type}" in
    "latest")
      if [[ "$EC_BUILD" == "true" ]]; then
        found_version=$(echo "$channel_versions" | grep -i ec | head -1 || true)
      else
        found_version=$(echo "$channel_versions" | head -1 || true)
      fi
      ;;
    "pattern")
      if [[ "$EC_BUILD" == "true" ]]; then
        found_version=$(echo "$channel_versions" | grep -E "^${target_version}" | grep -i ec | head -1 || true)
      else
        found_version=$(echo "$channel_versions" | grep -E "^${target_version}" | head -1 || true)
      fi
      ;;
    "exact")
      found_version=$(echo "$channel_versions" | grep -x "${target_version}" || true)
      ;;
  esac

  if [[ -n "$found_version" ]]; then
    echo "$found_version"
    return 0
  else
    case "${search_type}" in
      "latest") log "No suitable version found in ${channel} channel" ;;
      "pattern") log "Version pattern ${target_version} not found in ${channel} channel" ;;
      "exact") log "Exact version ${target_version} not found in ${channel} channel" ;;
    esac
    return 1
  fi
}

# Multi-channel version search
search_across_channels() {
  local target_version="$1"
  local search_type="$2"

  IFS=',' read -r -a CHANNEL_GROUP_ARRAY <<< "${CHANNEL_GROUP// /}"

  for GROUP in "${CHANNEL_GROUP_ARRAY[@]}"; do
    if found_version=$(find_version_in_channel "${GROUP}" "${target_version}" "${search_type}"); then
      OPENSHIFT_VERSION="$found_version"
      CHANNEL_GROUP="${GROUP}"
      log "Proceeding with ${GROUP} channel group"
      return 0
    fi
  done

  log "Error: No versions found in any of the specified channel groups: ${CHANNEL_GROUP_ARRAY[*]}"
  exit 1
}

# Record Cluster Configurations
cluster_config_file="${SHARED_DIR}/cluster-config"
function record_cluster() {
  if [ $# -eq 2 ]; then
    location="."
    key=$1
    value=$2
  else
    location=".$1"
    key=$2
    value=$3
  fi

  payload=$(cat $cluster_config_file)
  if [[ "$value" == "true" ]] || [[ "$value" == "false" ]]; then
    echo $payload | jq "$location += {\"$key\":$value}" > $cluster_config_file
  else
    echo $payload | jq "$location += {\"$key\":\"$value\"}" > $cluster_config_file
  fi
}

# The rosa hypershift must be a STS cluster.
if [[ "$HOSTED_CP" == "true" ]]; then
  STS="true"
fi

# Define cluster name
CLUSTER_NAME=""
DOMAIN_PREFIX_SWITCH=""
if [[ ${ENABLE_SHARED_VPC} == "yes" ]] && [[ -e "${SHARED_DIR}/cluster-name" ]]; then
  # For Shared VPC cluster, cluster name is determined in the shared VPC
  #   provisioning steps (aws-provision-route53-private-hosted-zone or
  #   rosa-e2e-hcp-shared-vpc-prepare), as the Private Hosted Zone needs to be
  #   ready before installing a Shared VPC cluster
  CLUSTER_NAME=$(head -n 1 "${SHARED_DIR}/cluster-name")
else
  CLUSTER_NAME=${CLUSTER_NAME:-$CLUSTER_PREFIX}
  # For long cluster name enabled, append a "long_name_prefix_len" chars long random string to cluster name
  # Max possible prefix length is 14, hyppen is used 1 times, random string of length "long_name_prefix_len"
  # (14 + 1 + "long_name_prefix_len" = 54 )
  MAX_CLUSTER_NAME_LENGTH=54
  if [[ "$LONG_CLUSTER_NAME_ENABLED" == "true" ]]; then
    long_name_prefix_len=$(( MAX_CLUSTER_NAME_LENGTH - $(echo -n "$CLUSTER_NAME" | wc -c) - 1 ))
    long_name_prefix=$(head /dev/urandom | tr -dc 'a-z0-9' | head -c $long_name_prefix_len)
    CLUSTER_NAME="$CLUSTER_PREFIX-$long_name_prefix"
  fi

  #set the domain prefix of length (<=15)
  MAX_DOMAIN_PREFIX_LENGTH=15
  if [[ "$SPECIFY_DOMAIN_PREFIX" == "true" ]]; then
    first_char=$(head /dev/urandom | tr -dc 'a-z' | head -c 1)
    remaining_chars=$(head /dev/urandom | tr -dc 'a-z0-9' | head -c $((MAX_DOMAIN_PREFIX_LENGTH - 1)))
    DOMAIN_PREFIX="$first_char$remaining_chars"
    DOMAIN_PREFIX_SWITCH="--domain-prefix $DOMAIN_PREFIX"
  fi
  #else the domain prefix will be auto generated.
fi
echo "${CLUSTER_NAME}" > "${SHARED_DIR}/cluster-name"

# Configure aws
CLOUD_PROVIDER_REGION=${LEASED_RESOURCE}
if [[ ! -z "$REGION" ]]; then
  CLOUD_PROVIDER_REGION="${REGION}"
fi

AWSCRED="${CLUSTER_PROFILE_DIR}/.awscred"
if [[ -f "${AWSCRED}" ]]; then
  export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
  export AWS_DEFAULT_REGION="${CLOUD_PROVIDER_REGION}"
else
  echo "Did not find compatible cloud provider cluster_profile"
  exit 1
fi

read_profile_file() {
  local file="${1}"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

# Log in
SSO_CLIENT_ID=$(read_profile_file "sso-client-id")
SSO_CLIENT_SECRET=$(read_profile_file "sso-client-secret")
ROSA_TOKEN=$(read_profile_file "ocm-token")

# DNS diagnostics for login endpoints
log "Running DNS diagnostics for sso.redhat.com..."
if command -v dig &>/dev/null; then
  echo "  A records:    $(dig +short sso.redhat.com A 2>&1 || true)"
  echo "  AAAA records: $(dig +short sso.redhat.com AAAA 2>&1 || true)"
elif command -v getent &>/dev/null; then
  echo "  DNS resolution (getent ahosts):"
  getent ahosts sso.redhat.com 2>&1 || true
else
  echo "  Note: neither dig nor getent available, skipping DNS diagnostics"
fi

# Login with retry logic for transient network errors
LOGIN_MAX_RETRIES=3
LOGIN_RETRY_DELAY=30
login_exit_code=1
login_output=""

for login_attempt in $(seq 1 ${LOGIN_MAX_RETRIES}); do
  echo "Login attempt ${login_attempt} of ${LOGIN_MAX_RETRIES}..."

  set +o errexit
  if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
    echo "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
    login_output=$(rosa login --env "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}" 2>&1)
    login_exit_code=$?
    if [[ ${login_exit_code} -eq 0 ]]; then
      login_output=$(ocm login --url "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}" 2>&1)
      login_exit_code=$?
    fi
  elif [[ -n "${ROSA_TOKEN}" ]]; then
    echo "Logging into ${OCM_LOGIN_ENV} with offline token"
    login_output=$(rosa login --env "${OCM_LOGIN_ENV}" --token "${ROSA_TOKEN}" 2>&1)
    login_exit_code=$?
    if [[ ${login_exit_code} -eq 0 ]]; then
      login_output=$(ocm login --url "${OCM_LOGIN_ENV}" --token "${ROSA_TOKEN}" 2>&1)
      login_exit_code=$?
    fi
  else
    echo "Cannot login! You need to securely supply SSO credentials or an ocm-token!"
    exit 1
  fi
  set -o errexit

  if [[ ${login_exit_code} -eq 0 ]]; then
    echo "Login successful"
    break
  fi

  # Check for transient network errors
  if [[ "${login_output}" =~ "network is unreachable" ]] || \
     [[ "${login_output}" =~ "connection refused" ]] || \
     [[ "${login_output}" =~ "dial tcp" ]] || \
     [[ "${login_output}" =~ "connection reset" ]] || \
     [[ "${login_output}" =~ "no such host" ]]; then
    echo "Transient network error detected: ${login_output}"
    if [[ ${login_attempt} -lt ${LOGIN_MAX_RETRIES} ]]; then
      echo "Retrying in ${LOGIN_RETRY_DELAY} seconds..."
      sleep ${LOGIN_RETRY_DELAY}
    else
      echo "[INFRA] Login failed due to build farm network issue — not a ROSA test failure"
      echo "${login_output}"
      exit 1
    fi
  else
    echo "Login failed with non-retryable error:"
    echo "${login_output}"
    exit 1
  fi
done
AWS_ACCOUNT_ID=$(rosa whoami --output json | jq -r '."AWS Account ID"')
AWS_ACCOUNT_ID_MASK=$(echo "${AWS_ACCOUNT_ID:0:4}***")

if [[ ${ENABLE_SHARED_VPC} == "yes" ]]; then
  if [[ ! -e "${CLUSTER_PROFILE_DIR}/.awscred_shared_account" ]]; then
    echo "Error: Shared VPC is enabled, but not find .awscred_shared_account, exit now"
    exit 1
  fi
  export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred_shared_account"

  SHARED_VPC_AWS_ACCOUNT_ID=$(aws sts get-caller-identity --output text | awk '{print $1}')
  SHARED_VPC_AWS_ACCOUNT_ID_MASK=$(echo "${SHARED_VPC_AWS_ACCOUNT_ID:0:4}***")

  # reset
  export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
fi

# Check whether the cluster with the same cluster name exists.
OLD_CLUSTER=$(rosa list clusters | { grep  ${CLUSTER_NAME} || true; })
if [[ ! -z "$OLD_CLUSTER" ]]; then
  # Previous cluster was orphaned somehow. Shut it down.
  log -e "A cluster with the name (${CLUSTER_NAME}) already exists and will need to be manually deleted; cluster: \n${OLD_CLUSTER}"
  exit 1
fi

# Get the openshift version
version_cmd="rosa list versions --channel-group ${CHANNEL_GROUP} -o json"
if [[ "$HOSTED_CP" == "true" ]]; then
  version_cmd="$version_cmd --hosted-cp"
fi
if [[ ${AVAILABLE_UPGRADE} == "yes" ]] ; then
  # shellcheck disable=SC2089
  version_cmd="$version_cmd | jq -r '.[] | select(.available_upgrades!=null) .raw_id'"
else
  version_cmd="$version_cmd | jq -r '.[].raw_id'"
fi
versionList=$(eval $version_cmd)
echo -e "Available cluster versions:\n${versionList}"

# Resolve version from offset when OPENSHIFT_VERSION is not explicitly set
if [[ -z "$OPENSHIFT_VERSION" && -n "${VERSION_OFFSET_FROM_LATEST:-}" ]]; then
  readarray -t y_streams < <(echo "$versionList" | cut -d'.' -f1,2 | sort -Vu)
  total=${#y_streams[@]}
  offset=${VERSION_OFFSET_FROM_LATEST}
  source_index=$((total - offset - 1))
  if (( source_index < 0 )); then
    log "ERROR: Not enough Y-streams for offset ${offset}. Have ${total}: ${y_streams[*]}"
    exit 1
  fi
  OPENSHIFT_VERSION=${y_streams[$source_index]}
  log "Resolved version from offset ${offset}: ${OPENSHIFT_VERSION} (available Y-streams: ${y_streams[*]})"
fi

# Use the version resolved by account-roles-create so cluster provisioning uses
# the same explicit, minimum-supported, default, or fallback version.
if [[ -f "${SHARED_DIR}/openshift_version" ]]; then
  RESOLVED_VERSION=$(cat "${SHARED_DIR}/openshift_version")
  REQUESTED_MAJOR_MINOR=$(echo "${OPENSHIFT_VERSION}" | cut -d'.' -f1,2)
  RESOLVED_MAJOR_MINOR=$(echo "${RESOLVED_VERSION}" | cut -d'.' -f1,2)
  if [[ "${REQUESTED_MAJOR_MINOR}" =~ ^[0-9]+\.[0-9]+$ && "${REQUESTED_MAJOR_MINOR}" != "${RESOLVED_MAJOR_MINOR}" ]]; then
    log "ERROR: Requested version ${OPENSHIFT_VERSION} but account-roles resolved ${RESOLVED_VERSION}. Version ${OPENSHIFT_VERSION} may not be available for this cluster type."
    exit 1
  fi
  OPENSHIFT_VERSION="${RESOLVED_VERSION}"
  log "Using version ${OPENSHIFT_VERSION} from account-roles-create step"
fi

# If OPENSHIFT_VERSION is set to "release:latest", look at the environment variable
# supplied by CI for the payload to use. This only really works for nightlies. ROSA
# SRE has a job that polls the release controller and syncs new nightlies every 15 minutes,
# and it can take for up to 60 minutes in practice for the nightly to be available and listed
# from the ROSA CLI, so we keep retrying with a back off.
if [[ "$OPENSHIFT_VERSION" = "release:latest" ]]; then
  PAYLOAD_TAG=$(echo $ORIGINAL_RELEASE_IMAGE_LATEST | cut -d':' -f2)

  DELAY=60
  MAX_DELAY=360
  TIME_LIMIT=3600
  start_time=$(date +%s)

  while true; do
    versionList=$(eval $version_cmd)
    echo -e "Looking for $PAYLOAD_TAG in available cluster versions:\n${versionList}"
    # Check if image has been synced yet
    if echo "$versionList" | grep -q "$PAYLOAD_TAG"; then
      echo "$PAYLOAD_TAG is available from ROSA, continuing..."
      OPENSHIFT_VERSION=$PAYLOAD_TAG
      break
    fi

    current_time=$(date +%s)
    elapsed_time=$((current_time - start_time))

    # Don't wait longer than $TIME_LIMIT for the payload to be synced
    if [[ $elapsed_time -ge $TIME_LIMIT ]]; then
      minutes=$((TIME_LIMIT / 60))
      echo "Error: timed out after $minutes minutes waiting for $PAYLOAD_TAG to become available"
      exit 1
    fi

    # Wait for the current delay before retrying
    echo "Payload tag not found. Waiting for $DELAY seconds before retrying..."
    sleep $DELAY

    # Double the delay for exponential back-off, but cap it at the max delay
    DELAY=$((DELAY * 2))
    if [[ $DELAY -gt $MAX_DELAY ]]; then
       DELAY=$MAX_DELAY
    fi
  done
fi

if [[ -z "$OPENSHIFT_VERSION" ]]; then
  search_across_channels "" "latest"
elif [[ $OPENSHIFT_VERSION =~ ^[0-9]+\.[0-9]+$ ]]; then
  search_across_channels "$OPENSHIFT_VERSION" "pattern"
else
  search_across_channels "$OPENSHIFT_VERSION" "exact"
fi

if [[ -z "$OPENSHIFT_VERSION" ]]; then
  echo "Requested cluster version not available!"
  exit 1
fi

# if [[ "$CHANNEL_GROUP" != "stable" ]]; then
#   OPENSHIFT_VERSION="${OPENSHIFT_VERSION}-${CHANNEL_GROUP}"
# fi
log "Choosing openshift version ${OPENSHIFT_VERSION}"

# Record the OCP payload this run is testing (ROSAENG-76164).
# For release:latest nightlies this is the nightly payload tag; for pinned
# versions it is the resolved cluster version. Written before provisioning
# starts so the artifacts survive a failed install.
echo -n "${OPENSHIFT_VERSION}" > "${SHARED_DIR}/payload-tag"
echo -n "${OPENSHIFT_VERSION}" > "${ARTIFACT_DIR}/payload-tag"

# Add USER_TAGS to help with cloud cost and make sure to remove
# invalid tags so that CLI usage doesn't fail later.
# The [ and ] characters are considered invalid tags, which are
# used by CI accounts like "renovate[bot]".
TAG_Author=$(echo "${JOB_SPEC}" | jq -r '.refs.pulls[].author // empty' | tr -d '[]' || true)
if [[ -z "$TAG_Author" ]]; then
  TAG_Author=$(echo "${JOB_SPEC}" | jq -r '(.extra_refs // [])[] | .repo + "-" + .base_ref' | head -1 || true)
fi
TAG_Author=${TAG_Author:-"periodic"}
TAG_Pull_Number=${PULL_NUMBER:-"periodic"}
TAG_Job_Type=$JOB_TYPE
TAG_Job_Name=$(echo "${JOB_SPEC}" | jq -r '.job // empty' || true)
TAG_Job_Name=${TAG_Job_Name:-"unknown"}
TAG_CI="prow"
TAG_Cluster_Type=$([ "$HOSTED_CP" == "true" ] && echo -n "rosa-hcp" || echo -n "rosa")
TAGS="usage-user:${TAG_Author},usage-pull-request:${TAG_Pull_Number},usage-cluster-type:${TAG_Cluster_Type},usage-ci-type:${TAG_CI},usage-job-type:${TAG_Job_Type},usage-job-name:${TAG_Job_Name}"
if [[ ! -z "$CLUSTER_TAGS" ]]; then
  TAGS="${TAGS},${CLUSTER_TAGS}"
fi

# Record the configurations
cat > ${cluster_config_file} << EOF
{
  "name": "${CLUSTER_NAME}",
  "sts": ${STS},
  "hypershift": ${HOSTED_CP},
  "region": "${CLOUD_PROVIDER_REGION}",
  "version": {
    "channel_group": "${CHANNEL_GROUP}",
    "raw_id": "${OPENSHIFT_VERSION}",
    "major_version": "$(echo ${OPENSHIFT_VERSION} | awk -F. '{print $1"."$2}')"
  },
  "tags": "${TAGS}",
  "multi_az": ${MULTI_AZ},
  "disable_scp_checks": ${DISABLE_SCP_CHECKS},
  "disable_workload_monitoring": ${DISABLE_WORKLOAD_MONITORING},
  "etcd_encryption": ${ETCD_ENCRYPTION},
  "enable_customer_managed_key": ${STORAGE_ENCRYPTION},
  "fips": ${FIPS},
  "private": ${PRIVATE},
  "private_link": ${PRIVATE_LINK},
  "default_ingress_private": ${PRIVATE_DEFAULT_INGRESS}
}
EOF

# Switches
MULTI_AZ_SWITCH=""
if [[ "$MULTI_AZ" == "true" ]]; then
  MULTI_AZ_SWITCH="--multi-az"
fi

DISABLE_SCP_CHECKS_SWITCH=""
if [[ "$DISABLE_SCP_CHECKS" == "true" ]]; then
  DISABLE_SCP_CHECKS_SWITCH="--disable-scp-checks"
fi

DISABLE_WORKLOAD_MONITORING_SWITCH=""
if [[ "$DISABLE_WORKLOAD_MONITORING" == "true" ]] && [[ "$HOSTED_CP" == "false" ]]; then
  DISABLE_WORKLOAD_MONITORING_SWITCH="--disable-workload-monitoring"
fi

DEFAULT_MP_LABELS_SWITCH=""
if [[ ! -z "$DEFAULT_MACHINE_POOL_LABELS" ]] && [[ "$HOSTED_CP" == "false" ]]; then
  DEFAULT_MP_LABELS_SWITCH="--default-mp-labels ${DEFAULT_MACHINE_POOL_LABELS}"
  record_cluster "default_mp_labels" ${DEFAULT_MACHINE_POOL_LABELS}
fi

EC2_METADATA_HTTP_TOKENS_SWITCH=""
if [[ -n "${EC2_METADATA_HTTP_TOKENS}" && "$HOSTED_CP" == "false" ]]; then
  EC2_METADATA_HTTP_TOKENS_SWITCH="--ec2-metadata-http-tokens ${EC2_METADATA_HTTP_TOKENS}"
  record_cluster "ec2_metadata_http_tokens" ${EC2_METADATA_HTTP_TOKENS}
fi

COMPUTER_NODE_ZONES_SWITCH=""
if [[ ! -z "$AVAILABILITY_ZONES" ]]; then
  AVAILABILITY_ZONES=$(echo $AVAILABILITY_ZONES | sed -E "s|(\w+)|${CLOUD_PROVIDER_REGION}&|g")
  COMPUTER_NODE_ZONES_SWITCH="--availability-zones ${AVAILABILITY_ZONES}"
  record_cluster "availability_zones" ${AVAILABILITY_ZONES}
fi

COMPUTER_NODE_DISK_SIZE_SWITCH=""
if [[ ! -z "$WORKER_DISK_SIZE" ]]; then
    COMPUTER_NODE_DISK_SIZE_SWITCH="--worker-disk-size ${WORKER_DISK_SIZE}"
    record_cluster "worker_disk_size" ${WORKER_DISK_SIZE}
fi

AUDIT_LOG_SWITCH=""
if [[ "$ENABLE_AUDIT_LOG" == "true" ]]; then
  iam_role_arn=$(head -n 1 ${SHARED_DIR}/iam_role_arn)
  AUDIT_LOG_SWITCH="--audit-log-arn $iam_role_arn"
  record_cluster "audit_log_arn" $iam_role_arn
fi

BILLING_ACCOUNT_SWITCH=""
if [[ "$ENABLE_BILLING_ACCOUNT" == "yes" ]]; then
  BILLING_ACCOUNT=$(head -n 1 ${CLUSTER_PROFILE_DIR}/aws_billing_account)
  BILLING_ACCOUNT_SWITCH="--billing-account ${BILLING_ACCOUNT}"
  record_cluster "billing_account" ${BILLING_ACCOUNT}

  BILLING_ACCOUNT_MASK=$(echo "${BILLING_ACCOUNT:0:4}***")
fi

# If the node count is >=24 we enable autoscaling with max replicas set to the replica count so we can bypass the day2 rollout.
# This requires a second step in the waiting for nodes phase where we put the config back to the desired setup.
COMPUTE_NODES_SWITCH=""
if [[ ${REPLICAS} -ge 24 ]] && [[ "$HOSTED_CP" == "false" ]]; then
  MIN_REPLICAS=3
  MAX_REPLICAS=${REPLICAS}
  ENABLE_AUTOSCALING=true
fi
record_cluster "autoscaling" "enabled" ${ENABLE_AUTOSCALING}

if [[ "$ENABLE_AUTOSCALING" == "true" ]]; then
  if [[ ${MIN_REPLICAS} -ge 24 ]] && [[ "$HOSTED_CP" == "false" ]]; then
    MIN_REPLICAS=3
  fi
  COMPUTE_NODES_SWITCH="--enable-autoscaling --min-replicas ${MIN_REPLICAS} --max-replicas ${MAX_REPLICAS}"
  record_cluster "nodes" "install_nodes" ${MIN_REPLICAS}
  record_cluster "nodes" "min_replicas" ${MIN_REPLICAS}
  record_cluster "nodes" "max_replicas" ${MAX_REPLICAS}
else
  COMPUTE_NODES_SWITCH="--replicas ${REPLICAS}"
  record_cluster "nodes" "install_nodes" ${REPLICAS}
  record_cluster "nodes" "replicas" ${REPLICAS}
fi

CONFIGURE_CLUSTER_AUTOSCALER_SWITCH=""
if [[ "$ENABLE_AUTOSCALING" == "true" ]] && [[ "$CONFIGURE_CLUSTER_AUTOSCALER" == "true" ]] && [[ "$HOSTED_CP" == "false" ]]; then
  CONFIGURE_CLUSTER_AUTOSCALER_SWITCH="--autoscaler-ignore-daemonsets-utilization --autoscaler-max-node-provision-time 10m --autoscaler-balancing-ignored-labels aaa --autoscaler-max-nodes-total 100 --autoscaler-min-cores 0 --autoscaler-max-cores 1000 --autoscaler-min-memory 0 --autoscaler-max-memory 4096 --autoscaler-scale-down-enabled --autoscaler-scale-down-utilization-threshold 0.5 --autoscaler-scale-down-delay-after-add 10s --autoscaler-scale-down-delay-after-delete 10s --autoscaler-scale-down-delay-after-failure 10s"
fi

ETCD_ENCRYPTION_SWITCH=""
if [[ "$ETCD_ENCRYPTION" == "true" ]]; then
  ETCD_ENCRYPTION_SWITCH="--etcd-encryption"
  if [[ "$HOSTED_CP" == "true" ]]; then
    kms_key_arn=$(cat <${SHARED_DIR}/aws_kms_key_arn)
    ETCD_ENCRYPTION_SWITCH="${ETCD_ENCRYPTION_SWITCH} --etcd-encryption-kms-arn $kms_key_arn"
    record_cluster "encryption" "etcd_encryption_kms_arn" $kms_key_arn
  fi
fi

STORAGE_ENCRYPTION_SWITCH=""
if [[ "$STORAGE_ENCRYPTION" == "true" ]]; then
  kms_key_arn=$(cat <${SHARED_DIR}/aws_kms_key_arn)
  STORAGE_ENCRYPTION_SWITCH="--enable-customer-managed-key --kms-key-arn $kms_key_arn"
  record_cluster "encryption" "kms_key_arn" $kms_key_arn
fi

# ---------------------------------------------------------------------------
# Service-cluster lookup evidence (diagnostics only).
#
# When no provision shard can be found, the hosted-control-plane block below
# exits before any cluster is created, so a failed run leaves no durable record
# of what the two service-cluster lookups actually returned. The helpers here
# summarise the lookups the step has *already* performed into one small
# artifact under ARTIFACT_DIR, rewritten after every observation so that an
# early bailout, or a later provisioning failure, cannot lose it.
#
# They issue no request of their own, never retry, and never change which
# provision shard is selected. The only one that affects control flow is
# abort_on_failed_shard_lookup, which re-raises the exact status the original
# single `ocm get ... | jq ...` pipeline would have produced; every other
# helper returns 0 whatever happens to it. The classification uses only values
# the step already holds: the exit status of the `ocm get`, the exit status of
# the `jq` extraction run over its output, how much output the command
# produced, and the extracted references. No response is re-parsed.
#
# Every recorded value is a fixed token from a closed set, a boolean, an
# integer count or JSON null. Search parameters, response bodies, command
# errors, and sector, region, account, cluster or provision shard identifiers
# are deliberately never recorded. The evidence describes only what this
# client observed; it says nothing about the state of the service side.
#
# Capturing the response does put it in a shell variable, so this block must
# not be run under `set -x`: see the xtrace guidance in AGENTS.md. Nothing
# here expands the response into a command argument.
#
# The helpers are defined here, next to their only caller, rather than beside
# the general-purpose functions at the top of the step.
# ---------------------------------------------------------------------------
SHARD_LOOKUP_EVIDENCE_NAME="rosa-shard-lookup-evidence.json"
# Hard cap on the recorded lookups, so the artifact stays bounded whatever the
# retry count becomes. The loop below runs two queries per attempt, so the cap
# is not reached while MAX_SHARD_RETRIES is 5. lookups_total always reports
# the full count, so a future truncation stays visible to a reader.
SHARD_LOOKUP_EVIDENCE_MAX_LOOKUPS=10
shard_lookup_entries=""
shard_lookup_total=0
shard_lookup_attempts=0
shard_lookup_fallback="false"
shard_lookup_phase="service_cluster_lookup"
shard_lookup_outcome="in_progress"

# Write the artifact under ARTIFACT_DIR. Best effort by design: every
# destination problem is skipped with a log line and never fails the step.
# Only the last two guards are reachable from here, because the step already
# writes payload-tag into ARTIFACT_DIR long before the lookups; the first two
# keep the helper safe if it is ever called from somewhere else.
write_shard_lookup_evidence() {
  local artifact_dir="${ARTIFACT_DIR:-}"

  if [[ -z "${artifact_dir}" ]]; then
    log "Skipping ${SHARD_LOOKUP_EVIDENCE_NAME}: ARTIFACT_DIR is not set"
    return 0
  fi
  if [[ ! -d "${artifact_dir}" || ! -w "${artifact_dir}" ]]; then
    log "Skipping ${SHARD_LOOKUP_EVIDENCE_NAME}: ARTIFACT_DIR is not a writable directory"
    return 0
  fi

  local evidence_path="${artifact_dir}/${SHARD_LOOKUP_EVIDENCE_NAME}"
  # Refuse to write through a symlink or over anything that is not a plain file.
  if [[ -L "${evidence_path}" || ( -e "${evidence_path}" && ! -f "${evidence_path}" ) ]]; then
    log "Skipping ${SHARD_LOOKUP_EVIDENCE_NAME}: destination is not a regular file"
    return 0
  fi

  # Rendered with printf rather than jq: every value is a closed-set token, a
  # boolean or an integer, so there is nothing to escape. Rendering in one
  # shot also keeps the write status meaningful.
  local evidence_json
  printf -v evidence_json '{
  "schema": "rosa-shard-lookup-evidence/v1",
  "step": "rosa-cluster-provision",
  "scope": "client_lookup_only",
  "phase": "%s",
  "outcome": "%s",
  "max_attempts": %s,
  "attempts_started": %s,
  "maintenance_fallback_executed": %s,
  "lookups": [%s
  ],
  "lookups_total": %s
}
' \
    "${shard_lookup_phase}" "${shard_lookup_outcome}" "${MAX_SHARD_RETRIES:-0}" \
    "${shard_lookup_attempts}" "${shard_lookup_fallback}" \
    "${shard_lookup_entries}" "${shard_lookup_total}"

  # Stage next to the destination and rename, so a partial write can never
  # surface as a malformed artifact. rename(2) replaces a symlink rather than
  # following it, so the write cannot be raced onto the guard's target either.
  local staged=""
  staged=$(mktemp "${artifact_dir}/.${SHARD_LOOKUP_EVIDENCE_NAME}.XXXXXX" 2>/dev/null) || staged=""
  if [[ -z "${staged}" ]]; then
    log "Skipping ${SHARD_LOOKUP_EVIDENCE_NAME}: could not stage the artifact in ARTIFACT_DIR"
    return 0
  fi
  # Whatever stopped the write usually also stops the unlink, and the step
  # runs under `errexit`, so the cleanup has to be best effort as well: a
  # staging file left behind is a cosmetic problem, a failed `rm` that killed
  # the step would not be.
  if ! printf '%s' "${evidence_json}" > "${staged}" 2>/dev/null; then
    rm -f "${staged}" 2>/dev/null || true
    log "Skipping ${SHARD_LOOKUP_EVIDENCE_NAME}: could not write the artifact"
    return 0
  fi
  # mktemp creates the staging file 0600; the artifact carries no secrets and
  # is collected by the job's artifact uploader, so give it the usual mode.
  chmod 0644 "${staged}" 2>/dev/null || true
  if ! mv -f "${staged}" "${evidence_path}" 2>/dev/null; then
    rm -f "${staged}" 2>/dev/null || true
    log "Skipping ${SHARD_LOOKUP_EVIDENCE_NAME}: could not place the artifact"
  fi
  return 0
}

# Append one rendered lookup entry, up to the bound, and rewrite the artifact
# immediately so that a later bailout cannot lose it.
append_shard_lookup_entry() {
  shard_lookup_total=$(( shard_lookup_total + 1 ))
  if (( shard_lookup_total <= SHARD_LOOKUP_EVIDENCE_MAX_LOOKUPS )); then
    shard_lookup_entries+="${shard_lookup_entries:+,}"$'\n'"    $1"
  fi
  write_shard_lookup_evidence
  return 0
}

# Record one already-executed service-cluster lookup, from its two exit
# statuses, the length of the output the command produced, and the references
# the step extracted. The response body itself is deliberately not a parameter.
#
# The outcome tokens form a closed set and separate the cases that a reader
# otherwise cannot tell apart from an empty psList alone:
#   command_failed       the `ocm get` itself exited non-zero
#   empty_response       it succeeded but printed nothing at all
#   unreadable_response  the extraction failed, so the response was not JSON or
#                        carried no readable items array
#   empty_result         the extraction succeeded and yielded no reference at
#                        all, as an empty items array does
#   no_usable_references every listed service cluster yielded a null reference
#   candidates           at least one usable provision shard reference
#
# A lookup that ended the step reports null counts: the step never reached the
# point of acting on anything the response may have carried.
record_shard_lookup() {
  local attempt="$1" query="$2" get_status="$3" extract_status="$4"
  local response_length="$5" references="$6"
  local line outcome entry
  local total_references=0 usable_references=0 saw_references="false"

  if [[ -n "${references}" ]]; then
    while IFS= read -r line; do
      [[ -n "${line}" ]] || continue
      total_references=$(( total_references + 1 ))
      # `jq -r` renders an absent id as the literal "null", which the step
      # would go on to use as if it were a provision shard reference.
      [[ "${line}" == "null" ]] || usable_references=$(( usable_references + 1 ))
    done <<< "${references}"
  fi
  (( total_references == 0 )) || saw_references="true"

  if (( get_status != 0 )); then
    outcome="command_failed"
  elif (( response_length == 0 )); then
    outcome="empty_response"
  elif (( extract_status != 0 )); then
    outcome="unreadable_response"
  elif (( total_references == 0 )); then
    outcome="empty_result"
  elif (( usable_references == 0 )); then
    outcome="no_usable_references"
  else
    outcome="candidates"
  fi

  if (( get_status != 0 || extract_status != 0 )); then
    total_references="null"
    usable_references="null"
    saw_references="false"
  fi

  printf -v entry \
    '{"attempt": %s, "query": "%s", "executed": true, "outcome": "%s", "get_exit_code": %s, "extract_exit_code": %s, "shard_references": %s, "usable_shard_references": %s, "step_saw_references": %s}' \
    "${attempt}" "${query}" "${outcome}" "${get_status}" "${extract_status}" \
    "${total_references}" "${usable_references}" "${saw_references}"
  append_shard_lookup_entry "${entry}"
  return 0
}

# Record a lookup the step deliberately did not run, so that an absent entry is
# never mistaken for a lookup that returned nothing.
record_skipped_shard_lookup() {
  local attempt="$1" query="$2" entry
  printf -v entry \
    '{"attempt": %s, "query": "%s", "executed": false, "outcome": "skipped", "get_exit_code": null, "extract_exit_code": null, "shard_references": null, "usable_shard_references": null, "step_saw_references": false}' \
    "${attempt}" "${query}"
  append_shard_lookup_entry "${entry}"
  return 0
}

# Re-raise a failed lookup with the status `pipefail` would have produced for
# the original single `ocm get ... | jq ...` pipeline, once the evidence has
# been written. `pipefail` reports the rightmost non-zero status, so the
# extraction wins when both halves failed.
abort_on_failed_shard_lookup() {
  local get_status="$1" extract_status="$2" status=0
  if (( extract_status != 0 )); then
    status="${extract_status}"
  elif (( get_status != 0 )); then
    status="${get_status}"
  fi
  (( status != 0 )) || return 0
  shard_lookup_outcome="aborted"
  write_shard_lookup_evidence
  exit "${status}"
}

# Run one service-cluster lookup for the given status token, set psList from
# it, and record what happened.
#
# The `ocm get` and the `jq` extraction are the two halves of the single
# pipeline this lookup has always been; splitting them only makes the response
# and both exit statuses observable. The combined status is re-raised exactly
# as `pipefail` would have, so a failure still ends the step here, with the
# same status, and after the same single request.
run_shard_lookup() {
  local attempt="$1" query="$2"
  local response="" get_status=0 extract_status=0

  response=$(ocm get /api/osd_fleet_mgmt/v1/service_clusters --parameter search="sector is '${CLUSTER_SECTOR}' and region is '${CLOUD_PROVIDER_REGION}' and status in ('${query}')") || get_status=$?
  # Fed by here-string rather than as an argument, so the response is never
  # expanded into a command line.
  psList=$(jq -r '.items[].provision_shard_reference.id' <<< "${response}") || extract_status=$?
  record_shard_lookup "${attempt}" "${query}" "${get_status}" "${extract_status}" \
    "${#response}" "${psList}"
  abort_on_failed_shard_lookup "${get_status}" "${extract_status}"
}

HYPERSHIFT_SWITCH=""
if [[ "$HOSTED_CP" == "true" ]]; then
  HYPERSHIFT_SWITCH="--hosted-cp"
  if [[ ! -z "${CLUSTER_SECTOR}" ]]; then
    MAX_SHARD_RETRIES=5
    SHARD_RETRY_DELAY=30
    psList=""
    for attempt in $(seq 1 ${MAX_SHARD_RETRIES}); do
      shard_lookup_attempts=${attempt}
      run_shard_lookup "${attempt}" "ready"
      if [[ -z "$psList" ]]; then
        echo "no ready provision shard found, trying to find maintenance status provision shard"
        # try to find maintenance mode SC, currently osdfm api doesn't support status in ('ready', 'maintenance') query.
        shard_lookup_fallback="true"
        run_shard_lookup "${attempt}" "maintenance"
      else
        record_skipped_shard_lookup "${attempt}" "maintenance"
      fi
      if [[ -n "$psList" ]]; then
        break
      fi
      if [[ $attempt -lt ${MAX_SHARD_RETRIES} ]]; then
        echo "Attempt ${attempt}/${MAX_SHARD_RETRIES}: no provision shard found for sector '${CLUSTER_SECTOR}' in '${CLOUD_PROVIDER_REGION}', retrying in ${SHARD_RETRY_DELAY}s..."
        sleep ${SHARD_RETRY_DELAY}
      fi
    done
    if [[ -z "$psList" ]]; then
      shard_lookup_outcome="exhausted"
      write_shard_lookup_evidence
      echo "No available provision shard after ${MAX_SHARD_RETRIES} attempts!"
      echo "Sector: ${CLUSTER_SECTOR}, Region: ${CLOUD_PROVIDER_REGION}"
      echo "Debug: querying OSDFM API directly..."
      ocm get /api/osd_fleet_mgmt/v1/service_clusters --parameter search="sector is '${CLUSTER_SECTOR}'" || true
      exit 1
    fi
    shard_lookup_outcome="references_found"
    shard_lookup_phase="provision_shard_selection"
    write_shard_lookup_evidence

    PROVISION_SHARD_ID=""
    for ps in $psList ; do
      topology=$(ocm get /api/clusters_mgmt/v1/provision_shards/${ps} | jq -r '.hypershift_config.topology')
      if [[ "$topology" == "dedicated" ]] || [[ "$topology" == "dedicated-v2" ]] ; then
      	PROVISION_SHARD_ID=${ps}
      fi
    done

    if [[ -z "$PROVISION_SHARD_ID" ]]; then
        echo "No available provision shard found! psList: $psList"
        exit 1
    fi

    HYPERSHIFT_SWITCH="${HYPERSHIFT_SWITCH}  --properties provision_shard_id:${PROVISION_SHARD_ID}"
    if [[ -n "${ADDITIONAL_PROPERTIES:-}" ]]; then
      HYPERSHIFT_SWITCH="${HYPERSHIFT_SWITCH}  --properties ${ADDITIONAL_PROPERTIES}"
    fi
    record_cluster "properties" "provision_shard_id" ${PROVISION_SHARD_ID}
    shard_lookup_phase="provision_shard_selected"
    write_shard_lookup_evidence
  fi

  ENABLE_BYOVPC="true"
  BYO_OIDC="true"
fi

FIPS_SWITCH=""
if [[ "$FIPS" == "true" ]]; then
  FIPS_SWITCH="--fips"
fi

# Override the default Pod CIDR for larger clusters
POD_CIDR_SWITCH=""
if [[ -n "${POD_CIDR}" ]]; then
  POD_CIDR_SWITCH="--pod-cidr ${POD_CIDR}"
  record_cluster "pod_cidr" ${POD_CIDR}
fi

PRIVATE_SWITCH=""
if [[ "$PRIVATE" == "true" ]]; then
  # Classic PrivateLink uses --private-link instead. Passing --private to an STS
  # Classic cluster is rejected by the ROSA CLI before provisioning starts.
  if [[ "$HOSTED_CP" == "true" ]] || [[ "$PRIVATE_LINK" != "true" ]]; then
    PRIVATE_SWITCH="--private"
  fi
fi

PRIVATE_LINK_SWITCH=""
if [[ "$PRIVATE_LINK" == "true" ]]; then
  if [[ "$HOSTED_CP" == "true" ]]; then
    # HCP has no PrivateLink concept (see `rosa create cluster --hosted-cp --help`):
    # honor PRIVATE_LINK=true on HCP for backward compatibility by mapping it to
    # the HCP ingress-privacy flag. New HCP jobs should use PRIVATE_DEFAULT_INGRESS.
    PRIVATE_LINK_SWITCH="--default-ingress-private"
  else
    PRIVATE_LINK_SWITCH="--private-link"
  fi

  ENABLE_BYOVPC="true"
  PRIVATE_SUBNET_ONLY="true"
fi

PRIVATE_DEFAULT_INGRESS_SWITCH=""
if [[ "$PRIVATE_DEFAULT_INGRESS" == "true" ]]; then
  # HCP-only: make the default apps ingress (router) listen internally
  # (--default-ingress-private). Per the rosa CLI this is the HCP equivalent of
  # classic PrivateLink ingress privacy: "For Hosted Control Plane clusters, use
  # the '--private' and '--default-ingress-private' flags instead."
  PRIVATE_DEFAULT_INGRESS_SWITCH="--default-ingress-private"

  ENABLE_BYOVPC="true"
  PRIVATE_SUBNET_ONLY="true"
fi

PROXY_SWITCH=""
if [[ "$ENABLE_PROXY" == "true" ]]; then
  # In step aws-provision-bastionhos, the values for proxy_private_url and proxy_public_url are same
  proxy_private_url=$(< "${SHARED_DIR}/proxy_private_url")
  if [[ -z "${proxy_private_url}" ]]; then
    echo -e "The http_proxy, and https_proxy URLs are mandatory when specifying use of proxy."
    exit 1
  fi
  PROXY_SWITCH="--http-proxy ${proxy_private_url} --https-proxy ${proxy_private_url}"

  trust_bundle_file="${SHARED_DIR}/bundle_file"
  if [[ -f "${trust_bundle_file}" ]]; then
    echo -e "Using proxy with requested additional trust bundle"
    PROXY_SWITCH="${PROXY_SWITCH} --additional-trust-bundle-file ${trust_bundle_file}"
  fi
  ENABLE_BYOVPC="true"

  record_cluster "proxy" "enabled" ${ENABLE_PROXY}
  record_cluster "proxy" "http" $proxy_private_url
  record_cluster "proxy" "https" $proxy_private_url
  record_cluster "proxy" "trust_bundle_file" $trust_bundle_file
fi

SUBNET_ID_SWITCH=""
if [[ "$ENABLE_BYOVPC" == "true" ]]; then
  PUBLIC_SUBNET_IDs=$(cat ${SHARED_DIR}/public_subnet_ids | tr -d "[']")
  PRIVATE_SUBNET_IDs=$(cat ${SHARED_DIR}/private_subnet_ids | tr -d "[']")
  if [[ -z "${PRIVATE_SUBNET_IDs}" ]]; then
    echo -e "The private_subnet_ids are mandatory."
    exit 1
  fi

  if [[ "${PRIVATE_SUBNET_ONLY}" == "true" ]] ; then
    # Classic PrivateLink only passes private subnets to the installer. Mark any
    # public subnets in the BYO VPC as unmanaged so subnet discovery excludes
    # them while they continue to provide NAT gateway egress.
    if [[ "${HOSTED_CP}" != "true" ]] && [[ "${PRIVATE_LINK}" == "true" ]] && [[ -n "${PUBLIC_SUBNET_IDs}" ]]; then
      UNUSED_PUBLIC_SUBNET_IDs=${PUBLIC_SUBNET_IDs//,/ }
      echo "Marking unused public subnets ${PUBLIC_SUBNET_IDs} with kubernetes.io/cluster/unmanaged=true"
      # shellcheck disable=SC2086
      aws --region "${CLOUD_PROVIDER_REGION}" ec2 create-tags --resources ${UNUSED_PUBLIC_SUBNET_IDs} --tags Key=kubernetes.io/cluster/unmanaged,Value=true
    fi
    SUBNET_ID_SWITCH="--subnet-ids ${PRIVATE_SUBNET_IDs}"
    record_cluster "subnets" "private_subnet_ids" ${PRIVATE_SUBNET_IDs}
  else
    if [[ -z "${PUBLIC_SUBNET_IDs}" ]] ; then
      echo -e "The public_subnet_ids are mandatory."
      exit 1
    fi
    SUBNET_ID_SWITCH="--subnet-ids ${PUBLIC_SUBNET_IDs},${PRIVATE_SUBNET_IDs}"
    record_cluster "subnets" "private_subnet_ids" ${PRIVATE_SUBNET_IDs}
    record_cluster "subnets" "public_subnet_ids" ${PUBLIC_SUBNET_IDs}
  fi
fi
# Additional security groups options
SECURITY_GROUP_ID_SWITCH=""
if [[ "$ADDITIONAL_SECURITY_GROUP" == "true" ]]; then
  SECURITY_GROUP_IDs=$(cat ${SHARED_DIR}/security_groups_ids | xargs |sed 's/ /,/g')
  SECURITY_GROUP_ID_SWITCH="--additional-compute-security-group-ids ${SECURITY_GROUP_IDs} --additional-infra-security-group-ids ${SECURITY_GROUP_IDs} --additional-control-plane-security-group-ids ${SECURITY_GROUP_IDs}"
  record_cluster "security_groups" "enabled" ${SECURITY_GROUP_IDs}
fi

# STS options
STS_SWITCH="--non-sts"
ACCOUNT_ROLES_SWITCH=""
BYO_OIDC_SWITCH=""
if [[ "$STS" == "true" ]]; then
  STS_SWITCH="--sts"

  # Account roles
  ACCOUNT_ROLES_PREFIX=$CLUSTER_PREFIX
  echo -e "Get the ARNs of the account roles with the prefix ${ACCOUNT_ROLES_PREFIX}"

  roleARNFile="${SHARED_DIR}/account-roles-arns"
  account_installer_role_arn=$(cat "$roleARNFile" | { grep "Installer-Role" || true; })
  account_support_role_arn=$(cat "$roleARNFile" | { grep "Support-Role" || true; })
  account_worker_role_arn=$(cat "$roleARNFile" | { grep "Worker-Role" || true; })
  if [[ -z "${account_installer_role_arn}" ]] || [[ -z "${account_support_role_arn}" ]] || [[ -z "${account_worker_role_arn}" ]]; then
    echo -e "One or more account roles with the prefix ${ACCOUNT_ROLES_PREFIX} do not exist"
    exit 1
  fi
  ACCOUNT_ROLES_SWITCH="--role-arn ${account_installer_role_arn} --support-role-arn ${account_support_role_arn} --worker-iam-role ${account_worker_role_arn}"
  record_cluster "aws.sts" "role_arn" $account_installer_role_arn
  record_cluster "aws.sts" "support_role_arn" $account_support_role_arn
  record_cluster "aws.sts" "worker_role_arn" $account_worker_role_arn

  if [[ "$HOSTED_CP" == "false" ]]; then
    account_control_plane_role_arn=$(cat "$roleARNFile" | { grep "ControlPlane-Role" || true; })
    if [[ -z "${account_control_plane_role_arn}" ]]; then
      echo -e "The control plane account role with the prefix ${ACCOUNT_ROLES_PREFIX} do not exist"
      exit 1
    fi
    ACCOUNT_ROLES_SWITCH="${ACCOUNT_ROLES_SWITCH} --controlplane-iam-role ${account_control_plane_role_arn}"
    record_cluster "aws.sts" "control_plane_role_arn" $account_control_plane_role_arn
  fi

  if [[ "$BYO_OIDC" == "true" ]]; then
    oidc_config_id=$(cat "${SHARED_DIR}/oidc-config" | jq -r '.id')
    operator_roles_prefix=$CLUSTER_PREFIX
    BYO_OIDC_SWITCH="--oidc-config-id ${oidc_config_id} --operator-roles-prefix ${operator_roles_prefix}"
    record_cluster "aws.sts" "oidc_config_id" $oidc_config_id
    record_cluster "aws.sts" "operator_roles_prefix" $operator_roles_prefix
  else
    STS_SWITCH="${STS_SWITCH} --mode auto"
  fi
fi

SHARED_VPC_SWITCH=""
if [[ ${ENABLE_SHARED_VPC} == "yes" ]]; then
  SHARED_VPC_HOSTED_ZONE_ID=$(head -n 1 "${SHARED_DIR}/hosted_zone_id")
  SHARED_VPC_ROLE_ARN=$(head -n 1 "${SHARED_DIR}/hosted_zone_role_arn")
  SHARED_VPC_BASE_DOMAIN=$(head -n 1 "${SHARED_DIR}/rosa_dns_domain")
  # --ingress-private-hosted-zone-id and --route53-role-arn replace the
  # deprecated --private-hosted-zone-id and --shared-vpc-role-arn flags.
  SHARED_VPC_SWITCH="--base-domain ${SHARED_VPC_BASE_DOMAIN} --ingress-private-hosted-zone-id ${SHARED_VPC_HOSTED_ZONE_ID} --route53-role-arn ${SHARED_VPC_ROLE_ARN}"

  record_cluster "aws.sts" "private_hosted_zone_id" ${SHARED_VPC_HOSTED_ZONE_ID}
  record_cluster "aws.sts" "private_hosted_zone_role_arn" ${SHARED_VPC_ROLE_ARN}
  record_cluster "dns" "base_domain" ${SHARED_VPC_BASE_DOMAIN}

  # Hosted Control Plane shared VPC clusters additionally require the VPC
  # endpoint role and the internal communication hosted zone (rosa create
  # cluster fails flag validation without them). Both are prepared in the
  # shared account by rosa-e2e-hcp-shared-vpc-prepare, which publishes
  # vpc_endpoint_role_arn and hcp_internal_communication_hosted_zone_id.
  if [[ "${HOSTED_CP}" == "true" ]]; then
    if [[ ! -s "${SHARED_DIR}/vpc_endpoint_role_arn" || ! -s "${SHARED_DIR}/hcp_internal_communication_hosted_zone_id" ]]; then
      echo "Error: ENABLE_SHARED_VPC with HOSTED_CP requires ${SHARED_DIR}/vpc_endpoint_role_arn and ${SHARED_DIR}/hcp_internal_communication_hosted_zone_id (created by rosa-e2e-hcp-shared-vpc-prepare), exiting."
      exit 1
    fi
    VPC_ENDPOINT_ROLE_ARN=$(head -n 1 "${SHARED_DIR}/vpc_endpoint_role_arn")
    HCP_INTERNAL_COMMUNICATION_HOSTED_ZONE_ID=$(head -n 1 "${SHARED_DIR}/hcp_internal_communication_hosted_zone_id")
    # OCM requires the shared route53 and VPC endpoint roles as additional
    # allowed principals on the Hosted Control Plane's VPC Endpoint Service.
    SHARED_VPC_SWITCH="${SHARED_VPC_SWITCH} --vpc-endpoint-role-arn ${VPC_ENDPOINT_ROLE_ARN} --hcp-internal-communication-hosted-zone-id ${HCP_INTERNAL_COMMUNICATION_HOSTED_ZONE_ID} --additional-allowed-principals ${SHARED_VPC_ROLE_ARN},${VPC_ENDPOINT_ROLE_ARN}"
    record_cluster "aws.sts" "vpc_endpoint_role_arn" ${VPC_ENDPOINT_ROLE_ARN}
  fi
fi

DRY_RUN_SWITCH=""
if [[ "$DRY_RUN" == "true" ]]; then
  DRY_RUN_SWITCH="--dry-run"
fi

NO_CNI_SWITCH=""
if [[ "$NO_CNI" == "true" ]]; then
  NO_CNI_SWITCH="--no-cni"
fi

# External authentication (external OIDC) is an HCP-only, day-1 immutable feature.
EXTERNAL_AUTH_SWITCH=""
if [[ "$EXTERNAL_AUTH_PROVIDERS_ENABLED" == "true" ]]; then
  if [[ "$HOSTED_CP" != "true" ]]; then
    echo -e "EXTERNAL_AUTH_PROVIDERS_ENABLED is only supported for HCP (HOSTED_CP=true) clusters."
    exit 1
  fi
  EXTERNAL_AUTH_SWITCH="--external-auth-providers-enabled"
  record_cluster "external_auth_config" "enabled" "true"
fi

# Save the cluster config to ARTIFACT_DIR
cat "${SHARED_DIR}/cluster-config" | sed "s/$AWS_ACCOUNT_ID/$AWS_ACCOUNT_ID_MASK/g" > "${ARTIFACT_DIR}/cluster-config"

echo "Parameters for cluster request:"
echo "  Cluster name: ${CLUSTER_NAME}"
echo "  STS mode: ${STS}"
echo "  Hypershift: ${HOSTED_CP}"
echo "  Byo OIDC: ${BYO_OIDC}"
echo "  Compute machine type: ${COMPUTE_MACHINE_TYPE}"
echo "  Worker disk size: ${WORKER_DISK_SIZE}"
echo "  Cloud provider region: ${CLOUD_PROVIDER_REGION}"
echo "  Multi-az: ${MULTI_AZ}"
echo "  Openshift version: ${OPENSHIFT_VERSION}"
echo "  Channel group: ${CHANNEL_GROUP}"
echo "  Fips: ${FIPS}"
echo "  Private: ${PRIVATE}"
echo "  Private Link: ${PRIVATE_LINK}"
echo "  Enable proxy: ${ENABLE_PROXY}"
echo "  Enable customer managed key: ${STORAGE_ENCRYPTION}"
echo "  Enable ec2 metadata http tokens: ${EC2_METADATA_HTTP_TOKENS}"
echo "  Enable etcd encryption: ${ETCD_ENCRYPTION}"
echo "  Disable workload monitoring: ${DISABLE_WORKLOAD_MONITORING}"
echo "  Enable Byovpc: ${ENABLE_BYOVPC}"
echo "  Enable external auth providers: ${EXTERNAL_AUTH_PROVIDERS_ENABLED}"
echo "  Enable audit log: ${ENABLE_AUDIT_LOG}"
echo "  Cluster Tags: ${TAGS}"
echo "  Additional Security groups: ${ADDITIONAL_SECURITY_GROUP}"
echo "  Enable autoscaling: ${ENABLE_AUTOSCALING}"
if [[ "$ENABLE_AUTOSCALING" == "true" ]]; then
  echo "  Min replicas: ${MIN_REPLICAS}"
  echo "  Max replicas: ${MAX_REPLICAS}"
else
  echo "  Replicas: ${REPLICAS}"
fi
echo "  Config cluster autoscaler: ${CONFIGURE_CLUSTER_AUTOSCALER}"

echo "  Enable Shared VPC: ${ENABLE_SHARED_VPC}"
if [[ ${ENABLE_SHARED_VPC} == "yes" ]]; then
  echo "    SHARED_VPC_HOSTED_ZONE_ID: ${SHARED_VPC_HOSTED_ZONE_ID}"
  echo "    SHARED_VPC_ROLE_ARN: ${SHARED_VPC_ROLE_ARN}" | sed "s/${SHARED_VPC_AWS_ACCOUNT_ID}/${SHARED_VPC_AWS_ACCOUNT_ID_MASK}/g"
  echo "    SHARED_VPC_BASE_DOMAIN: ${SHARED_VPC_BASE_DOMAIN}"
fi

if [[ -n "${POD_CIDR}" ]]; then
  echo "  Pod CIDR: ${POD_CIDR}"
fi

# Record installation start time
record_cluster "timers" "global_start" "$(date +'%s')"

# Provision cluster
cmd="rosa create cluster -y \
${STS_SWITCH} \
${HYPERSHIFT_SWITCH} \
--cluster-name ${CLUSTER_NAME} \
--region ${CLOUD_PROVIDER_REGION} \
--version ${OPENSHIFT_VERSION} \
--channel-group ${CHANNEL_GROUP} \
--compute-machine-type ${COMPUTE_MACHINE_TYPE} \
--tags ${TAGS} \
${DOMAIN_PREFIX_SWITCH} \
${ACCOUNT_ROLES_SWITCH} \
${EC2_METADATA_HTTP_TOKENS_SWITCH} \
${MULTI_AZ_SWITCH} \
${COMPUTE_NODES_SWITCH} \
${BYO_OIDC_SWITCH} \
${ETCD_ENCRYPTION_SWITCH} \
${DISABLE_WORKLOAD_MONITORING_SWITCH} \
${SUBNET_ID_SWITCH} \
${FIPS_SWITCH} \
${POD_CIDR_SWITCH} \
${PRIVATE_SWITCH} \
${PRIVATE_LINK_SWITCH} \
${PRIVATE_DEFAULT_INGRESS_SWITCH} \
${PROXY_SWITCH} \
${DISABLE_SCP_CHECKS_SWITCH} \
${DEFAULT_MP_LABELS_SWITCH} \
${STORAGE_ENCRYPTION_SWITCH} \
${AUDIT_LOG_SWITCH} \
${COMPUTER_NODE_ZONES_SWITCH} \
${COMPUTER_NODE_DISK_SIZE_SWITCH} \
${SHARED_VPC_SWITCH} \
${SECURITY_GROUP_ID_SWITCH} \
${NO_CNI_SWITCH} \
${EXTERNAL_AUTH_SWITCH} \
${CONFIGURE_CLUSTER_AUTOSCALER_SWITCH} \
${BILLING_ACCOUNT_SWITCH} \
${DRY_RUN_SWITCH}
"
echo "$cmd"| sed -E 's/\s{2,}/ /g' > "${SHARED_DIR}/create_cluster.sh"

log "Running command:"
cmdout=$(cat "${SHARED_DIR}/create_cluster.sh" | sed "s/$AWS_ACCOUNT_ID/$AWS_ACCOUNT_ID_MASK/g")
if [[ ${ENABLE_SHARED_VPC} == "yes" ]]; then
  cmdout=$(echo $cmdout | sed "s/${SHARED_VPC_AWS_ACCOUNT_ID}/${SHARED_VPC_AWS_ACCOUNT_ID_MASK}/g")
fi
if [[ "$ENABLE_BILLING_ACCOUNT" == "yes" ]]; then
  cmdout=$(echo $cmdout | sed "s/${BILLING_ACCOUNT}/${BILLING_ACCOUNT_MASK}/g")
fi

echo "$cmdout"
CLUSTER_INFO_WITHOUT_MASK="$(mktemp)"

# Retry logic for command execution
retry_count=0
max_retries=3
exit_code=1

while [ $retry_count -lt $max_retries ]; do
  echo "Attempt $((retry_count + 1)) of $max_retries..."

  # Execute command and capture both output and exit code
  set +o errexit # Avoid tripping errexit on failures so we can log and/or retry
  cmd_output=$(eval "${cmd}" 2>&1)
  exit_code=$?
  set -o errexit

  # Write output to temp file
  echo "$cmd_output" > "${CLUSTER_INFO_WITHOUT_MASK}"

  # Check if output contains a retryable error message
  # If you find yourself here in the future for other errors another possible
  # option would be to check for non zero return code within some short period
  # of time like 10 seconds, but that would require some understanding of what
  # may have happened on the backend that may preclude retrying with the same inputs.
  # Successful provision calls seem to vary in duration considerably, from 40s to 8min
  if [[ "$cmd_output" =~ "does not have release image for" ]]; then
    echo "Retryable error detected: 'does not have release image for' found in output"
    retry_count=$((retry_count + 1))

    if [ $retry_count -lt $max_retries ]; then
      echo "Sleeping for 10 minutes before retry..."
      sleep 600  # 10 minutes = 600 seconds
    else
      echo "Max retries reached. Continuing with last attempt result."
    fi
  elif [ $exit_code -ne 0 ]; then
    echo "$cmd_output"
    echo "Command failed with non-retryable error, exit code: $exit_code"
    break
  else
    echo "Success"
    break
  fi
done

# Used by gather steps to generate JUnit
echo $exit_code > "${SHARED_DIR}/install-status.txt"

# Store the cluster ID for the post steps and the cluster deprovision
CLUSTER_INFO="${ARTIFACT_DIR}/cluster.txt"
cat ${CLUSTER_INFO_WITHOUT_MASK} | sed "s/$AWS_ACCOUNT_ID/$AWS_ACCOUNT_ID_MASK/g" > "${CLUSTER_INFO}"
if [[ ${ENABLE_SHARED_VPC} == "yes" ]]; then
  sed -i "s/${SHARED_VPC_AWS_ACCOUNT_ID}/${SHARED_VPC_AWS_ACCOUNT_ID_MASK}/g" "${CLUSTER_INFO}"
fi
CLUSTER_ID=$(cat "${CLUSTER_INFO}" | grep '^ID:' | tr -d '[:space:]' | cut -d ':' -f 2)
echo "Cluster ${CLUSTER_NAME} is being created with cluster-id: ${CLUSTER_ID}"
echo -n "${CLUSTER_ID}" > "${SHARED_DIR}/cluster-id"

# Capture cluster scope metadata for per-run analysis (ROSAENG-76176).
# Consumed by rosa-eng-dashboard change observability (ROSAENG-76159).
echo -n "${CLUSTER_ID}" > "${ARTIFACT_DIR}/cluster-id"
[[ -n "${CLUSTER_SECTOR}" ]] && echo -n "${CLUSTER_SECTOR}" > "${ARTIFACT_DIR}/cluster-sector"
echo -n "${OCM_LOGIN_ENV}" > "${ARTIFACT_DIR}/ocm-login-env"
if [[ "${HOSTED_CP}" == "true" ]]; then
  echo "hcp" > "${ARTIFACT_DIR}/topology"
  ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/hypershift" 2>/dev/null \
    | jq -r '.management_cluster // empty' > "${ARTIFACT_DIR}/management-cluster" || true
else
  echo "classic" > "${ARTIFACT_DIR}/topology"
fi
