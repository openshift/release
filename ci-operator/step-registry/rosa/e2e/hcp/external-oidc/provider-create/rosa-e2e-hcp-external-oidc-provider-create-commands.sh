#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Configure external auth on a cluster provisioned with
# EXTERNAL_AUTH_PROVIDERS_ENABLED=true, using a dedicated unmanaged OIDC
# config as the provider issuer (ROSAENG-63355 follow-up). No external
# secret collections: the issuer is an S3-backed discovery document in the
# CI AWS account, created and owned by this step.
#
# The issuer must be a DIFFERENT URL from the cluster's own OIDC config:
# the cluster's service-account issuer is that config's issuer URL, and the
# kube-apiserver's structured authentication config rejects a JWT issuer
# that matches a service-account issuer, so the external provider cannot
# reuse it. The dedicated config publishes its own discovery document and
# JWKS, which is what the apiserver and the rosa-e2e verifiers read.
#
# The dedicated issuer has no login/token endpoint and no human users, so it
# cannot back an interactive end-to-end login spec; wire a full IdP
# (Keycloak, Entra ID, ...) instead if one is ever added.

CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
PROVIDER_NAME="${EXTERNAL_OIDC_PROVIDER_NAME:-rosa-e2e-own}"
ISSUER_AUDIENCES="${EXTERNAL_OIDC_AUDIENCES:-openshift}"
USERNAME_CLAIM="${EXTERNAL_OIDC_USERNAME_CLAIM:-sub}"
GROUPS_CLAIM="${EXTERNAL_OIDC_GROUPS_CLAIM:-groups}"

# Configure aws: creating an unmanaged OIDC config provisions an S3 bucket
# in the CI account.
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
  echo "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
  rosa login --env "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
elif [[ -n "${ROSA_TOKEN}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with offline token"
  rosa login --env "${OCM_LOGIN_ENV}" --token "${ROSA_TOKEN}"
else
  echo "Cannot login! You need to securely supply SSO credentials or an ocm-token!"
  exit 1
fi

# Confirm external authentication is enabled on the cluster (day-1 setting).
EXT_AUTH_ENABLED=$(rosa describe cluster -c "${CLUSTER_ID}" -o json | jq -r '.external_auth_config.enabled // false')
if [[ "${EXT_AUTH_ENABLED}" != "true" ]]; then
  echo "ERROR: External authentication is not enabled on cluster ${CLUSTER_ID}; it can only be enabled at creation."
  exit 1
fi

# Create the dedicated unmanaged OIDC config. Its issuer URL differs from
# the cluster's service-account issuer by construction, and its S3-backed
# discovery document and JWKS are what the apiserver fetches. The rosa CLI
# rejects prefixes longer than 15 characters, so derive a short unique one
# from the cluster ID rather than the (longer) cluster name.
EXT_OIDC_PREFIX="ext-${CLUSTER_ID: -10}"
rosa create oidc-config -y --mode auto --managed=false --prefix "${EXT_OIDC_PREFIX}" --output json \
  > "${SHARED_DIR}/external-oidc-config"
EXT_OIDC_CONFIG_ID=$(jq -r '.id' "${SHARED_DIR}/external-oidc-config")
ISSUER_URL=$(jq -r '.issuer_url // .issuer // empty' "${SHARED_DIR}/external-oidc-config")
if [[ -z "${ISSUER_URL}" || "${EXT_OIDC_CONFIG_ID}" == "null" ]]; then
  echo "ERROR: could not create the dedicated OIDC config or resolve its issuer URL"
  exit 1
fi
echo "Dedicated OIDC config ${EXT_OIDC_CONFIG_ID} with issuer: ${ISSUER_URL}"

# Console client credentials: the service materializes the guest's
# console-oauth-config secret from them — without them the console operator
# stays OAuthClientSecretGetDegraded. The values are syntactic: the
# dedicated issuer has no token endpoint, so an interactive console login
# cannot complete (nothing in this row tests it); the console still serves,
# and its startup discovery fetch succeeds against the issuer's published
# discovery document.
CONSOLE_CLIENT_ID="${EXTERNAL_OIDC_CONSOLE_CLIENT_ID:-rosa-e2e-console}"
CONSOLE_CLIENT_SECRET="${EXTERNAL_OIDC_CONSOLE_CLIENT_SECRET:-$(openssl rand -hex 16)}"

# OCM rejects the provider when the console client id is not part of the
# issuer audiences (CLUSTERS-MGMT-400), so always include it alongside the
# token audience.
rosa create external-auth-provider -c "${CLUSTER_ID}" \
  --name "${PROVIDER_NAME}" \
  --issuer-url "${ISSUER_URL}" \
  --issuer-audiences "${ISSUER_AUDIENCES},${CONSOLE_CLIENT_ID}" \
  --claim-mapping-username-claim "${USERNAME_CLAIM}" \
  --claim-mapping-groups-claim "${GROUPS_CLAIM}" \
  --console-client-id "${CONSOLE_CLIENT_ID}" \
  --console-client-secret "${CONSOLE_CLIENT_SECRET}"

echo "Configured external auth providers:"
rosa list external-auth-provider -c "${CLUSTER_ID}"

# Record the provider name and dedicated config for
# rosa-e2e-hcp-external-oidc-provider-delete.
echo "${PROVIDER_NAME}" > "${SHARED_DIR}/external-oidc-provider-name"
