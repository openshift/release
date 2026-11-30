#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Configure external auth on a cluster provisioned with
# EXTERNAL_AUTH_PROVIDERS_ENABLED=true, using the cluster's own OIDC config
# as the provider issuer (ROSAENG-63355 follow-up). No external secret
# collections: the issuer, audiences and claim wiring all come from the
# cluster's own unmanaged OIDC config (S3-backed discovery document in the
# CI AWS account when the workflow sets OIDC_CONFIG_MANAGED=false), so this
# step has no dependency on shared IdP credentials.
#
# The cluster's own OIDC issuer publishes a valid discovery document and
# JWKS, which is what the rosa-e2e verifiers assert (provider configured,
# issuer reachable). It has no login/token endpoint and no human users, so
# it cannot back an interactive end-to-end login spec; wire a full IdP
# (Keycloak, Entra ID, ...) instead if one is ever added.

CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
PROVIDER_NAME="${EXTERNAL_OIDC_PROVIDER_NAME:-rosa-e2e-own}"
ISSUER_AUDIENCES="${EXTERNAL_OIDC_AUDIENCES:-openshift}"
USERNAME_CLAIM="${EXTERNAL_OIDC_USERNAME_CLAIM:-sub}"
GROUPS_CLAIM="${EXTERNAL_OIDC_GROUPS_CLAIM:-groups}"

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

# Derive the issuer from the cluster's own OIDC config: prefer the record the
# rosa-sts-oidc-config-create step saved, fall back to the OCM API by id.
OIDC_CONFIG_FILE="${SHARED_DIR}/oidc-config"
if [[ ! -s "${OIDC_CONFIG_FILE}" ]]; then
  echo "ERROR: ${OIDC_CONFIG_FILE} missing; rosa-sts-oidc-config-create must run first"
  exit 1
fi
OIDC_CONFIG_ID=$(jq -r '.id' "${OIDC_CONFIG_FILE}")
ISSUER_URL=$(jq -r '.issuer_url // .issuer // empty' "${OIDC_CONFIG_FILE}")
if [[ -z "${ISSUER_URL}" ]]; then
  ISSUER_URL=$(rosa describe oidc-config --oidc-config-id "${OIDC_CONFIG_ID}" -o json | jq -r '.issuer_url // empty')
fi
if [[ -z "${ISSUER_URL}" ]]; then
  echo "ERROR: could not resolve the issuer URL for OIDC config ${OIDC_CONFIG_ID}"
  exit 1
fi
echo "Using the cluster's own OIDC issuer: ${ISSUER_URL}"

rosa create external-auth-provider -c "${CLUSTER_ID}" \
  --name "${PROVIDER_NAME}" \
  --issuer-url "${ISSUER_URL}" \
  --issuer-audiences "${ISSUER_AUDIENCES}" \
  --claim-mapping-username-claim "${USERNAME_CLAIM}" \
  --claim-mapping-groups-claim "${GROUPS_CLAIM}"

echo "Configured external auth providers:"
rosa list external-auth-provider -c "${CLUSTER_ID}"

# Record the provider name for rosa-e2e-hcp-external-oidc-provider-delete.
echo "${PROVIDER_NAME}" > "${SHARED_DIR}/external-oidc-provider-name"
