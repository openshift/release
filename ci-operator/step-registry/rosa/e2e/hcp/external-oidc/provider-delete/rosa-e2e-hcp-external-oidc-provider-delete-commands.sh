#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Delete the external auth provider created by
# rosa-e2e-hcp-external-oidc-provider-create and the dedicated unmanaged OIDC
# config it provisioned (S3-backed discovery document in the CI AWS
# account). Best-effort and idempotent: the cluster deprovision that
# follows removes any provider that survives this step, so failures are
# logged loudly but do not fail the post chain.

CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
PROVIDER_NAME="${EXTERNAL_OIDC_PROVIDER_NAME:-rosa-e2e-own}"
if [[ -s "${SHARED_DIR}/external-oidc-provider-name" ]]; then
  PROVIDER_NAME=$(cat "${SHARED_DIR}/external-oidc-provider-name")
fi

# Configure aws: deleting the unmanaged OIDC config removes its S3 bucket.
CLOUD_PROVIDER_REGION="${REGION:-${LEASED_RESOURCE}}"
AWSCRED="${CLUSTER_PROFILE_DIR}/.awscred"
if [[ -f "${AWSCRED}" ]]; then
  export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
  export AWS_DEFAULT_REGION="${CLOUD_PROVIDER_REGION}"
else
  echo "Did not find compatible cloud provider cluster_profile"
  exit 1
fi

function set_proxy () {
    if test -s "${SHARED_DIR}/proxy-conf.sh" ; then
        echo "setting the proxy"
        echo "source ${SHARED_DIR}/proxy-conf.sh"
        source "${SHARED_DIR}/proxy-conf.sh"
    else
        echo "no proxy setting."
    fi
}
set_proxy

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
  rosa login --env "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
elif [[ -n "${ROSA_TOKEN}" ]]; then
  rosa login --env "${OCM_LOGIN_ENV}" --token "${ROSA_TOKEN}"
else
  echo "Cannot login! You need to securely supply SSO credentials or an ocm-token!"
  exit 1
fi

# Delete the provider first: the dedicated OIDC config is independent of the
# cluster, so nothing orders these two against the cluster deprovision
# except keeping the provider removal explicit. The provider name is a
# positional argument (the rosa CLI has no --name flag here).
echo "Deleting external auth provider ${PROVIDER_NAME} from cluster ${CLUSTER_ID}"
if rosa delete external-auth-provider "${PROVIDER_NAME}" -c "${CLUSTER_ID}" -y; then
  echo "Deleted external auth provider ${PROVIDER_NAME}"
else
  echo "WARNING: failed to delete external auth provider ${PROVIDER_NAME}; the cluster deprovision will remove it"
fi

# Delete the dedicated unmanaged OIDC config and its S3 discovery bucket.
# Unlike the cluster's own OIDC config, nothing else references it, so a
# failure here would leak the bucket — retry a few times (OCM reference GC
# can lag) and log loudly if it still fails.
if [[ -s "${SHARED_DIR}/external-oidc-config" ]]; then
  EXT_OIDC_CONFIG_ID=$(jq -r '.id' "${SHARED_DIR}/external-oidc-config")
  echo "Deleting dedicated OIDC config ${EXT_OIDC_CONFIG_ID}"
  deleted=false
  for _ in $(seq 1 3); do
    if rosa delete oidc-config -y --mode auto --oidc-config-id "${EXT_OIDC_CONFIG_ID}"; then
      deleted=true
      break
    fi
    echo "Retrying dedicated OIDC config deletion in 30s..."
    sleep 30
  done
  if [[ "${deleted}" == true ]]; then
    echo "Deleted dedicated OIDC config ${EXT_OIDC_CONFIG_ID}"
  else
    echo "WARNING: failed to delete dedicated OIDC config ${EXT_OIDC_CONFIG_ID}; its S3 bucket remains in the CI account"
  fi
else
  echo "No dedicated OIDC config recorded; nothing extra to delete"
fi
