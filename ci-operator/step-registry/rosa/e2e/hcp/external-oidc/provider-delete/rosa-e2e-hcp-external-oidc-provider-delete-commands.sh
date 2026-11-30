#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Delete the external auth provider created by
# rosa-e2e-hcp-external-oidc-provider-create. Best-effort and idempotent: the
# cluster deprovision that follows removes any provider that survives this
# step, so a failure here is logged loudly but does not fail the post chain.

CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
PROVIDER_NAME="${EXTERNAL_OIDC_PROVIDER_NAME:-rosa-e2e-own}"
if [[ -s "${SHARED_DIR}/external-oidc-provider-name" ]]; then
  PROVIDER_NAME=$(cat "${SHARED_DIR}/external-oidc-provider-name")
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

echo "Deleting external auth provider ${PROVIDER_NAME} from cluster ${CLUSTER_ID}"
if rosa delete external-auth-provider -c "${CLUSTER_ID}" --name "${PROVIDER_NAME}" -y; then
  echo "Deleted external auth provider ${PROVIDER_NAME}"
else
  echo "WARNING: failed to delete external auth provider ${PROVIDER_NAME}; the cluster deprovision will remove it"
fi
