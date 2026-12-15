#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

command -v yq >/dev/null || { echo "yq not found in image ci/quay-deploy-tools; refusing to download at runtime" >&2; exit 1; }

if [ "${MAP_TESTS}" = "true" ]; then
    exit_trap_ref="6263d6941034bf16cfc10b2bca7433ccf22fde60"
    exit_trap_sha256="bfc394cc4586576e2c0473d8a276ecb2fa456792fdd9114c23c1be54d9982305"
    exit_trap_script="$(mktemp)"
    exit_trap_url="https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/${exit_trap_ref}/libs/bash/ci-operator/interop/common/ExitTrap--PostProcessPrep.sh"
    curl -fsSL -o "${exit_trap_script}" "${exit_trap_url}"
    printf '%s  %s\n' "${exit_trap_sha256}" "${exit_trap_script}" | sha256sum --check --status
    eval "$(cat "${exit_trap_script}")"
    rm -f "${exit_trap_script}"
    trap '
        LP_IO__ET_PPP__NEW_TS_NAME="${DR__RP__CR_COMP_NAME}--%s" \
            ExitTrap--PostProcessPrep junit--quay-tests__deploy-quay-azure__quay-tests-deploy-quay-azure.xml
    ' EXIT
fi

QUAY_NS="quay-enterprise"

function archive_pod_info() {
  local ns="${QUAY_NS}"
  echo "Archiving pod status and logs from namespace ${ns}..."
  oc get pods -n "${ns}" -o wide > "${ARTIFACT_DIR}/pods_status.txt" 2>&1 || true
  oc get pods -n "${ns}" -o yaml > "${ARTIFACT_DIR}/pods_full.yaml" 2>&1 || true
  mkdir -p "${ARTIFACT_DIR}/pod_logs"
  while read -r pod; do
    [[ -z "${pod}" ]] && continue
    containers=$(oc get pod "${pod}" -n "${ns}" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}' 2>/dev/null || true)
    for container in ${containers}; do
      oc logs "${pod}" -n "${ns}" -c "${container}" > "${ARTIFACT_DIR}/pod_logs/${pod}_${container}.log" 2>&1 || true
      oc logs "${pod}" -n "${ns}" -c "${container}" --previous > "${ARTIFACT_DIR}/pod_logs/${pod}_${container}_previous.log" 2>&1 || true
    done
  done < <(oc get pods -n "${ns}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n')
}

function print_quayregistry_conditions() {
  local ns="${QUAY_NS}"
  if command -v jq >/dev/null 2>&1; then
    oc -n "${ns}" get quayregistry quay -o json 2>/dev/null \
      | jq -r '.status.conditions[]? | "\(.type)=\(.status) reason=\(.reason // "") msg=\(.message // "")"' >&2 || true
  else
    oc -n "${ns}" get quayregistry quay -o yaml 2>/dev/null >&2 || true
  fi
}

function print_failing_pod_logs() {
  local ns="${QUAY_NS}"
  local name status restarts
  while read -r name _ status restarts _; do
    [[ -z "${name}" ]] && continue
    case "${status}" in
      CrashLoopBackOff|Error|ErrImagePull|ImagePullBackOff|CreateContainerConfigError|CreateContainerError|OOMKilled|Init:CrashLoopBackOff|Init:Error|Failed) ;;
      *) continue ;;
    esac
    echo "===== ${name} status=${status} restarts=${restarts} =====" >&2
    local containers
    containers=$(oc get pod "${name}" -n "${ns}" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}' 2>/dev/null || true)
    for container in ${containers}; do
      echo "----- ${name}/${container} (tail 80) -----" >&2
      oc logs "${name}" -n "${ns}" -c "${container}" --tail=80 2>&1 || true
      echo "----- ${name}/${container} previous (tail 40) -----" >&2
      oc logs "${name}" -n "${ns}" -c "${container}" --previous --tail=40 2>&1 || true
    done
  done < <(oc get pods -n "${ns}" --no-headers 2>/dev/null || true)
}

# quay-prepare-ci-image writes this in quay/quay presubmits so the operator
# migrates and deploys that quay-server digest from the first reconcile. Every
# other caller leaves it absent and installs the catalog's Quay image.
QUAY_CI_DIGEST=""
SUB_CONFIG=""
if [[ -s "${SHARED_DIR}/quay-ci-image" ]]; then
  QUAY_CI_DIGEST="$(<"${SHARED_DIR}/quay-ci-image")"
  SUB_CONFIG="  config:
    env:
    - name: RELATED_IMAGE_COMPONENT_QUAY
      value: ${QUAY_CI_DIGEST}"
  echo "Deploying CI quay image ${QUAY_CI_DIGEST} through the operator" >&2
fi

function ci_image_fail() {
  echo "ERROR: $1" >&2
  oc -n "${QUAY_NS}" get deployments,jobs,pods -o wide >&2 || true
  oc -n "${QUAY_NS}" describe deployments,jobs >"${ARTIFACT_DIR}/ci-image-describe.txt" 2>&1 || true
  print_failing_pod_logs
  oc -n "${QUAY_NS}" get events --sort-by='.lastTimestamp' >&2 || true
  archive_pod_info
  exit 1
}

# OLM merges Subscription config.env into the operator Deployment; the first
# QuayRegistry reconcile must already see the CI image.
function wait_operator_ci_image() {
  [[ -n "${QUAY_CI_DIGEST}" ]] || return 0
  local deploy value="" deadline=$((SECONDS + 600))
  deploy=$(oc -n "${QUAY_NS}" get csv "${CSV}" -o jsonpath='{.spec.install.spec.deployments[0].name}' || true)
  [[ -n "${deploy}" ]] || ci_image_fail "could not read the operator deployment name from CSV ${CSV}"
  echo "Waiting for operator deployment ${deploy} to roll out with RELATED_IMAGE_COMPONENT_QUAY=${QUAY_CI_DIGEST}..." >&2
  while (( SECONDS < deadline )); do
    value=$(oc -n "${QUAY_NS}" get deployment "${deploy}" \
      -o jsonpath='{.spec.template.spec.containers[*].env[?(@.name=="RELATED_IMAGE_COMPONENT_QUAY")].value}' 2>/dev/null || true)
    if [[ "${value}" == "${QUAY_CI_DIGEST}" ]] && oc -n "${QUAY_NS}" rollout status "deployment/${deploy}" --timeout=10s >&2; then
      echo "Operator deployment ${deploy} rolled out with the CI quay image" >&2
      return 0
    fi
    sleep 10
  done
  ci_image_fail "operator deployment ${deploy} did not roll out with RELATED_IMAGE_COMPONENT_QUAY=${QUAY_CI_DIGEST} within 10m (has '${value}')"
}

# Fail closed unless the operator ran the CI image's migrations in its upgrade
# Job and started the app pods on it without migrating again.
function verify_ci_image_deploy() {
  [[ -n "${QUAY_CI_DIGEST}" ]] || return 0
  local pods job bad route ca code i
  pods=$(oc -n "${QUAY_NS}" get pods -l quay-component=quay-app -o json) || ci_image_fail "could not list quay-app pods"
  jq -r '.items[] | "quay-app pod \(.metadata.name) container-started=\(first(.status.containerStatuses[]? | select(.name == "quay-app") | .state.running.startedAt) // "none") ready=\(first(.status.conditions[]? | select(.type == "Ready") | "\(.status)@\(.lastTransitionTime)") // "none")"' <<<"${pods}" >&2
  [[ "$(jq '.items | length' <<<"${pods}")" -gt 0 ]] || ci_image_fail "no quay-app pods found"
  # quay-entrypoint.sh runs ${QUAYENTRY:-$1}, defaulting to registry.
  bad=$(jq -r --arg img "${QUAY_CI_DIGEST}" '.items[] | .metadata.name as $pod | .spec.containers[] | select(.name == "quay-app")
      | ((first(.env[]? | select(.name == "QUAYENTRY") | .value) // "") as $e
         | if $e != "" then $e else ((.args // [])[0] // "registry") end) as $mode
      | select(.image != $img or $mode != "registry-nomigrate")
      | "\($pod): image=\(.image) entry=\($mode)"' <<<"${pods}")
  [[ -z "${bad}" ]] || ci_image_fail "quay-app pods are not on ${QUAY_CI_DIGEST} with registry-nomigrate: ${bad//$'\n'/; }"

  job=$(oc -n "${QUAY_NS}" get job quay-quay-app-upgrade -o json) || ci_image_fail "upgrade job quay-quay-app-upgrade not found"
  jq -e --arg img "${QUAY_CI_DIGEST}" '(.status.succeeded // 0) >= 1
      and ([.spec.template.spec.containers[] | select(.name == "quay-app-upgrade") | .image] == [$img])' <<<"${job}" >/dev/null \
    || ci_image_fail "upgrade job quay-quay-app-upgrade did not succeed on ${QUAY_CI_DIGEST}"
  echo "Upgrade job and quay-app pods run ${QUAY_CI_DIGEST}" >&2

  route=$(<"${SHARED_DIR}/quayroute")
  [[ -n "${route}" ]] || ci_image_fail "quayroute is empty"
  ca=$(mktemp)
  if [[ -s "${SHARED_DIR}/ssl.cert" ]]; then
    # ENABLE_BUILD_SUPPORT sets TLS_MANAGED=false and installs this cert (leaf +
    # self-signed rootCA appended, see provisioning-tls-commands.sh) on a
    # passthrough route, which the default-ingress-cert CA cannot verify.
    cp "${SHARED_DIR}/ssl.cert" "${ca}"
  else
    oc -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}' >"${ca}" || true
  fi
  [[ -s "${ca}" ]] || ci_image_fail "could not read the CA bundle for the Quay health check"
  for i in $(seq 1 30); do
    code=$(curl -sS --connect-timeout 10 --max-time 30 --cacert "${ca}" -o /dev/null -w '%{http_code}' "${route}/health/instance" || true)
    if [[ "${code}" == "200" ]]; then
      echo "Quay at ${route} is healthy on the CI image" >&2
      rm -f "${ca}"
      return 0
    fi
    echo "Attempt ${i}/30: ${route}/health/instance returned ${code}, retrying..." >&2
    sleep 10
  done
  ci_image_fail "Quay health check at ${route}/health/instance failed"
}

QUAY_OPERATOR_CHANNEL="$QUAY_OPERATOR_CHANNEL"
QUAY_OPERATOR_SOURCE="$QUAY_OPERATOR_SOURCE"

# Azure service-principal credentials used by Terraform. Resolve them from
# the azure-quay-qe cluster profile when present (the same installer SP that
# installed this cluster, ${CLUSTER_PROFILE_DIR}/osServicePrincipal.json,
# keys clientId/clientSecret/tenantId/subscriptionId - the standard installer
# format consumed by ipi-conf-azure and the aks/aro/azure steps); fall back
# to the mounted quay-tests/azure secret for cluster-claim tests, where no
# cluster profile exists (the same QE subscription). Keep the values in
# environment variables so they are not embedded in the Terraform source
# archived in SHARED_DIR. This script deliberately runs without set -x and
# never prints these values.
if [[ -r "${CLUSTER_PROFILE_DIR:-}/osServicePrincipal.json" ]]; then
  AZURE_AUTH_LOCATION="${CLUSTER_PROFILE_DIR}/osServicePrincipal.json"
  ARM_SUBSCRIPTION_ID=$(jq -r .subscriptionId "${AZURE_AUTH_LOCATION}")
  ARM_TENANT_ID=$(jq -r .tenantId "${AZURE_AUTH_LOCATION}")
  ARM_CLIENT_SECRET=$(jq -r .clientSecret "${AZURE_AUTH_LOCATION}")
  ARM_CLIENT_ID=$(jq -r .clientId "${AZURE_AUTH_LOCATION}")
elif [[ -r /var/run/quay-qe-azure-installer-credentials/osServicePrincipal.json ]]; then
  # Cluster-claim tests: the same installer SP the quay-qe Hive pool used to
  # install the claimed cluster (quay-tests/azure-quay-qe). The storage
  # account is created inside the cluster's resource group, so the SP must
  # see the installer subscription; the legacy storage SP in the last branch
  # belongs to a different subscription and cannot resolve that RG.
  AZURE_AUTH_LOCATION=/var/run/quay-qe-azure-installer-credentials/osServicePrincipal.json
  ARM_SUBSCRIPTION_ID=$(jq -r .subscriptionId "${AZURE_AUTH_LOCATION}")
  ARM_TENANT_ID=$(jq -r .tenantId "${AZURE_AUTH_LOCATION}")
  ARM_CLIENT_SECRET=$(jq -r .clientSecret "${AZURE_AUTH_LOCATION}")
  ARM_CLIENT_ID=$(jq -r .clientId "${AZURE_AUTH_LOCATION}")
elif [[ -r /var/run/quay-qe-azure-secret/client_id ]]; then
  ARM_SUBSCRIPTION_ID=$(cat /var/run/quay-qe-azure-secret/subscription_id)
  ARM_TENANT_ID=$(cat /var/run/quay-qe-azure-secret/tenant_id)
  ARM_CLIENT_SECRET=$(cat /var/run/quay-qe-azure-secret/client_secret)
  ARM_CLIENT_ID=$(cat /var/run/quay-qe-azure-secret/client_id)
else
  echo "ERROR: no Azure service principal found for storage provisioning." >&2
  echo "       Neither \${CLUSTER_PROFILE_DIR}/osServicePrincipal.json (cluster" >&2
  echo "       profile tests) nor /var/run/quay-qe-azure-secret (cluster-claim" >&2
  echo "       tests) is available." >&2
  exit 1
fi
export ARM_SUBSCRIPTION_ID ARM_TENANT_ID ARM_CLIENT_SECRET ARM_CLIENT_ID

# Create the blob storage inside the OpenShift cluster's own resource group rather
# than a dedicated one, so it lives and dies with the cluster. The RG is read from
# the live cluster's infrastructure status (covers both installer-created
# "<infraID>-rg" and user-provided RG names). Terraform references it as a data
# source (below), so it is never created or destroyed by this step. The RG name is
# also shared with quay-deprovision so it can target the same RG on teardown.
CLUSTER_RESOURCE_GROUP=$(oc get infrastructure cluster \
  -o jsonpath='{.status.platformStatus.azure.resourceGroupName}' 2>/dev/null || true)
if [[ -z "${CLUSTER_RESOURCE_GROUP}" ]]; then
  echo "ERROR: could not determine the cluster's Azure resource group from" >&2
  echo "       infrastructure/cluster .status.platformStatus.azure.resourceGroupName." >&2
  exit 1
fi
echo "Creating Quay Azure blob storage in cluster resource group ${CLUSTER_RESOURCE_GROUP}"
printf '%s' "${CLUSTER_RESOURCE_GROUP}" > "${SHARED_DIR}/QUAY_AZURE_RESOURCE_GROUP"

# Azure storage-account names are globally unique, 3-24 characters, lowercase,
# and alphanumeric only. Include CI identity plus time/randomness and truncate.
function new_azure_storage_name() {
  local identity random_part suffix timestamp
  identity="${UNIQUE_HASH:-${NAMESPACE:-ns}}"
  identity="$(printf '%s' "${identity}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')"
  [[ -n "${identity}" ]] || identity="ns"
  identity="${identity}000"
  identity="${identity:0:3}"
  printf -v random_part '%05d' "${RANDOM}"
  timestamp="$(date +%s)"
  timestamp="${timestamp: -10}"
  suffix="${identity}${timestamp}${random_part}"
  printf 'quayci%s\n' "${suffix}" | cut -c1-24
}

mkdir -p /tmp/QUAY_AZURE && cd /tmp/QUAY_AZURE

cat >>variables.tf <<EOF
variable "resource_group" {
  default = "quayazure"
}

variable "storage_account" {
  default = "quayazure"
}

variable "storage_container" {
  default = "quayazure"
}
EOF

cat >>create_azure_storage_container.tf <<EOF
terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.0"
    }
  }
}

provider "azurerm" {
  features {}
}

# Reuse the cluster's existing resource group instead of creating our own. It is a
# data source, so terraform never creates or destroys it; only the storage account
# and container below are managed by this state.
data "azurerm_resource_group" "quayazure" {
  name = var.resource_group
}

resource "azurerm_storage_account" "quayazure" {
  name                     = var.storage_account
  resource_group_name      = data.azurerm_resource_group.quayazure.name
  location                 = data.azurerm_resource_group.quayazure.location
  account_tier             = "Standard"
  account_replication_type = "GRS"
}

resource "azurerm_storage_container" "quayazure" {
  name                  = var.storage_container
  storage_account_id    = azurerm_storage_account.quayazure.id
  container_access_type = "private"
}

data "azurerm_storage_account_sas" "quayazure" {
  connection_string = azurerm_storage_account.quayazure.primary_connection_string
  https_only        = true

  resource_types {
    service   = true
    container = true
    object    = true
  }

  services {
    blob  = true
    queue = false
    table = false
    file  = false
  }

  start  = timestamp()
  expiry = timeadd(timestamp(), "8760h")

  permissions {
    read    = true
    write   = true
    delete  = true
    list    = true
    add     = true
    create  = true
    update  = true
    process = false
    tag     = false
    filter  = false
  }
}

output "sas_url_query_string" {
  value     = data.azurerm_storage_account_sas.quayazure.sas
  sensitive = true
}

output "primary_access_key" {
  value     = azurerm_storage_account.quayazure.primary_access_key
  sensitive = true
}
EOF

terraform init
# The resource group is fixed to the cluster's RG; only the storage account/container
# name is regenerated on retry (storage-account names are globally unique).
export TF_VAR_resource_group="${CLUSTER_RESOURCE_GROUP}"
tf_apply_rc=1
for _ in 1 2 3 4 5; do
  QUAY_AZURE_STORAGE_ID="$(new_azure_storage_name)"
  echo "Quay Azure storage account is ${QUAY_AZURE_STORAGE_ID}"
  export TF_VAR_storage_account="${QUAY_AZURE_STORAGE_ID}"
  export TF_VAR_storage_container="${QUAY_AZURE_STORAGE_ID}"
  tf_apply_rc=0
  terraform apply -auto-approve || tf_apply_rc=$?
  if [[ "${tf_apply_rc}" -eq 0 ]]; then
    break
  fi
  echo "terraform apply failed with exit code ${tf_apply_rc}; retrying with a new bucket name" >&2
  terraform destroy -auto-approve || true
done

# Share Terraform state and the storage ID for quay-deprovision. The archive is
# confined to SHARED_DIR and can contain sensitive Terraform state; do not print it.
printf '%s' "${QUAY_AZURE_STORAGE_ID}" > "${SHARED_DIR}/QUAY_AZURE_STORAGE_ID"
tar -czf terraform.tgz --exclude=".terraform" *
cp terraform.tgz "${SHARED_DIR}/terraform.tgz"

if [[ "${tf_apply_rc}" -ne 0 ]]; then
  echo "terraform apply failed with exit code ${tf_apply_rc}" >&2
  exit "${tf_apply_rc}"
fi

AZURE_ACCOUNT_KEY=$(terraform output -raw primary_access_key)
SAS_TOKEN=$(terraform output -raw sas_url_query_string)

#Deploy Quay Operator to OCP namespace 'quay-enterprise'
cat <<EOF | oc apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: quay-enterprise
EOF

cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: quay
  namespace: quay-enterprise
spec:
  targetNamespaces:
  - quay-enterprise
EOF

SUB=$(
  cat <<EOF | oc apply -f - -o jsonpath='{.metadata.name}'
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: quay-operator
  namespace: quay-enterprise
spec:
  installPlanApproval: Automatic
  name: quay-operator
  channel: $QUAY_OPERATOR_CHANNEL
  source: $QUAY_OPERATOR_SOURCE
  sourceNamespace: openshift-marketplace
${SUB_CONFIG}
EOF
)

echo "The Quay Operator subscription is $SUB"

CSV_READY=false
for _ in {1..60}; do
  CSV=$(oc -n quay-enterprise get subscription quay-operator -o jsonpath='{.status.installedCSV}' || true)
  if [[ -n "$CSV" ]]; then
    if [[ "$(oc -n quay-enterprise get csv "$CSV" -o jsonpath='{.status.phase}')" == "Succeeded" ]]; then
      echo "ClusterServiceVersion \"$CSV\" ready"
      CSV_READY=true
      break
    fi
  fi
  sleep 10
done
if [[ "$CSV_READY" != "true" ]]; then
  echo "Timed out waiting for Quay Operator CSV to reach Succeeded phase" >&2
  echo "=== CSV Status ===" >&2
  oc -n quay-enterprise get csv -o wide 2>&1 || true
  echo "=== Subscription Status ===" >&2
  oc -n quay-enterprise get subscription quay-operator -o jsonpath='{.status}' 2>&1 || true
  echo "" >&2
  echo "=== CatalogSource Status ===" >&2
  oc get catalogsource -n openshift-marketplace -o wide 2>&1 || true
  archive_pod_info
  exit 1
fi
echo "Quay Operator is deployed successfully"

echo "Waiting for QuayRegistry CRD to be available..."
for _ in {1..30}; do
  if oc get crd quayregistries.quay.redhat.com &>/dev/null; then
    echo "QuayRegistry CRD is available"
    break
  fi
  sleep 5
done
if ! oc get crd quayregistries.quay.redhat.com &>/dev/null; then
  echo "Timed out waiting for QuayRegistry CRD" >&2
  echo "=== Operator Pod Logs ===" >&2
  oc logs -n quay-enterprise -l name=quay-operator --tail=100 2>&1 || true
  echo "=== Events ===" >&2
  oc get events -n quay-enterprise --sort-by='.lastTimestamp' 2>&1 | tail -30 || true
  archive_pod_info
  exit 1
fi

#Deploy Quay, here disable monitoring component. Storage is unmanaged AzureStorage.
cat >>config.yaml <<EOF
CREATE_PRIVATE_REPO_ON_PUSH: true
CREATE_NAMESPACE_ON_PUSH: true
FEATURE_EXTENDED_REPOSITORY_NAMES: true
FEATURE_QUOTA_MANAGEMENT: true
FEATURE_AUTO_PRUNE: true
FEATURE_PROXY_CACHE: true
PERMANENTLY_DELETE_TAGS: true
RESET_CHILD_MANIFEST_EXPIRATION: true
FEATURE_PROXY_STORAGE: true
FEATURE_SUPERUSER_CONFIGDUMP: true
FEATURE_UI_V2: true
FEATURE_SUPERUSERS_FULL_ACCESS: true
FEATURE_UI_MODELCARD: true
USERFILES_LOCATION: default
USERFILES_PATH: userfiles/
DISTRIBUTED_STORAGE_DEFAULT_LOCATIONS:
  - default
DISTRIBUTED_STORAGE_PREFERENCE:
  - default
DISTRIBUTED_STORAGE_CONFIG:
  default:
    - AzureStorage
    - azure_account_key: $AZURE_ACCOUNT_KEY
      azure_account_name: $QUAY_AZURE_STORAGE_ID
      azure_container: $QUAY_AZURE_STORAGE_ID
      sas_token: $SAS_TOKEN
      storage_path: /quayazuredata/quayregistry
FEATURE_ANONYMOUS_ACCESS: true
BROWSER_API_CALLS_XHR_ONLY: false
FEATURE_USERNAME_CONFIRMATION: false
AUTHENTICATION_TYPE: Database
FEATURE_LISTEN_IP_VERSION: IPv4
REPO_MIRROR_ROLLBACK: false
AUTOPRUNE_TASK_RUN_MINIMUM_INTERVAL_MINUTES: 1
FEATURE_IMAGE_EXPIRY_TRIGGER: true
NOTIFICATION_TASK_RUN_MINIMUM_INTERVAL_MINUTES: 1
DEFAULT_TAG_EXPIRATION: 2w
TAG_EXPIRATION_OPTIONS:
  - 2w
  - 4w
  - 8w
  - 1d
REDIS_FLUSH_INTERVAL_SECONDS: 30
FEATURE_IMAGE_PULL_STATS: true
FEATURE_ORG_MIRROR: true
FEATURE_IMMUTABLE_TAGS: true
PULL_METRICS_REDIS:
        host: quay-quay-redis
        port: 6379
        db: 1
EOF

# Merge a config fragment into config.yaml with list-append semantics.
# Validate first so a present-but-malformed fragment fails the step clearly
# instead of corrupting config.yaml.
function merge_config_fragment() {
	local fragment="$1"
	if ! yq e 'true' "${fragment}" >/dev/null 2>&1; then
		echo "ERROR: ${fragment} is not valid YAML" >&2
		exit 1
	fi
	yq eval-all -i 'select(fileIndex == 0) *+ select(fileIndex == 1)' config.yaml "${fragment}"
}

# Mailpit and OTel fragments merge before QUAY_EXTRA_CONFIG, so an explicit
# override still wins. A missing fragment is a silent no-op.
if [[ -s "${SHARED_DIR}/quay-mail-config.yaml" ]]; then
	echo "Merging Mailpit config fragment into defaults..."
	merge_config_fragment "${SHARED_DIR}/quay-mail-config.yaml"
fi

if [[ -s "${SHARED_DIR}/quay-otel-config.yaml" ]]; then
	echo "Merging Jaeger/OTel config fragment into defaults..."
	merge_config_fragment "${SHARED_DIR}/quay-otel-config.yaml"
fi

# Unmanaged DB fragments from quay-database-intg-* steps. At most one should
# exist; the first match wins.
DATABASE_CONFIG_FRAGMENT=""
for candidate in \
	"${SHARED_DIR}/quay-database-aws-rds-config.yaml" \
	"${SHARED_DIR}/quay-database-azure-postgres-config.yaml"
do
	if [[ -s "${candidate}" ]]; then
		DATABASE_CONFIG_FRAGMENT="${candidate}"
		break
	fi
done
POSTGRES_MANAGED="true"
if [[ -n "${DATABASE_CONFIG_FRAGMENT}" ]]; then
	echo "Merging unmanaged database config fragment ${DATABASE_CONFIG_FRAGMENT} into defaults..."
	merge_config_fragment "${DATABASE_CONFIG_FRAGMENT}"
	POSTGRES_MANAGED="false"
fi

# Merge caller-provided extra config if set
if [[ -n "${QUAY_EXTRA_CONFIG:-}" ]]; then
	echo "Merging extra Quay config into defaults..."
	echo "${QUAY_EXTRA_CONFIG}" >extra_config.yaml
	merge_config_fragment extra_config.yaml
fi

# Strip field-group keys for components this CR keeps managed. The operator
# injects those values; leaving them in configBundleSecret blocks rollout.
# Keep DB_URI / DB_CONNECTION_ARGS when an unmanaged database fragment was
# merged above. Only run when overlays may have injected managed-component keys.
if [[ -n "${QUAY_EXTRA_CONFIG:-}" || -n "${DATABASE_CONFIG_FRAGMENT}" ]]; then
	yq -i '
		del(
			.FEATURE_SECURITY_SCANNER,
			.FEATURE_SECURITY_NOTIFICATIONS,
			.SECURITY_SCANNER_ENDPOINT,
			.SECURITY_SCANNER_INDEXING_INTERVAL,
			.SECURITY_SCANNER_V4_ENDPOINT,
			.SECURITY_SCANNER_V4_NAMESPACE_WHITELIST,
			.SECURITY_SCANNER_V4_PSK,
			.FEATURE_REPO_MIRROR,
			.REPO_MIRROR_INTERVAL,
			.REPO_MIRROR_SERVER_HOSTNAME,
			.REPO_MIRROR_TLS_VERIFY,
			.BUILDLOGS_REDIS,
			.USER_EVENTS_REDIS,
			.SERVER_HOSTNAME,
			.PREFERRED_URL_SCHEME,
			.EXTERNAL_TLS_TERMINATION
		)
	' config.yaml
	if [[ "${POSTGRES_MANAGED}" == "true" ]]; then
		yq -i 'del(.DB_URI, .DB_CONNECTION_ARGS)' config.yaml
	fi
fi

# Build support requires unmanaged TLS plus a virtual builder. When enabled, the
# quay-provisioning-{tls,builder} steps have already written the
# cert/key, build-cluster CA, and builder config to SHARED_DIR. Fold the builder
# config into the bundle (after the extra-config merge, so it is not stripped) and
# hand the operator the unmanaged cert material. Do not echo config_builder.yaml:
# it carries the Quay password and builder SA token. (This script runs without
# set -x, so the append below is not traced.)
TLS_MANAGED="true"
if [[ "${ENABLE_BUILD_SUPPORT:-false}" == "true" ]]; then
  echo "Build support enabled: configuring unmanaged TLS + virtual builder" >&2
  for f in config_builder.yaml ssl.cert ssl.key build_cluster.crt; do
    if [[ ! -s "${SHARED_DIR}/${f}" ]]; then
      echo "ERROR: ENABLE_BUILD_SUPPORT=true but ${SHARED_DIR}/${f} is missing." >&2
      echo "       Ensure quay-provisioning-tls and -builder ran first." >&2
      exit 1
    fi
  done
  TLS_MANAGED="false"
  cat "${SHARED_DIR}/config_builder.yaml" >> config.yaml

  # The builder image is always the RELATED_IMAGE_COMPONENT_BUILDER the
  # Subscription's installed CSV ships, so the builder matches the installed
  # operator. quay-provisioning-builder leaves "from-csv" for it. No fallback.
  if ! grep -qE '^ *BUILDER_CONTAINER_IMAGE: from-csv$' config.yaml; then
    echo "ERROR: config_builder.yaml has no 'BUILDER_CONTAINER_IMAGE: from-csv' line to fill" >&2
    exit 1
  fi
  csv_json=$(oc -n quay-enterprise get csv "$CSV" -o json)
  mapfile -t builder_images < <(jq -r '[.spec.install.spec.deployments[]?.spec.template.spec.containers[]?.env[]?
      | select(.name == "RELATED_IMAGE_COMPONENT_BUILDER") | .value // empty | select(. != "")]
      | unique | .[]' <<<"$csv_json")
  if [[ ${#builder_images[@]} -ne 1 ]]; then
    echo "ERROR: CSV ${CSV} must set exactly one non-empty RELATED_IMAGE_COMPONENT_BUILDER value; got: ${builder_images[*]:-none}" >&2
    exit 1
  fi
  echo "Builder image from CSV ${CSV}: ${builder_images[0]}" >&2
  sed -i -E "s|^( *BUILDER_CONTAINER_IMAGE:) from-csv$|\1 ${builder_images[0]}|" config.yaml

  secret_args=(
    --from-file config.yaml=./config.yaml
    --from-file ssl.cert="${SHARED_DIR}/ssl.cert"
    --from-file ssl.key="${SHARED_DIR}/ssl.key"
    --from-file extra_ca_cert_build_cluster.crt="${SHARED_DIR}/build_cluster.crt"
  )
else
  secret_args=(--from-file config.yaml=./config.yaml)
fi

# configBundleSecret name. The GCP SQL handling (client certs in the bundle
# and the postgresql-client-certs name) returns with the GCP database lane.
CONFIG_BUNDLE_SECRET_NAME="config-bundle-secret"

oc create secret generic -n quay-enterprise "${CONFIG_BUNDLE_SECRET_NAME}" "${secret_args[@]}"

wait_operator_ci_image

echo "Creating Quay registry..." >&2
cat <<EOF | oc apply -f -
apiVersion: quay.redhat.com/v1
kind: QuayRegistry
metadata:
  name: quay
  namespace: quay-enterprise
spec:
  configBundleSecret: ${CONFIG_BUNDLE_SECRET_NAME}
  components:
  - kind: objectstorage
    managed: false
  - kind: monitoring
    managed: false
  - kind: postgres
    managed: ${POSTGRES_MANAGED}
  - kind: horizontalpodautoscaler
    managed: false
  - kind: quay
    managed: true
  - kind: mirror
    managed: true
  - kind: clair
    managed: true
  - kind: tls
    managed: ${TLS_MANAGED}
  - kind: route
    managed: true
EOF

echo "Waiting for Quay to become ready (timeout: 15m)..." >&2
for i in $(seq 1 90); do
  status="$(oc -n "${QUAY_NS}" get quayregistry quay -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)"
  if [[ "$status" == "True" ]]; then
    echo "Quay is ready (after $((i * 10))s)" >&2
    oc -n "${QUAY_NS}" get quayregistries -o yaml >"$ARTIFACT_DIR/quayregistries.yaml"
    oc get quayregistry quay -n "${QUAY_NS}" -o jsonpath='{.status.registryEndpoint}' > "$SHARED_DIR"/quayroute || true
    verify_ci_image_deploy
    archive_pod_info
    exit 0
  fi
  if (( i % 6 == 0 )); then
    echo "[$((i * 10))s] Quay not ready yet. Component status:" >&2
    print_quayregistry_conditions
  fi
  sleep 10
done

echo "Timed out waiting for Quay to become ready" >&2
echo "Final QuayRegistry conditions:" >&2
print_quayregistry_conditions
echo "Pods in ${QUAY_NS} namespace:" >&2
oc -n "${QUAY_NS}" get pods -o wide >&2 || true
print_failing_pod_logs
echo "Events in ${QUAY_NS} namespace:" >&2
oc -n "${QUAY_NS}" get events --sort-by='.lastTimestamp' >&2 || true

oc -n "${QUAY_NS}" get quayregistries -o yaml >"$ARTIFACT_DIR/quayregistries.yaml" || true
oc -n "${QUAY_NS}" get pods -o yaml >"$ARTIFACT_DIR/quay-pods.yaml" || true
oc -n "${QUAY_NS}" get events --sort-by='.lastTimestamp' -o yaml >"$ARTIFACT_DIR/quay-events.yaml" || true
oc -n "${QUAY_NS}" get deployments -o yaml >"$ARTIFACT_DIR/quay-deployments.yaml" || true
archive_pod_info
exit 1
