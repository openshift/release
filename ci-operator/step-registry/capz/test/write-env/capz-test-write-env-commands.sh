#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="${SHARED_DIR}/capz-test-env.sh"

{ set +o xtrace; } 2>/dev/null

# Source the ARO-HCP slot-manager contract before selecting credentials. This
# matches the ARO-HCP test steps, which use the leased subscription name and the
# profile directory that owns it.
SLOT_ENV_FILE="${SHARED_DIR}/aro-hcp-slot.env"
if [[ -f "${SLOT_ENV_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${SLOT_ENV_FILE}"
  echo "[write-env] Sourced slot-manager env from ${SLOT_ENV_FILE}"
fi

# Resolve Azure credentials from mounted secrets.
AZURE_CLIENT_ID=""
AZURE_CLIENT_SECRET=""
AZURE_TENANT_ID=""
AZURE_SUBSCRIPTION_ID="${CUSTOMER_SUBSCRIPTION_ID:-}"

if [[ -n "${VAULT_SECRET_PROFILE:-}" && -d "/var/run/aro-hcp-${VAULT_SECRET_PROFILE}" ]]; then
  if [[ ! -f "${SLOT_ENV_FILE}" ]]; then
    echo "[write-env] ERROR: slot-manager runtime contract not found at ${SLOT_ENV_FILE}" >&2
    exit 1
  fi
  : "${CUSTOMER_SUBSCRIPTION_ID:?slot-manager did not export CUSTOMER_SUBSCRIPTION_ID}"
  : "${SELECTED_CLUSTER_PROFILE_DIR:?slot-manager did not export SELECTED_CLUSTER_PROFILE_DIR}"
  CRED_DIR="${SELECTED_CLUSTER_PROFILE_DIR}"
  AZURE_CLIENT_ID="$(cat "${CRED_DIR}/client-id")"
  AZURE_CLIENT_SECRET="$(cat "${CRED_DIR}/client-secret")"
  AZURE_TENANT_ID="$(cat "${CRED_DIR}/tenant")"
  AZURE_SUBSCRIPTION_ID="${CUSTOMER_SUBSCRIPTION_ID}"
  echo "[write-env] Credentials resolved from ${CRED_DIR}"
elif [[ -n "${CLUSTER_PROFILE_DIR:-}" && -f "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json" ]]; then
  AZURE_CLIENT_ID=$(jq -r .clientId "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json")
  AZURE_CLIENT_SECRET=$(jq -r .clientSecret "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json")
  AZURE_TENANT_ID=$(jq -r .tenantId "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json")
  AZURE_SUBSCRIPTION_ID=$(jq -r .subscriptionId "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json")
  echo "[write-env] Credentials resolved from ${CLUSTER_PROFILE_DIR}/osServicePrincipal.json"
fi

CAPZ_CREDS_DIR="/var/run/capz-azure-credentials"
if [[ -d "${CAPZ_CREDS_DIR}" && -f "${CAPZ_CREDS_DIR}/AZURE_CLIENT_ID" ]]; then
  AZURE_CLIENT_ID=$(cat "${CAPZ_CREDS_DIR}/AZURE_CLIENT_ID")
  AZURE_CLIENT_SECRET=$(cat "${CAPZ_CREDS_DIR}/AZURE_CLIENT_SECRET")
  AZURE_TENANT_ID=$(cat "${CAPZ_CREDS_DIR}/AZURE_TENANT_ID")
  AZURE_SUBSCRIPTION_ID=$(cat "${CAPZ_CREDS_DIR}/AZURE_SUBSCRIPTION_ID")
  echo "[write-env] Credentials overridden from ${CAPZ_CREDS_DIR}"
fi

for var in AZURE_CLIENT_ID AZURE_CLIENT_SECRET AZURE_TENANT_ID AZURE_SUBSCRIPTION_ID; do
  val="${!var}"
  if [[ -z "${val}" || "${val}" == "null" ]]; then
    echo "[write-env] ERROR: ${var} is missing or null" >&2
    exit 1
  fi
done

az login --service-principal \
  --username "${AZURE_CLIENT_ID}" \
  --password "${AZURE_CLIENT_SECRET}" \
  --tenant "${AZURE_TENANT_ID}" \
  --output none
az account set --subscription "${AZURE_SUBSCRIPTION_ID}"

# Generate stable identifiers for this job run.
NAME_PREFIX_FILE="${SHARED_DIR}/name-prefix"
if [[ -f "$NAME_PREFIX_FILE" ]]; then
  NAME_PREFIX=$(cat "$NAME_PREFIX_FILE")
else
  NAME_PREFIX="capz-$(openssl rand -hex 3)"
  echo "$NAME_PREFIX" > "$NAME_PREFIX_FILE"
fi

RESOURCEGROUPNAME_FILE="${SHARED_DIR}/resource-group-name"
if [[ -f "$RESOURCEGROUPNAME_FILE" ]]; then
  RESOURCEGROUPNAME="$(cat "$RESOURCEGROUPNAME_FILE")"
else
  RESOURCEGROUPNAME="capz-tests-$(openssl rand -hex 3)-resgroup"
  echo "$RESOURCEGROUPNAME" > "$RESOURCEGROUPNAME_FILE"
fi

# Resolve MSI resource group from LEASED_MSI_CONTAINERS (slot-manager or ci-operator lease).
MSI_SUFFIX=""
MSI_RESOURCEGROUPNAME="${MSI_RESOURCEGROUPNAME:-}"
if [[ -n "${LEASED_MSI_CONTAINERS:-}" && -z "${MSI_RESOURCEGROUPNAME}" ]]; then
  read -r MSI_RESOURCEGROUPNAME _ <<< "${LEASED_MSI_CONTAINERS}"
  # Extract MSI_SUFFIX from either a Boskos test-pool RG or a slot-managed RG.
  if [[ "$MSI_RESOURCEGROUPNAME" =~ ^aro-hcp-test-msi-containers-[a-z]+-([0-9]+)$ ]]; then
    MSI_SUFFIX="${BASH_REMATCH[1]}"
  elif [[ "$MSI_RESOURCEGROUPNAME" =~ ^aro-hcp-msi-container-[a-z]+-(.+)$ ]]; then
    MSI_SUFFIX="${BASH_REMATCH[1]}"
  fi
  echo "[write-env] Using pre-existing MSI from Boskos pool: ${MSI_RESOURCEGROUPNAME}"
fi

# The slot's region drives the run: the AKS management cluster and the hosted
# cluster are created there.
: "${SELECTED_LOCATION:?slot-manager did not export SELECTED_LOCATION}"
REGION="${SELECTED_LOCATION}"

# The leased identity containers live in the region the catalog provisioned
# them in, which can differ from the run's region. CAPZ declares the leased
# identities as ASO resources at MSI_REGION, and Azure rejects a different
# location for an existing identity, so MSI_REGION must be the containers'
# region. Slot-manager does not export it yet (follow-up:
# LEASED_MSI_CONTAINERS_REGION), so jobs whose containers are not in the run's
# region set MSI_REGION explicitly; otherwise it is the run's region.
MSI_REGION="${MSI_REGION:-${SELECTED_LOCATION}}"

# Resolve GOCACHE.
GOCACHE="${GOCACHE:-/tmp/go-cache}"
if [[ ! -d "${GOCACHE}" ]] || [[ ! -w "${GOCACHE}" ]]; then
  GOCACHE=/tmp/go-cache
fi

# Resolve USE_KUBECONFIG.
USE_KUBECONFIG="${USE_KUBECONFIG:-}"
if [[ -n "${SHARED_DIR:-}" && -z "${USE_KUBECONFIG}" ]]; then
  USE_KUBECONFIG="${SHARED_DIR}/kubeconfig"
fi

# Resolve quay pull secret.
QUAY_CREDS_FILE="/etc/quay-pull-credentials/.dockerconfigjson"
IMAGE_PULL_SECRET_B64=""
if [[ -f "${QUAY_CREDS_FILE}" ]]; then
  IMAGE_PULL_SECRET_B64=$(base64 -w0 < "${QUAY_CREDS_FILE}")
  echo "[write-env] Quay pull secret resolved"
fi

# Write resolved environment to SHARED_DIR (sourced by subsequent steps).
{ set +o xtrace; } 2>/dev/null
cat > "${ENV_FILE}" << ENVEOF
{ set +o xtrace; } 2>/dev/null
export AZURE_CLIENT_ID="${AZURE_CLIENT_ID}"
export AZURE_CLIENT_SECRET="${AZURE_CLIENT_SECRET}"
export AZURE_TENANT_ID="${AZURE_TENANT_ID}"
export AZURE_SUBSCRIPTION_ID="${AZURE_SUBSCRIPTION_ID}"
export GOCACHE="${GOCACHE}"
export INFRA_PROVIDER="${INFRA_PROVIDER:-aro}"
export CAPI_USER="${CAPI_USER:-prow}"
export DEPLOYMENT_ENV="${DEPLOYMENT_ENV:-ci}"
export REGION="${REGION}"
export OPERATORS_UAMIS_SUFFIX_FILE="${OPERATORS_UAMIS_SUFFIX_FILE:-/tmp/operators-uamis-suffix.txt}"
export ARO_REPO_URL="${ARO_REPO_URL:-https://github.com/stolostron/cluster-api-installer.git}"
export ARO_REPO_BRANCH="${ARO_REPO_BRANCH:-main}"
export ARO_REPO_DIR="${ARO_REPO_DIR:-/tmp/cluster-api-installer-pro}"
export USE_KUBECONFIG="${USE_KUBECONFIG}"
# Persist the immutable test identity across the separate Prow step pods.
export CAPI_TEST_CONTEXT_FILE="${SHARED_DIR}/run-context.json"
export USE_K8S="${USE_K8S:-false}"
export DEPLOYMENT_TIMEOUT="${DEPLOYMENT_TIMEOUT:-90m}"
export NAME_PREFIX="${NAME_PREFIX}"
export RESOURCEGROUPNAME="${RESOURCEGROUPNAME}"
export MSI_RESOURCEGROUPNAME="${MSI_RESOURCEGROUPNAME}"
export MSI_SUFFIX="${MSI_SUFFIX}"
export MSI_REGION="${MSI_REGION}"
export IMAGE_PULL_SECRET_B64="${IMAGE_PULL_SECRET_B64}"
ENVEOF

chmod 600 "${ENV_FILE}"

echo "[write-env] Environment written to ${ENV_FILE}"
echo "[write-env] INFRA_PROVIDER=${INFRA_PROVIDER:-aro} CAPI_USER=${CAPI_USER:-prow} DEPLOYMENT_ENV=${DEPLOYMENT_ENV:-ci}"
echo "[write-env] REGION=${REGION} USE_K8S=${USE_K8S:-false} DEPLOYMENT_TIMEOUT=${DEPLOYMENT_TIMEOUT:-90m}"
echo "[write-env] ARO_REPO_URL=${ARO_REPO_URL:-https://github.com/stolostron/cluster-api-installer.git} ARO_REPO_BRANCH=${ARO_REPO_BRANCH:-main}"
echo "[write-env] NAME_PREFIX=${NAME_PREFIX} RESOURCEGROUPNAME=${RESOURCEGROUPNAME}"
echo "[write-env] MSI_RESOURCEGROUPNAME=${MSI_RESOURCEGROUPNAME} MSI_SUFFIX=${MSI_SUFFIX} MSI_REGION=${MSI_REGION}"
