#!/usr/bin/env bash
set -euo pipefail

LOG="${ARTIFACT_DIR}/provision.log"
log() { echo "$(date -u '+%Y-%m-%d %H:%M:%S UTC') | $*" | tee -a "${LOG}"; }

# Validate required tools are available
# NOTE: gcloud is NOT needed here. TFC remote execution handles GCP auth
# via the WIF variable set on the TFC workspace — no local gcloud required.
for tool in jq curl sha256sum; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    log "ERROR: Required tool '${tool}' not found in image"
    log "The gcp-hcp-infra-base image should include all required utilities"
    exit 1
  fi
done

log "All required tools available"

# Validate the mounted Terraform CLI config and read its token for API calls.
if [[ ! -r "${TF_CLI_CONFIG_FILE}" ]]; then
  log "ERROR: ${TF_CLI_CONFIG_FILE} not found or not readable"
  exit 1
fi
if ! TFC_TOKEN=$(jq -er '.credentials["app.terraform.io"].token | strings | select(length > 0)' "${TF_CLI_CONFIG_FILE}" 2>/dev/null); then
  log "ERROR: HCP Terraform credentials file has no valid app.terraform.io token"
  exit 1
fi

# Retry wrapper for TFC API calls with exponential backoff
tfc_api_call() {
  local max_retries=3
  local attempt=1
  
  while (( attempt <= max_retries )); do
    if output=$(curl -sf --connect-timeout 10 --max-time 60 "$@" 2>&1); then
      echo "${output}"
      return 0
    fi
    
    if (( attempt < max_retries )); then
      local wait_time=$((attempt * 5))
      log "API call failed (attempt ${attempt}/${max_retries}), retrying in ${wait_time}s..." >&2
      sleep ${wait_time}
    fi
    
    ((attempt++))
  done
  
  log "ERROR: API call failed after ${max_retries} attempts" >&2
  return 1
}

# --- Install Terraform ---

# gcp-hcp-infra-src contains the gcp-hcp-infra repo at the working directory: the
# code under test in gcp-hcp-infra jobs, or the latest promoted main in component
# repository jobs (e.g. gecko).
# Read terraform version from .tool-versions to ensure consistency with local dev.
REPO_ROOT="$(pwd)"
TERRAFORM_VERSION="$(awk '$1 == "terraform" { print $2; exit }' "${REPO_ROOT}/.tool-versions")"

if [[ -z "${TERRAFORM_VERSION}" ]]; then
  log "ERROR: Failed to read terraform version from .tool-versions"
  exit 1
fi

if [[ ! "${TERRAFORM_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9]+)?$ ]]; then
  log "ERROR: Invalid terraform version format: ${TERRAFORM_VERSION}"
  exit 1
fi

log "Installing Terraform ${TERRAFORM_VERSION}..."
curl -fsSL --connect-timeout 15 --max-time 300 "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip" -o /tmp/terraform.zip
# Use python3 (available in UBI9 image) to extract zip since unzip is not installed
python3 -c "import zipfile; zipfile.ZipFile('/tmp/terraform.zip').extractall('/tmp')"
chmod +x /tmp/terraform
export PATH="/tmp:${PATH}"

terraform version

# --- Generate Run ID ---

# Transform BUILD_ID (16-19 digit number) to valid run-id format
# Format: 'b' + first 7 hex chars of SHA-256(BUILD_ID) = 8 chars total
# Example: BUILD_ID=1770620651384959 → run_id=b7a3f2e1
# Use sha256sum (universally available in UBI9 base image)
RUN_ID="b$(echo -n "${BUILD_ID}" | sha256sum | cut -c1-7)"

log "Generated run ID: ${RUN_ID} (from BUILD_ID: ${BUILD_ID})"

# Validate run-id format (should always pass with hash-based approach)
if [[ ! "${RUN_ID}" =~ ^[a-z][a-z0-9]{2,15}$ ]]; then
  log "ERROR: Generated run-id '${RUN_ID}' is invalid"
  log "This should never happen with hash-based generation"
  exit 1
fi

WORKSPACE_NAME="platform-e2e-${RUN_ID}"
REGION="${GCP_REGION:-northamerica-northeast2}"
TESTED_SHA_PATH="${SHARED_DIR}/gcp-hcp-tested-sha"

if [[ ! -s "${TESTED_SHA_PATH}" ]]; then
  log "ERROR: Tested gcp-hcp-infra SHA is missing or empty: ${TESTED_SHA_PATH}"
  exit 1
fi
GIT_REVISION="$(<"${TESTED_SHA_PATH}")"

if [[ ! "${GIT_REVISION}" =~ ^[0-9a-f]{40}$ ]]; then
  log "ERROR: Tested gcp-hcp-infra SHA is not a full lowercase Git SHA"
  exit 1
fi

log "Configuration:"
log "  Run ID:      ${RUN_ID}"
log "  Workspace:   ${WORKSPACE_NAME}"
log "  Region:      ${REGION}"
log "  Git revision: ${GIT_REVISION}"
log "  BUILD_ID:    ${BUILD_ID}"
log "  JOB_NAME:    ${JOB_NAME:-unknown}"

# --- Render Template ---

cd "${REPO_ROOT}"  # gcp-hcp-infra repo root (from: gcp-hcp-infra-src)

# Components to deploy from a pull request build (gcp-hcp-component-refs)
COMPONENT_REF_ARGS=()
COMPONENT_REFS_PATH="${SHARED_DIR}/gcp-hcp-component-refs"
if [[ -s "${COMPONENT_REFS_PATH}" ]]; then
  if ! grep -q -- '--component-ref' scripts/e2e-render.sh; then
    log "ERROR: this gcp-hcp-infra checkout predates e2e-render.sh --component-ref"
    log "  (openshift-online/gcp-hcp-infra#2588); rebase it to deploy component pull request builds"
    exit 1
  fi
  while read -r component_ref; do
    [[ -n "${component_ref}" ]] || continue
    COMPONENT_REF_ARGS+=(--component-ref "${component_ref}")
    log "  Component:   ${component_ref} (pull request build)"
  done <"${COMPONENT_REFS_PATH}"
fi

log "Rendering e2e template..."
RENDERED_DIR="$(./scripts/e2e-render.sh ${COMPONENT_REF_ARGS[@]+"${COMPONENT_REF_ARGS[@]}"} "${RUN_ID}" "${REGION}" "${GIT_REVISION}")"

if [[ ! -d "${RENDERED_DIR}" ]]; then
  log "ERROR: Render script failed - directory not created"
  exit 1
fi

log "Template rendered to: ${RENDERED_DIR}"

# --- Write predictable project IDs to SHARED_DIR early ---
# Project IDs are deterministic from RUN_ID and REGION. Write them now so
# the cleanup step can find and delete projects even if terraform apply fails
# partway through. Without this, a partial apply leaves orphaned GCP projects
# that burn money until the 24h TFC auto-destroy fires.
REGION_CODE=$(grep "^  ${REGION}:" "${REPO_ROOT}/terraform/metadata/regions.yaml" | awk '{print $2}')
if [[ -z "${REGION_CODE}" ]]; then
  log "ERROR: Unknown region '${REGION}' — not found in metadata/regions.yaml"
  exit 1
fi

REGION_PROJECT_ID="e2e-reg-${REGION_CODE}-${RUN_ID}"
MC_PROJECT_ID="e2e-mgt-${REGION_CODE}-${RUN_ID}"
SERVICE_PROJECT_ID="e2e-svc-${REGION_CODE}-${RUN_ID}"

echo "${REGION_PROJECT_ID}" > "${SHARED_DIR}/region-project-id"
echo "${REGION_PROJECT_ID}-gke" > "${SHARED_DIR}/region-cluster-name"
echo "${MC_PROJECT_ID}" > "${SHARED_DIR}/mc-project-id"
echo "${MC_PROJECT_ID}-gke" > "${SHARED_DIR}/mc-cluster-name"
echo "${SERVICE_PROJECT_ID}" > "${SHARED_DIR}/service-project-id"
echo "${WORKSPACE_NAME}" > "${SHARED_DIR}/workspace-name"
echo "${RUN_ID}" > "${SHARED_DIR}/run-id"
echo "${REGION}" > "${SHARED_DIR}/region"

log "Early SHARED_DIR outputs written (for cleanup on failure):"
log "  Region Project:  ${REGION_PROJECT_ID}"
log "  MC Project:      ${MC_PROJECT_ID}"
log "  Service Project: ${SERVICE_PROJECT_ID}"

# --- Configure Terraform ---

cd "${RENDERED_DIR}"

# Disable terraform's interactive prompts
export TF_INPUT=false
export TF_IN_AUTOMATION=true

# HCP Terraform runs plan and apply remotely with workspace credentials, but
# terraform import always executes locally in this Prow step. Use the WIF
# credential prepared by hypershift-gcp-wif-auth so the Google provider can
# read orphaned Firestore databases during recovery.
WIF_CREDENTIAL_FILE="${SHARED_DIR}/wif-cred.json"
if [[ ! -r "${WIF_CREDENTIAL_FILE}" ]]; then
  log "ERROR: ${WIF_CREDENTIAL_FILE} not found or not readable"
  log "The hypershift-gcp-wif-auth step must run before gcp-hcp-tf-provision"
  exit 1
fi
export GOOGLE_APPLICATION_CREDENTIALS="${WIF_CREDENTIAL_FILE}"

# --- Terraform Init ---

log "Initializing terraform (auto-creates TFC workspace)..."
if ! terraform init -no-color 2>&1 | tee -a "${LOG}"; then
  log "ERROR: terraform init failed"
  exit 1
fi

log "Workspace ${WORKSPACE_NAME} created successfully"

# --- Set Auto-Destroy ---

log "Configuring auto-destroy (24h safety net)..."

TFC_ORG="hp-platform-engineering"

# Get workspace ID from TFC API (with retry)
WORKSPACE_RESPONSE=$(tfc_api_call \
  "https://app.terraform.io/api/v2/organizations/${TFC_ORG}/workspaces/${WORKSPACE_NAME}" \
  -H "Authorization: Bearer ${TFC_TOKEN}" \
  -H "Content-Type: application/vnd.api+json")

WORKSPACE_ID=$(echo "${WORKSPACE_RESPONSE}" | jq -r '.data.id')

if [[ -z "${WORKSPACE_ID}" || "${WORKSPACE_ID}" == "null" ]]; then
  log "ERROR: Failed to retrieve workspace ID from TFC API"
  log "Workspace may not have been created properly"
  exit 1
fi

log "Workspace ID: ${WORKSPACE_ID}"

# Set auto-destroy to 24h (with retry)
if ! tfc_api_call -X PATCH \
  "https://app.terraform.io/api/v2/workspaces/${WORKSPACE_ID}" \
  -H "Authorization: Bearer ${TFC_TOKEN}" \
  -H "Content-Type: application/vnd.api+json" \
  -d "{\"data\":{\"type\":\"workspaces\",\"attributes\":{\"auto-destroy-activity-duration\":\"24h\"}}}" \
  > /dev/null; then
  log "WARNING: Failed to set auto-destroy after retries (non-fatal)"
  log "Resources may need manual cleanup if pipeline crashes"
else
  log "Auto-destroy configured successfully"
fi

# --- Terraform Apply (with retry) ---

log "Running terraform apply..."
log "TFC workspace: https://app.terraform.io/app/${TFC_ORG}/workspaces/${WORKSPACE_NAME}"

# Errors that retrying cannot fix — fail fast instead of wasting time
NON_TRANSIENT_ERRORS="quota.*exceeded|forbidden|invalid.*configuration|unauthorized"

# Workaround for hashicorp/terraform-provider-google#22533:
# google_firestore_database has a read-after-write consistency bug on newly
# created projects. The provider creates the database, but the immediate GET
# returns 404, so the resource is dropped from state. The next apply attempt
# then fails with 409 "already exists" because the database is in GCP but not
# in state. Fix: detect the 409, extract the project ID, and import the
# orphaned resources before retrying.
import_orphaned_firestore() {
  local output="$1"

  # Check for the Firestore 409 pattern.
  # TFC remote output splits the error across multiple lines with │ prefixes,
  # so we check for both strings independently rather than on a single line.
  if ! grep -q "Database already exists" <<<"${output}"; then
    return 1
  fi
  if ! grep -q "google_firestore_database" <<<"${output}"; then
    return 1
  fi

  log "Detected Firestore provider bug (hashicorp/terraform-provider-google#22533)"
  log "Database exists in GCP but not in state — attempting import..."

  # The project ID is deterministic and was computed before apply so cleanup
  # can recover from partial provisioning. Terraform outputs and state may be
  # incomplete when the provider drops Firestore after creating it.
  local mc_project="${MC_PROJECT_ID:-}"
  if [[ -z "${mc_project}" ]]; then
    log "ERROR: Could not determine MC project ID for import"
    return 1
  fi

  log "MC Project ID: ${mc_project}"

  local imported=0
  for db_name in specs status; do
    local address="module.management_cluster.google_firestore_database.${db_name}"
    local import_id="projects/${mc_project}/databases/${db_name}"

    # Only import if the error mentions this specific database
    if grep -q "google_firestore_database.${db_name}" <<<"${output}"; then
      log "Importing ${address} <- ${import_id}"
      if terraform import -no-color "${address}" "${import_id}" 2>&1 | tee -a "${LOG}"; then
        log "Successfully imported ${db_name} database"
        imported=$((imported + 1))
      else
        log "WARNING: Failed to import ${db_name} database"
      fi
    fi
  done

  if [[ ${imported} -gt 0 ]]; then
    log "Imported ${imported} orphaned Firestore database(s)"
    return 0
  fi
  return 1
}

# A failed apply can leave resources in the remote state before Terraform has
# produced its normal outputs. Preserve the folder ID when that happens so the
# cleanup step can delete the per-run folder before it clears the workspace.
parse_folder_id() {
  awk -F= '$1 ~ /^[[:space:]]*folder_id[[:space:]]*$/ { value=$2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); gsub(/^"|"$/, "", value); print value; exit }'
}

recover_partial_folder_id() {
  local folder_id=""

  log "Attempting to recover E2E folder ID from partial Terraform state..."

  # Prefer the root output when Terraform recorded it despite the failed apply.
  folder_id=$(terraform output -json 2>>"${LOG}" | \
    jq -er '.region.value.folder_id | strings | select(length > 0)' 2>>"${LOG}" || true)

  # Root outputs are not guaranteed after a partial apply, but the folder
  # resource itself is already present in remote state if it was created.
  if [[ -z "${folder_id}" ]]; then
    folder_id=$(terraform state show -no-color module.region.google_folder.region 2>>"${LOG}" | \
      parse_folder_id || true)
  fi

  if [[ -z "${folder_id}" ]]; then
    log "WARNING: Could not recover E2E folder ID from partial Terraform state"
    return 1
  fi

  printf '%s\n' "${folder_id}" > "${SHARED_DIR}/region-folder-id"
  log "Recovered E2E folder ID: ${folder_id}"
}

# A failed apply also strands the customer project: unlike the region/MC/service
# projects its ID is not deterministic (it carries a random uniqueness suffix),
# so the cleanup step can only learn it from Terraform outputs, which a failed
# apply may never produce. Without recovery the cleanup cannot delete the
# project, and the per-run folder deletion then fails forever
# (FOLDER_TO_DELETE_NON_EMPTY_VIOLATION), leaking the project, the folder and
# the TFC workspace. The cleanup step re-discovers the project by label as a
# backstop; this recovery covers the cases Terraform state can answer.
parse_project_id() {
  awk -F= '$1 ~ /^[[:space:]]*project_id[[:space:]]*$/ { value=$2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); gsub(/^"|"$/, "", value); print value; exit }'
}

recover_partial_customer_project_id() {
  local project_id=""

  log "Attempting to recover customer project ID from partial Terraform state..."

  # Prefer the root output when Terraform recorded it despite the failed apply.
  project_id=$(terraform output -json 2>>"${LOG}" | \
    jq -er '.customer_project_id.value | strings | select(length > 0)' 2>>"${LOG}" || true)

  # The project resource is already present in remote state if it was created;
  # it lives in the project-factory module under modules/customer-project.
  if [[ -z "${project_id}" ]]; then
    project_id=$(terraform state show -no-color \
      'module.customer_project.module.project.google_project.project' 2>>"${LOG}" | \
      parse_project_id || true)
  fi

  if [[ -z "${project_id}" ]]; then
    log "WARNING: Could not recover customer project ID from partial Terraform state"
    return 1
  fi

  printf '%s\n' "${project_id}" > "${SHARED_DIR}/customer-project-id"
  log "Recovered customer project ID: ${project_id}"
}

MAX_APPLY_ATTEMPTS=5
apply_attempt=1
apply_wait=30

while (( apply_attempt <= MAX_APPLY_ATTEMPTS )); do
  log "APPLY ATTEMPT: ${apply_attempt}/${MAX_APPLY_ATTEMPTS}"

  # Capture terraform output and exit code without triggering errexit
  if apply_output=$(terraform apply -auto-approve -no-color 2>&1); then
    apply_exit=0
  else
    apply_exit=$?
  fi
  echo "${apply_output}" | tee -a "${LOG}"

  if [[ ${apply_exit} -eq 0 ]]; then
    log "Terraform apply succeeded on attempt ${apply_attempt}"
    break
  fi

  # Fail fast on errors that retrying cannot fix
  non_transient=$(echo "${apply_output}" | grep -iE "${NON_TRANSIENT_ERRORS}" || true)
  if [[ -n "${non_transient}" ]]; then
    log "ERROR: Non-transient failure on attempt ${apply_attempt}, aborting retries"
    log "Error details:"
    log "${non_transient}"
    log "Check TFC workspace: https://app.terraform.io/app/${TFC_ORG}/workspaces/${WORKSPACE_NAME}"
    recover_partial_folder_id || true
    recover_partial_customer_project_id || true
    exit 1
  fi

  # Handle Firestore provider bug: import orphaned databases before retry
  if import_orphaned_firestore "${apply_output}"; then
    log "Firestore import succeeded — retrying apply immediately"
    apply_wait=10  # Short wait after import
  fi

  if (( apply_attempt < MAX_APPLY_ATTEMPTS )); then
    log "Transient failure — waiting ${apply_wait}s before retry..."
    log "This is common due to GCP eventual consistency (IAM propagation, API enablement)"
    sleep ${apply_wait}
    apply_wait=$((apply_wait + 30))
    ((apply_attempt++))
  else
    log "ERROR: Terraform apply failed after ${MAX_APPLY_ATTEMPTS} attempts"
    log "Check TFC workspace: https://app.terraform.io/app/${TFC_ORG}/workspaces/${WORKSPACE_NAME}"
    recover_partial_folder_id || true
    recover_partial_customer_project_id || true
    exit 1
  fi
done

log "Infrastructure provisioned successfully"

# --- Extract Outputs ---

log "Extracting terraform outputs..."

# Extract outputs from terraform
# NOTE: Confirmed via TFC documentation that terraform output -json works with
# CLI-driven remote execution and sensitive=true outputs are accessible via CLI.
# The output structure matches the template's output blocks.
terraform output -json > /tmp/tf-outputs.json

# Validate output file is valid JSON
if ! jq empty /tmp/tf-outputs.json 2>/dev/null; then
  log "ERROR: terraform output produced invalid JSON"
  head -20 /tmp/tf-outputs.json | tee -a "${LOG}"
  exit 1
fi

# Write individual outputs to SHARED_DIR for downstream steps
jq -r '.region.value.project_id // empty' /tmp/tf-outputs.json > "${SHARED_DIR}/region-project-id"
jq -r '.region.value.cluster_name // empty' /tmp/tf-outputs.json > "${SHARED_DIR}/region-cluster-name"
jq -r '.region.value.folder_id // empty' /tmp/tf-outputs.json > "${SHARED_DIR}/region-folder-id"
jq -r '.management_cluster.value.project_id // empty' /tmp/tf-outputs.json > "${SHARED_DIR}/mc-project-id"
jq -r '.management_cluster.value.cluster_name // empty' /tmp/tf-outputs.json > "${SHARED_DIR}/mc-cluster-name"
jq -r '.management_cluster.value.cluster_endpoint // empty' /tmp/tf-outputs.json > "${SHARED_DIR}/mc-cluster-endpoint"

# HC lifecycle test outputs (explicit top-level outputs from e2e template)
jq -r '.customer_project_id.value // .customer_project.value.project_id // empty' /tmp/tf-outputs.json > "${SHARED_DIR}/customer-project-id"
jq -r '.oidc_endpoint.value // .region.value.oidc_cdn_issuer_url // empty' /tmp/tf-outputs.json > "${SHARED_DIR}/oidc-endpoint"
jq -r '.service.value.project_id // empty' /tmp/tf-outputs.json > "${SHARED_DIR}/service-project-id"

# Construct platform-api endpoint from terraform outputs
# Hostname pattern: platform-api-{region}-{infra_id}.platform-ci.gcp-hcp.devshift.net
INFRA_ID=$(jq -r '.region.value.infra_id // empty' /tmp/tf-outputs.json)
if [[ -n "${INFRA_ID}" ]]; then
  echo "https://platform-api-${REGION}-${INFRA_ID}.platform-ci.gcp-hcp.devshift.net" > "${SHARED_DIR}/api-endpoint"
fi

# Validate critical outputs were written (early writes + terraform outputs)
for output_file in region region-project-id region-cluster-name region-folder-id mc-project-id mc-cluster-name mc-cluster-endpoint customer-project-id api-endpoint oidc-endpoint workspace-name run-id; do
  if [[ ! -s "${SHARED_DIR}/${output_file}" ]]; then
    log "ERROR: Output file ${output_file} is empty or missing"
    exit 1
  fi
done

log ""
log "=== Provision Complete ==="
log "  Region Project:   $(<${SHARED_DIR}/region-project-id)"
log "  Region Folder:    $(<${SHARED_DIR}/region-folder-id)"
log "  MC Project:       $(<${SHARED_DIR}/mc-project-id)"
log "  MC Cluster:       $(<${SHARED_DIR}/mc-cluster-name)"
log "  TFC Workspace:    ${WORKSPACE_NAME}"
log "  Run ID:           ${RUN_ID}"
log "  Customer Project: $(<${SHARED_DIR}/customer-project-id)"
if [[ -s "${SHARED_DIR}/oidc-endpoint" ]]; then
  log "  OIDC Endpoint:    $(<${SHARED_DIR}/oidc-endpoint)"
fi
if [[ -s "${SHARED_DIR}/api-endpoint" ]]; then
  log "  API Endpoint:     $(<${SHARED_DIR}/api-endpoint)"
fi
if [[ -s "${SHARED_DIR}/service-project-id" ]]; then
  log "  Service Project:  $(<${SHARED_DIR}/service-project-id)"
fi
log ""
log "Outputs written to SHARED_DIR for downstream steps"
log "TFC workspace URL: https://app.terraform.io/app/${TFC_ORG}/workspaces/${WORKSPACE_NAME}"
