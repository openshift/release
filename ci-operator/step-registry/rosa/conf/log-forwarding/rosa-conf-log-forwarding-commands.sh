#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Configures control-plane (audit) log forwarding on a ROSA HCP cluster
# (ROSAENG-76366): a Red Hat-managed forwarder outside the cluster, enabled via
# `rosa create log-forwarder`, shipping to a CloudWatch log group in the CI AWS
# account. NOT ClusterLogForwarder on the guest (workload logs only).
#   1. CloudWatch log group rosa-e2e-cplogs-<cluster-id suffix>
#   2. IAM role CustomerLogDistribution-<cluster-id suffix> trusting the Red Hat
#      central log distribution role, with the documented CloudWatch write policy
#   3. rosa create log-forwarder selecting the LOG_FORWARDER_GROUPS groups
# On success records feature_flags.log_forwarding and log_forwarder_log_group in
# the SHARED_DIR contract (cluster-metadata.json, ROSAENG-67580) so the
# Feature:LogForwarding specs self-select. Cleanup is
# rosa-conf-log-forwarding-cleanup.

umask 0077

log() {
  echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

read_profile_file() {
  local file="${1}"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

if [[ ! -s "${SHARED_DIR}/cluster-id" ]]; then
  log "ERROR: ${SHARED_DIR}/cluster-id is missing; rosa-cluster-provision must run before this step"
  exit 1
fi
CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")

META="${SHARED_DIR}/cluster-metadata.json"
if [[ ! -s "${META}" ]]; then
  log "ERROR: ${META} is missing; rosa-e2e-rosa-cli-publish-contract must run before this step"
  exit 1
fi

# ---- AWS credentials and rosa login (cluster profile) ----
AWSCRED="${CLUSTER_PROFILE_DIR}/.awscred"
if [[ -f "${AWSCRED}" ]]; then
  export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
else
  log "ERROR: no ${AWSCRED} in the cluster profile; cannot configure the AWS CLI"
  exit 1
fi

# Do not trace credential reads / rosa login.
[[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
set +x
SSO_CLIENT_ID=$(read_profile_file "sso-client-id")
SSO_CLIENT_SECRET=$(read_profile_file "sso-client-secret")
ROSA_TOKEN=$(read_profile_file "ocm-token")
if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  log "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
  rosa login --env "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
elif [[ -n "${ROSA_TOKEN}" ]]; then
  log "Logging into ${OCM_LOGIN_ENV} with an offline token"
  rosa login --env "${OCM_LOGIN_ENV}" --token "${ROSA_TOKEN}"
else
  $WAS_TRACING && set -x
  log "ERROR: no rosa/OCM credentials found in cluster profile (sso-client-id/secret or ocm-token)"
  exit 1
fi
$WAS_TRACING && set -x

# AWS region from the contract, falling back to the REGION env.
REGION_FALLBACK="${REGION:-}"
REGION=$(jq -r '.region // empty' "${META}")
REGION="${REGION:-${REGION_FALLBACK}}"
if [[ -z "${REGION}" ]]; then
  log "ERROR: no AWS region available (cluster-metadata.json or REGION env)"
  exit 1
fi
export AWS_DEFAULT_REGION="${REGION}"

AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

# Deterministic destination names (short enough for the IAM role-name limit,
# unique per cluster): rosa-conf-log-forwarding-cleanup derives the same names.
SUFFIX="${CLUSTER_ID: -10}"
LOG_GROUP="rosa-e2e-cplogs-${SUFFIX}"
ROLE_NAME="CustomerLogDistribution-${SUFFIX}"
ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${ROLE_NAME}"
LOG_GROUP_ARN="arn:aws:logs:${REGION}:${AWS_ACCOUNT_ID}:log-group:${LOG_GROUP}"

log "Configuring control-plane log forwarding for cluster ${CLUSTER_ID}"
log "  log group: ${LOG_GROUP} (region ${REGION})"
log "  IAM role:  ${ROLE_NAME}"
log "  groups:    ${LOG_FORWARDER_GROUPS}"

# ---- Validate the existing forwarder BEFORE creating any resource ----
# A forwarder targeting a different destination would leave the marker specs
# searching a log group nothing is written to, and one selecting different
# groups would leave the per-group specs validating nothing. Refuse both
# before anything is created, so an abort cannot leave new resources behind.
normalize_groups() { jq -Rrn --arg groups "$1" \
  '$groups | split(",") | map(gsub("^ +| +$";"") | ascii_downcase | gsub("[ _-]";"")) | sort | join(",")'; }

# A failed listing must not look like an empty result: it would bypass the
# pre-creation guard below and create resources without checking the existing
# forwarder's destination and groups.
if ! EXISTING_FORWARDERS=$(rosa list log-forwarders -c "${CLUSTER_ID}" -o json 2>&1); then
  log "ERROR: could not list log forwarders for cluster ${CLUSTER_ID}: ${EXISTING_FORWARDERS}"
  exit 1
fi
MATCHING_FORWARDERS=$(jq --arg group "${LOG_GROUP}" \
  '[.[] | select((.cloudwatch.log_group_name // "") == $group)] | length' <<<"${EXISTING_FORWARDERS}")
if [[ "${MATCHING_FORWARDERS}" -gt 0 ]]; then
  EXISTING_GROUPS=$(jq -r --arg group "${LOG_GROUP}" \
    '[.[] | select((.cloudwatch.log_group_name // "") == $group)][0].groups // [] |
     map(.id | ascii_downcase | gsub("[ _-]";"")) | sort | join(",")' <<<"${EXISTING_FORWARDERS}")
  REQUESTED_GROUPS=$(normalize_groups "${LOG_FORWARDER_GROUPS}")
  if [[ "${EXISTING_GROUPS}" != "${REQUESTED_GROUPS}" ]]; then
    log "ERROR: the existing log forwarder targeting ${LOG_GROUP} selects different groups"
    log "  existing: ${EXISTING_GROUPS}"
    log "  requested: ${REQUESTED_GROUPS}"
    exit 1
  fi
  log "A log forwarder targeting ${LOG_GROUP} already exists (reusing)"
elif [[ "$(jq 'length' <<<"${EXISTING_FORWARDERS}")" -gt 0 ]]; then
  log "ERROR: the cluster already has a log forwarder targeting a different destination:"
  jq -r '.[] | "  \(.id) -> \(.cloudwatch.log_group_name // "<none>")"' <<<"${EXISTING_FORWARDERS}"
  exit 1
fi

# ---- CloudWatch log group ----
if aws logs describe-log-groups \
  --log-group-name-prefix "${LOG_GROUP}" \
  --query "logGroups[?logGroupName=='${LOG_GROUP}']" \
  --output text | grep -q "${LOG_GROUP}"; then
  log "Log group ${LOG_GROUP} already exists (reusing)"
else
  log "Creating log group ${LOG_GROUP}"
  aws logs create-log-group --log-group-name "${LOG_GROUP}"
fi

# ---- CustomerLogDistribution IAM role ----
# Trust policy from the product documentation: the managed forwarder assumes
# this role from the Red Hat central log distribution role.
render_trust_policy() {
  cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "AWS": "${CENTRAL_LOG_DISTRIBUTION_ROLE_ARN}"
      },
      "Action": "sts:AssumeRole"
    }
  ]
}
EOF
}

if aws iam get-role --role-name "${ROLE_NAME}" &>/dev/null; then
  log "IAM role ${ROLE_NAME} already exists (reusing)"
  # A reused role must trust the requested central role, or the managed
  # forwarder cannot assume it and delivery fails silently later.
  TRUST_DOC=$(aws iam get-role --role-name "${ROLE_NAME}" \
    --query 'Role.AssumeRolePolicyDocument' --output json)
  TRUSTED_PRINCIPALS=$(jq -r \
    '[.Statement[].Principal.AWS | if type == "array" then .[] else . end] | join(",")' \
    <<<"${TRUST_DOC}")
  if [[ "${TRUSTED_PRINCIPALS}" != *"${CENTRAL_LOG_DISTRIBUTION_ROLE_ARN}"* ]]; then
    log "Re-trusting ${ROLE_NAME} with ${CENTRAL_LOG_DISTRIBUTION_ROLE_ARN}"
    TRUST_POLICY=$(mktemp)
    render_trust_policy >"${TRUST_POLICY}"
    aws iam update-assume-role-policy \
      --role-name "${ROLE_NAME}" \
      --policy-document "file://${TRUST_POLICY}"
    rm -f "${TRUST_POLICY}"
  fi
else
  log "Creating IAM role ${ROLE_NAME}"
  TRUST_POLICY=$(mktemp)
  render_trust_policy >"${TRUST_POLICY}"
  aws iam create-role \
    --role-name "${ROLE_NAME}" \
    --assume-role-policy-document "file://${TRUST_POLICY}"
  rm -f "${TRUST_POLICY}"
fi

log "Attaching the CloudWatch write policy to ${ROLE_NAME}"
CW_POLICY=$(mktemp)
cat >"${CW_POLICY}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "CreatePutLogs",
      "Effect": "Allow",
      "Action": [
        "logs:CreateLogStream",
        "logs:PutLogEvents"
      ],
      "Resource": "${LOG_GROUP_ARN}:*"
    },
    {
      "Sid": "DescribeLogs",
      "Effect": "Allow",
      "Action": [
        "logs:DescribeLogGroups",
        "logs:DescribeLogStreams"
      ],
      "Resource": "*"
    }
  ]
}
EOF
aws iam put-role-policy \
  --role-name "${ROLE_NAME}" \
  --policy-name Allow-CloudWatch-Writes \
  --policy-document "file://${CW_POLICY}"
rm -f "${CW_POLICY}"

# ---- Log forwarder ----
if [[ "${MATCHING_FORWARDERS}" -eq 0 ]]; then
  log "Creating the log forwarder (groups: ${LOG_FORWARDER_GROUPS})"
  # Render the comma-separated group list as a YAML block sequence nested in
  # the cloudwatch mapping: the rosa CLI's parser rejects flow sequences
  # ([a, b]) for this field, and groups live under the destination.
  GROUPS_YAML=$(jq -Rrn --arg groups "${LOG_FORWARDER_GROUPS}" \
    '($groups | split(",") | map(gsub("^ +| +$"; ""))) | map("    - \"" + . + "\"") | join("\n")')
  FWD_CONFIG=$(mktemp)
  cat >"${FWD_CONFIG}" <<EOF
cloudwatch:
  cloudwatch_log_role_arn: "${ROLE_ARN}"
  cloudwatch_log_group_name: "${LOG_GROUP}"
  groups:
${GROUPS_YAML}
EOF
  rosa create log-forwarder -c "${CLUSTER_ID}" --log-fwd-config "${FWD_CONFIG}"
  rm -f "${FWD_CONFIG}"
fi

log "Configured log forwarders:"
rosa list log-forwarders -c "${CLUSTER_ID}"

# ---- Record the contract for the validation tail ----
# The step runs after rosa-e2e-rosa-cli-publish-contract (which rebuilds
# cluster-metadata.json), so the fields are merged into the published copy.
# Additive to the ROSAENG-67580 schema: validators ignore unknown fields, so
# heads that do not run this step are unaffected. The destination is recorded
# because the negative (stopped-delivery) spec runs after the forwarder is
# deleted and cannot derive it from the forwarder's OCM configuration.
jq --arg group "${LOG_GROUP}" \
  '.feature_flags.log_forwarding = true | .log_forwarder_log_group = $group' \
  "${META}" > "${META}.tmp" && mv "${META}.tmp" "${META}"
log "Recorded feature_flags.log_forwarding and log_forwarder_log_group in cluster-metadata.json"

log "Control-plane log forwarding configured successfully"
