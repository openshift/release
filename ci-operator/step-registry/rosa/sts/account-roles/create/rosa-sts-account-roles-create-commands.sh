#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

HOSTED_CP=${HOSTED_CP:-false}
CLOUD_PROVIDER_REGION=${LEASED_RESOURCE}
OPENSHIFT_VERSION=${OPENSHIFT_VERSION:-}
CHANNEL_GROUP=${CHANNEL_GROUP}
PERMISSIONS_BOUNDARY=${PERMISSIONS_BOUNDARY:-}
ACCOUNT_ROLES_PREFIX=$(head -n 1 "${SHARED_DIR}/cluster-prefix")

# Configure aws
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
if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
  rosa login --env "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
elif [[ -n "${ROSA_TOKEN}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with offline token"
  rosa login --env "${OCM_LOGIN_ENV}" --token "${ROSA_TOKEN}"
else
  echo "Cannot login! You need to securely supply SSO credentials or an ocm-token!"
  exit 1
fi
AWS_ACCOUNT_ID=$(rosa whoami --output json | jq -r '."AWS Account ID"')
AWS_ACCOUNT_ID_MASK=$(echo "${AWS_ACCOUNT_ID:0:4}***")

CLUSTER_SWITCH="--classic"
if [[ "$HOSTED_CP" == "true" ]]; then
   CLUSTER_SWITCH="--hosted-cp"
fi

# Resolve the OpenShift version for account roles
VERSION_SWITCH=""
MINIMUM_VERSION_SELECTED="false"

# The Z-stream resolver runs before this step. Account roles stay at the Y
# release level while the exact source patch is retained for provisioning.
if [[ "${Z_STREAM_UPGRADE:-false}" == "true" && -s "${SHARED_DIR}/z-stream-source-version" ]]; then
  OPENSHIFT_VERSION="$(cut -d'.' -f1,2 <"${SHARED_DIR}/z-stream-source-version")"
  echo "Using Z-stream source Y-stream ${OPENSHIFT_VERSION} for account-role handoff"
fi

# Get the X.Y from the release payload pullspec if we're using the one from CI
if [[ "$OPENSHIFT_VERSION" == "release:latest" ]]; then
  if [[ -n "${ORIGINAL_RELEASE_IMAGE_LATEST:-}" ]]; then
    OPENSHIFT_VERSION=$(echo "$ORIGINAL_RELEASE_IMAGE_LATEST" | sed -E 's/.*:([0-9]+\.[0-9]+).*/\1/')
  fi
fi

# Use the exact minimum supported version selected by the discovery step.
# Explicit OPENSHIFT_VERSION values continue to take precedence.
if [[ -z "$OPENSHIFT_VERSION" && -f "${SHARED_DIR}/minimum-openshift-version" ]]; then
  OPENSHIFT_VERSION="$(<"${SHARED_DIR}/minimum-openshift-version")"
  if [[ ! "${OPENSHIFT_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: Discovered OpenShift version '${OPENSHIFT_VERSION}' is not an X.Y.Z version"
    exit 1
  fi
  MINIMUM_VERSION_SELECTED="true"
  echo "Preserving minimum discovered version ${OPENSHIFT_VERSION} for downstream cluster provisioning"
fi

if [[ -z "$OPENSHIFT_VERSION" ]]; then
  if [[ "$HOSTED_CP" == "true" ]]; then
    versionList=$(rosa list versions --channel-group "${CHANNEL_GROUP}" --hosted-cp -o json | jq -r '.[].raw_id')
  else
    versionList=$(rosa list versions --channel-group "${CHANNEL_GROUP}" -o json | jq -r '.[].raw_id')
  fi
  # Resolve version from offset when VERSION_OFFSET_FROM_LATEST is set
  if [[ -n "${VERSION_OFFSET_FROM_LATEST:-}" ]]; then
    readarray -t y_streams < <(echo "$versionList" | cut -d'.' -f1,2 | sort -Vu)
    total=${#y_streams[@]}
    offset=${VERSION_OFFSET_FROM_LATEST}
    source_index=$((total - offset - 1))
    if (( source_index < 0 )); then
      echo "ERROR: Not enough Y-streams for offset ${offset}. Have ${total}: ${y_streams[*]}"
      exit 1
    fi
    OPENSHIFT_VERSION=${y_streams[$source_index]}
    echo "Resolved version from offset ${offset}: ${OPENSHIFT_VERSION} (available Y-streams: ${y_streams[*]})"
  else
    OPENSHIFT_VERSION=$(echo "$versionList" | head -1)
  fi
fi

set_version_switch() {
  # Keep the existing X.Y handoff for explicit and default version selection.
  # Only the minimum-version discovery flow requires an exact X.Y.Z version.
  if [[ -n "$OPENSHIFT_VERSION" && "$MINIMUM_VERSION_SELECTED" != "true" ]]; then
    OPENSHIFT_VERSION=$(echo "${OPENSHIFT_VERSION}" | cut -d '.' -f 1,2)
  fi

  if [[ "$HOSTED_CP" == "true" ]]; then
    # HCP account-role creation always uses the latest managed-policy documents;
    # selecting an OpenShift version does not pin the policy documents to that
    # release. OPENSHIFT_VERSION is only handed to cluster provisioning.
    # Passing --version also makes older ROSA CLIs query the classic version list
    # and reject HCP-only releases such as 5.0.
    VERSION_SWITCH="--channel-group ${CHANNEL_GROUP}"
  elif [[ -n "$OPENSHIFT_VERSION" ]]; then
    VERSION_SWITCH="--version ${OPENSHIFT_VERSION} --channel-group ${CHANNEL_GROUP}"
  fi
}

if [[ -n "$OPENSHIFT_VERSION" ]]; then
  set_version_switch
fi

ARN_PATH_SWITCH=""
if [[ ! -z "$ARN_PATH" ]]; then
   ARN_PATH_SWITCH="--path ${ARN_PATH}"
fi

PERMISSIONS_BOUNDARY_SWITCH=""
if [[ ! -z "$PERMISSIONS_BOUNDARY" ]]; then
   PERMISSIONS_BOUNDARY_SWITCH="--permissions-boundary ${PERMISSIONS_BOUNDARY}"
fi

# Create account roles, falling back to latest available version if target lacks published policies
echo "Create the ${CLUSTER_SWITCH} account roles with the prefix '${ACCOUNT_ROLES_PREFIX}'"
echo "rosa create account-roles -y --mode auto --prefix ${ACCOUNT_ROLES_PREFIX} ${CLUSTER_SWITCH} ${VERSION_SWITCH} ${ARN_PATH_SWITCH}"

create_ret=0
rosa create account-roles -y --mode auto \
                          --prefix ${ACCOUNT_ROLES_PREFIX} \
                          ${CLUSTER_SWITCH} \
                          ${VERSION_SWITCH} \
                          ${ARN_PATH_SWITCH} \
                          ${PERMISSIONS_BOUNDARY_SWITCH} \
                          | sed "s/$AWS_ACCOUNT_ID/$AWS_ACCOUNT_ID_MASK/g" \
  || create_ret=$?

if [[ "${create_ret}" -ne 0 && "${CHANNEL_GROUP}" == "stable" ]]; then
  echo "ERROR: Account role creation failed (exit ${create_ret}) on stable channel-group"
  exit "${create_ret}"
elif [[ "${create_ret}" -ne 0 ]]; then
  echo "Account role creation failed (exit ${create_ret}). Falling back to latest available version in channel-group ${CHANNEL_GROUP}..."
  if [[ "$HOSTED_CP" == "true" && -n "${OPENSHIFT_VERSION}" ]]; then
    # HCP managed policies are not selected by version. Keep the resolved
    # version for the cluster provisioning steps and retry the same role
    # request instead of replacing it with a fallback version.
    echo "Retrying hosted control-plane account-role creation for ${OPENSHIFT_VERSION}"
  else
    if [[ "$HOSTED_CP" == "true" ]]; then
      fallback_version=$(rosa list versions --channel-group "${CHANNEL_GROUP}" ${CLUSTER_SWITCH} -o json 2>/dev/null \
        | jq -r '.[].raw_id' | cut -d'.' -f1,2 | sort -Vu | tail -1 || true)
    else
      fallback_version=$(rosa list versions --channel-group "${CHANNEL_GROUP}" -o json 2>/dev/null \
        | jq -r '.[].raw_id' | cut -d'.' -f1,2 | sort -Vu | tail -1 || true)
    fi
    if [[ -n "${fallback_version}" && "${fallback_version}" != "${OPENSHIFT_VERSION}" ]]; then
      echo "Retrying with version ${fallback_version} (was ${OPENSHIFT_VERSION})"
      OPENSHIFT_VERSION="${fallback_version}"
    else
      echo "ERROR: No fallback version available in channel-group ${CHANNEL_GROUP}"
      exit 1
    fi
  fi
  set_version_switch
  rosa create account-roles -y --mode auto \
                            --prefix ${ACCOUNT_ROLES_PREFIX} \
                            ${CLUSTER_SWITCH} \
                            ${VERSION_SWITCH} \
                            ${ARN_PATH_SWITCH} \
                            ${PERMISSIONS_BOUNDARY_SWITCH} \
                            | sed "s/$AWS_ACCOUNT_ID/$AWS_ACCOUNT_ID_MASK/g"
fi

# Share the resolved version (includes fallback if one was used)
if [[ -n "${OPENSHIFT_VERSION:-}" ]]; then
  echo -n "${OPENSHIFT_VERSION}" > "${SHARED_DIR}/openshift_version"
  echo "Stored resolved version ${OPENSHIFT_VERSION} to SHARED_DIR"
fi

# Store the account-role-prefix for the next pre steps and the account roles deletion
echo -n "${ACCOUNT_ROLES_PREFIX}" > "${SHARED_DIR}/account-roles-prefix"
echo "Store the account-role-prefix and the account-roles-arns ..."
ret=0
rosa list account-roles -o json | jq -r '.[].RoleARN' | grep "${ACCOUNT_ROLES_PREFIX}" > "${SHARED_DIR}/account-roles-arns" || ret=$?
if [[ "$ret" != 0 ]]; then
    rosa list account-roles -o json | jq -r '.[].RoleARN' | grep "${ACCOUNT_ROLES_PREFIX}" > "${SHARED_DIR}/account-roles-arns"
fi
echo "Storing successfully"

# Workaround for missing 'ec2:DisassociateAddress' policy for 4.16
account_intaller_role_name=$(cat "${SHARED_DIR}/account-roles-arns" | grep "Installer-Role" | awk -F '/' '{print $NF}')
policy_name=$account_intaller_role_name"-Policy-Inline"

inline_policy=$(mktemp)
cat > $inline_policy <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Action": [
        "ec2:DisassociateAddress"
      ],
      "Effect": "Allow",
      "Resource": "*"
    }
  ]
}
EOF
aws iam put-role-policy --role-name $account_intaller_role_name --policy-name $policy_name  --policy-document file://${inline_policy}
