#!/bin/bash
set -euo pipefail

echo "Logging in to the leased Azure subscription"
client_id=$(jq -r .clientId "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json")
client_secret=$(jq -r .clientSecret "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json")
tenant_id=$(jq -r .tenantId "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json")
subscription_id=$(jq -r .subscriptionId "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json")
az login --service-principal \
  -u "${client_id}" \
  -p "${client_secret}" \
  --tenant "${tenant_id}" \
  --output none
az account set --subscription "${subscription_id}"

AZURE_RESOURCE_ID=$(cat "${SHARED_DIR}/cocl-azure-resource-id")
BOOTC_IMAGE=$(cat /tmp/secrets/azure-qe/cocl-bootc-image)
TEST_NAMESPACE_PREFIX="scale-test-$(cat "${SHARED_DIR}/cocl-suffix")"
export AZURE_RESOURCE_ID BOOTC_IMAGE TEST_NAMESPACE_PREFIX

bootc_registry="${BOOTC_IMAGE%%/*}"
if [[ -z "${bootc_registry}" ]]; then
  echo "BOOTC_IMAGE must include a registry" >&2; exit 1
fi

echo "Adding BOOTC_IMAGE registry credentials to the cluster pull secret"
pull_secret=$(oc get secret/pull-secret -n openshift-config -o json |
  jq -e --arg registry "${bootc_registry}" --slurpfile sp /tmp/secrets/azure-qe/osServicePrincipal.json '
    ($sp[0].clientId | select(type == "string" and length > 0)) as $id |
    ($sp[0].clientSecret | select(type == "string" and length > 0)) as $password |
    .data[".dockerconfigjson"] | @base64d | fromjson |
    select(.auths | type == "object") |
    .auths[$registry] = {auth: (($id + ":" + $password) | @base64)}
  ')
printf '%s' "${pull_secret}" |
  oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson=/dev/stdin
unset pull_secret

export VIRT_PROVIDER=azure
# Lowest timeout is 1 minute, allow for one read timeout (5 minutes) retry
export TEST_TIMEOUT_MULTIPLIER=6
export INTEGRATION_TEST_THREADS=2

# Read an `export VAR=...` image spec without sourcing, from update-bundle.sh
bundle_image() {
  sed -n 's/^export '"${1}"'="\(.*\)"$/\1/p' bundle/update-bundle.sh
}
# TODO use these once ready, then drop REGISTRY+TAG below
# OPERATOR_IMAGE=$(bundle_image OPERATOR_IMAGE)
# RELATED_IMAGE_TRUSTEE=$(bundle_image TRUSTEE_IMAGE)
# RELATED_IMAGE_REGISTRATION_SERVER=$(bundle_image REG_SERVER_IMAGE)
# RELATED_IMAGE_ATTESTATION_KEY_REGISTER=$(bundle_image ATTESTATION_KEY_REGISTER_IMAGE)
# RELATED_IMAGE_COMPUTE_PCRS=$(bundle_image COMPUTE_PCRS_IMAGE)
# export OPERATOR_IMAGE RELATED_IMAGE_TRUSTEE RELATED_IMAGE_REGISTRATION_SERVER RELATED_IMAGE_ATTESTATION_KEY_REGISTER RELATED_IMAGE_COMPUTE_PCRS

# TODO merge & remove checkout
(cd operator && git remote add Jakob-Naucke https://github.com/Jakob-Naucke/trusted-cluster-operator && git fetch Jakob-Naucke && git checkout kbs-path)

echo "[INFO] Install cert-manager"
CRT_MGR_VERSION=$(cd operator && go list -m -f '{{.Version}}' github.com/cert-manager/cert-manager)
oc apply -f "https://github.com/cert-manager/cert-manager/releases/download/${CRT_MGR_VERSION}/cert-manager.yaml"

cd tests
echo "[INFO] Running scale tests..."
make REGISTRY=quay.io/jnaucke TAG=20261218-kbspath-allfeatures-e0f5595 scale-tests
