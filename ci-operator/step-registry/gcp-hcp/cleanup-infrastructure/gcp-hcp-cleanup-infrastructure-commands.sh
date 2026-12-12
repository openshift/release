#!/usr/bin/env bash
set -euo pipefail

LOG="${ARTIFACT_DIR}/cleanup.log"
log() { echo "$(date -u '+%Y-%m-%d %H:%M:%S UTC') | $*" | tee -a "${LOG}"; }
CLEANUP_FAILED=0
GAR_TFC_RUN_PENDING=false

# Validate required dependencies
for cmd in jq gcloud curl; do
  if ! command -v "${cmd}" &>/dev/null; then
    echo "ERROR: ${cmd} not found in container" >&2
    exit 1
  fi
done

# Use oc as kubectl — upi-installer image has oc but not kubectl
if command -v kubectl &>/dev/null; then
  KUBECTL=kubectl
elif command -v oc &>/dev/null; then
  KUBECTL=oc
else
  echo "ERROR: neither kubectl nor oc found in container" >&2
  exit 1
fi

log "=== GCP HCP Infrastructure Cleanup ==="
log "This script performs comprehensive cleanup modeled after the Tekton cleanup task:"
log "1. Stop ArgoCD (prevents resource recreation)"
log "2. Delete Gateway API resources (triggers NEG cleanup)"
log "3. Force-delete NEGs"
log "4. Delete DNS records"
log "5. Delete GCP projects (bypasses terraform destroy for reliability)"
log "6. Clear TFC workspace state"
log ""

# Authenticate with WIF
if [[ ! -f "${SHARED_DIR}/wif-cred.json" ]]; then
  log "ERROR: WIF credential not found"
  exit 1
fi
gcloud auth login --cred-file="${SHARED_DIR}/wif-cred.json" --quiet

# Read infrastructure info from SHARED_DIR
if [[ ! -f "${SHARED_DIR}/region-project-id" ]]; then
  log "No region-project-id in SHARED_DIR — provision didn't complete, nothing to clean up"
  exit 0
fi

REGION_PROJECT=$(<"${SHARED_DIR}/region-project-id")
REGION_CLUSTER=$(<"${SHARED_DIR}/region-cluster-name")
REGION_FOLDER_ID=$(cat "${SHARED_DIR}/region-folder-id" 2>/dev/null || echo "")
MC_PROJECT=$(<"${SHARED_DIR}/mc-project-id")
MC_CLUSTER=$(<"${SHARED_DIR}/mc-cluster-name")
SERVICE_PROJECT=$(cat "${SHARED_DIR}/service-project-id" 2>/dev/null || echo "")
CUSTOMER_PROJECT=$(cat "${SHARED_DIR}/customer-project-id" 2>/dev/null || echo "")
REGION=${GCP_REGION:-northamerica-northeast2}

# Get project numbers
REGION_PROJECT_NUMBER=$(gcloud projects describe "${REGION_PROJECT}" --format='value(projectNumber)' 2>/dev/null || echo "")
MC_PROJECT_NUMBER=$(gcloud projects describe "${MC_PROJECT}" --format='value(projectNumber)' 2>/dev/null || echo "")

# A failed terraform apply never writes customer-project-id: the customer
# project ID carries a random uniqueness suffix and is only knowable from the
# outputs of a successful apply. Discover the project by the run-scoped labels
# the e2e template sets at project creation so it does not leak.
discover_customer_project() {
  local project_id="" job_label

  # prow-job-id is a run-unique UUID. Match on it rather than prow-job-name
  # (truncated to 63 chars by e2e-render.sh's sanitize_label) or
  # prow-pr-number (shared by every run of the same pull request).
  job_label="$(printf '%s' "${PROW_JOB_ID:-${BUILD_ID:-}}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-' | cut -c1-63)"
  if [[ -n "${job_label}" ]]; then
    project_id=$(gcloud projects list \
      --filter="labels.prow-job-id=${job_label} AND lifecycleState=ACTIVE" \
      --format="value(projectId)" 2>/dev/null | head -n1 || true)
  fi

  # Fall back to the per-run folder: it only ever contains this run's projects.
  if [[ -z "${project_id}" && -n "${REGION_FOLDER_ID}" ]]; then
    project_id=$(gcloud projects list \
      --filter="parent.id=${REGION_FOLDER_ID} AND labels.infra-type=customer-project AND lifecycleState=ACTIVE" \
      --format="value(projectId)" 2>/dev/null | head -n1 || true)
  fi

  printf '%s' "${project_id}"
}

if [[ -z "${CUSTOMER_PROJECT}" ]]; then
  CUSTOMER_PROJECT="$(discover_customer_project)"
  if [[ -n "${CUSTOMER_PROJECT}" ]]; then
    log "Recovered customer project by label lookup: ${CUSTOMER_PROJECT}"
  else
    log "WARNING: No customer project ID in SHARED_DIR and label lookup found none"
    log "If the run created one, the folder cleanup below will catch it as a leftover"
  fi
fi

log "Infrastructure to clean up:"
log "  Region:   ${REGION_PROJECT} (#${REGION_PROJECT_NUMBER}) / ${REGION_CLUSTER}"
if [[ -n "${REGION_FOLDER_ID}" ]]; then
  log "  Folder:   ${REGION_FOLDER_ID}"
fi
log "  MC:       ${MC_PROJECT} (#${MC_PROJECT_NUMBER}) / ${MC_CLUSTER}"
if [[ -n "${SERVICE_PROJECT}" ]]; then
  log "  Service:  ${SERVICE_PROJECT}"
fi
if [[ -n "${CUSTOMER_PROJECT}" ]]; then
  log "  Customer: ${CUSTOMER_PROJECT}"
fi
log "  Region:   ${REGION}"
log ""

tfc_gar_request() {
  local token=$1 path=$2
  shift 2
  curl -fsS --max-time 20 \
    --header "Authorization: Bearer ${token}" \
    --header "Content-Type: application/vnd.api+json" \
    "$@" "https://app.terraform.io/api/v2/${path}"
}

# Poll for a saved plan or terminal run status. In the stop phase, request
# discard or cancel when available, but wait for a terminal status either way.
wait_for_gar_run() {
  local token=$1 run_id=$2 phase=$3 run status action requested_action=""
  local timeout=300
  if [[ "${phase}" == "stop" ]]; then
    timeout=60
  fi
  local deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    run=$(tfc_gar_request "${token}" "runs/${run_id}") || return 1
    status=$(jq -er '.data.attributes.status' <<<"${run}") || return 1
    case "${phase}:${status}" in
      plan:planned_and_saved|*:planned_and_finished|*:applied|*:errored|*:canceled|*:force_canceled|*:discarded|*:policy_soft_failed)
        printf '%s\n' "${run}"
        return 0
        ;;
    esac
    if [[ "${phase}" == "stop" ]]; then
      action=$(jq -r '.data.attributes.actions |
        if ."is-discardable" == true then "discard"
        elif ."is-cancelable" == true then "cancel"
        else empty end' <<<"${run}") || return 1
      if [[ -n "${action}" && "${action}" != "${requested_action}" ]]; then
        log "  Requesting ${action} for HCP Terraform run ${run_id} (${status})" >&2
        requested_action=${action}
        tfc_gar_request "${token}" "runs/${run_id}/actions/${action}" --request POST >/dev/null || true
      fi
    fi
    sleep 5
  done
  return 1
}

validate_gar_destroy_plan() {
  local target=$1 secret=$2 member=$3
  local rejections reason
  # Plan JSON can include sensitive values, including in resource addresses.
  # Emit only fixed rejection messages and resource type names, not jq errors.
  if ! rejections=$(jq -rs --arg target "${target}" --arg secret "${secret}" --arg member "${member}" \
    --arg project "${REGION_PROJECT}" --arg project_number "${REGION_PROJECT_NUMBER}" \
    --arg region "${REGION}" '
      def require($ok; $reason): if $ok then empty else $reason end;
      def secret_matches:
        . == $secret or . == "projects/362564225263/secrets/default-openshift-gar-quay-secret";
      def grant_rejections:
        require((.secret_id | secret_matches); "target IAM secret does not match"),
        require(.member == $member; "target IAM member does not match"),
        require(.role == "roles/secretmanager.secretAccessor"; "target IAM role does not match"),
        require((.condition // []) == []; "target IAM grant is conditional");
      def managed_delete: .mode == "managed" and .change.actions == ["delete"];
      def in_run_region: .project == $project and .location == $region;
      def allowed_delete:
        managed_delete and (
          if .address == $target then
            .change.before | isempty(grant_rejections)
          elif .address == "module.region.module.gar_quay_cache[0].time_sleep.upstream_iam" then
            .change.before.triggers | (.secret_id | secret_matches) and .member == $member
          elif .address == "module.region.module.gar_quay_cache[0].google_artifact_registry_repository.cache" then
            .change.before | in_run_region and .repository_id == "gcp-hcp-quay"
          elif .address == "module.region.module.gar_quay_cache[0].google_artifact_registry_rule.deny_downloads" then
            .change.before | in_run_region and .repository_id == "gcp-hcp-quay" and .rule_id == "deny-downloads"
          elif .address == "module.region.google_artifact_registry_repository_iam_member.config_connector_quay_policy_manager[0]" then
            .change.before | in_run_region and
              .repository == "projects/\($project)/locations/\($region)/repositories/gcp-hcp-quay"
          elif .address == "module.region.google_secret_manager_secret_version.argocd_cluster" then
            .change.before.secret | . == "projects/\($project)/secrets/argocd-cluster" or
              . == "projects/\($project_number)/secrets/argocd-cluster"
          else false end
        );
      def allowed_change:
        .change.actions == ["no-op"] or (.mode == "data" and .change.actions == ["read"]) or allowed_delete;
      def resource_type:
        .type | if type == "string" and test("^[a-z][a-z0-9_]{0,127}$") then . else "unknown" end;
      def change_rejections:
        if .address == $target and managed_delete then
          .change.before | grant_rejections
        elif managed_delete then
          "delete is not allowed or does not match the expected dependency (\(resource_type))"
        else
          "unexpected resource action (\(resource_type))"
        end;
      if length != 1 or (.[0] | type) != "object" then
        "expected one JSON plan object"
      else
        .[0] | [
          require(.errored != true; "Terraform marked the plan as errored"),
          require((.action_invocations // []) == []; "plan contains Terraform action invocations"),
          if (.resource_changes | type) == "array" then
            .resource_changes |
              require(any(.[]; .address == $target and managed_delete); "plan is missing the target IAM grant deletion"),
              (.[] | select(allowed_change | not) | change_rejections)
          else
            "plan is missing a resource_changes array"
          end
        ] | unique[]
      end
    ' 2>/dev/null); then
    log "  WARNING: GAR destroy plan contains invalid JSON or unexpected fields"
    return 1
  fi
  if [[ -n "${rejections}" ]]; then
    while IFS= read -r reason; do
      log "  WARNING: GAR destroy plan rejected: ${reason}"
    done <<< "${rejections}"
    return 1
  fi
}

queue_gar_destroy_plan() {
  local token=$1 workspace_name=$2 target=$3
  local workspace_id state_run config_version payload

  workspace_id=$(tfc_gar_request "${token}" "organizations/${TFC_ORGANIZATION:-hp-platform-engineering}/workspaces/${workspace_name}" |
    jq -er 'select(.data.attributes."execution-mode" == "remote") | .data.id | select(test("^ws-[a-zA-Z0-9]+$"))') || return 1
  # Reuse the configuration that produced this workspace's state, not a new checkout.
  state_run=$(tfc_gar_request "${token}" "workspaces/${workspace_id}/current-state-version" |
    jq -er '.data.relationships.run.data.id | select(test("^run-[a-zA-Z0-9]+$"))') || return 1
  config_version=$(tfc_gar_request "${token}" "runs/${state_run}" |
    jq -er '.data.relationships."configuration-version".data.id | select(test("^cv-[a-zA-Z0-9]+$"))') || return 1
  payload=$(jq -cn --arg workspace "${workspace_id}" --arg config "${config_version}" --arg target "${target}" '
    {data: {type: "runs",
      attributes: {message: "Remove run-owned GAR Quay secret grant", "is-destroy": true, "target-addrs": [$target],
        "save-plan": true, "auto-apply": false},
      relationships: {workspace: {data: {type: "workspaces", id: $workspace}},
        "configuration-version": {data: {type: "configuration-versions", id: $config}}}}}
  ') || return 1
  tfc_gar_request "${token}" "runs" --data "${payload}" |
    jq -er '.data.id | select(test("^run-[a-zA-Z0-9]+$"))'
}

complete_gar_destroy_run() {
  local token=$1 destroy_run=$2 target=$3 secret=$4 member=$5
  local run status plan
  run=$(wait_for_gar_run "${token}" "${destroy_run}" plan) || return 1
  status=$(jq -er '.data.attributes.status' <<<"${run}") || return 1
  if [[ "${status}" != "planned_and_saved" ]]; then
    GAR_TFC_RUN_PENDING=false
    if [[ "${status}" == "planned_and_finished" ]] &&
      jq -e '.data.attributes."has-changes" == false' <<<"${run}" >/dev/null; then
      log "  No tracked GAR resources to destroy"
      return 0
    fi
    return 1
  fi

  if ! plan=$(tfc_gar_request "${token}" "runs/${destroy_run}/plan/json-output" --location --proto-redir '=https'); then
    log "  WARNING: Could not download the GAR destroy plan for ${destroy_run}; not applying"
    return 1
  fi
  if ! validate_gar_destroy_plan "${target}" "${secret}" "${member}" <<< "${plan}"; then
    log "  WARNING: GAR destroy plan for ${destroy_run} did not pass validation; not applying"
    return 1
  fi

  tfc_gar_request "${token}" "runs/${destroy_run}/actions/apply" --request POST >/dev/null || return 1
  run=$(wait_for_gar_run "${token}" "${destroy_run}" apply) || return 1
  GAR_TFC_RUN_PENDING=false
  jq -e '.data.attributes.status == "applied"' <<<"${run}" >/dev/null || return 1
  log "  HCP Terraform applied the destroy plan for ${member}"
}

cleanup_gar_secret_binding() {
  log "--- Deleting shared Quay secret binding through HCP Terraform ---"

  local run_id member workspace_name token destroy_run
  local target='module.region.module.gar_quay_cache[0].google_secret_manager_secret_iam_member.upstream_token'
  local secret='projects/gcp-hcp-int-global/secrets/default-openshift-gar-quay-secret'
  if [[ ! "${BUILD_ID:-}" =~ ^[0-9]{16,19}$ ||
    ! "${REGION_PROJECT_NUMBER}" =~ ^[1-9][0-9]*$ ||
    ! -s "${SHARED_DIR}/workspace-name" || ! -r "${TF_CLI_CONFIG_FILE}" ]]; then
    return 1
  fi
  run_id="b$(printf '%s' "${BUILD_ID}" | sha256sum | cut -c1-7)" || return 1
  workspace_name=$(<"${SHARED_DIR}/workspace-name")
  [[ "${workspace_name}" == "platform-e2e-${run_id}" &&
    "${REGION_PROJECT}" =~ ^e2e-reg-[a-z0-9-]+-${run_id}$ ]] || return 1
  member="serviceAccount:service-${REGION_PROJECT_NUMBER}@gcp-sa-artifactregistry.iam.gserviceaccount.com"
  log "  Workspace: ${workspace_name}; Secret Accessor member: ${member} on ${secret}"

  token=$(jq -er '.credentials["app.terraform.io"].token | strings | select(length > 0)' "${TF_CLI_CONFIG_FILE}") || return 1
  destroy_run=$(queue_gar_destroy_plan "${token}" "${workspace_name}" "${target}") || return 1
  # Never clear state or force-unlock while this run may still be active.
  GAR_TFC_RUN_PENDING=true
  log "  Reviewing saved destroy plan for HCP Terraform run ${destroy_run}"
  if complete_gar_destroy_run "${token}" "${destroy_run}" "${target}" "${secret}" "${member}"; then
    return 0
  fi
  if [[ "${GAR_TFC_RUN_PENDING}" == "true" ]] &&
    wait_for_gar_run "${token}" "${destroy_run}" stop >/dev/null; then
    GAR_TFC_RUN_PENDING=false
  fi
  return 1
}

# Helper: build kubeconfig with fresh access token using Connect Gateway
build_kubeconfig() {
  local project_number=$1
  local cluster_name=$2
  local output_path=$3

  local endpoint="${REGION}-connectgateway.googleapis.com/v1/projects/${project_number}/locations/${REGION}/gkeMemberships/${cluster_name}"
  local token
  token=$(gcloud auth print-access-token)

  (
    umask 077
    cat > "${output_path}" <<EOF
apiVersion: v1
kind: Config
clusters:
- cluster:
    server: https://${endpoint}
  name: cluster
contexts:
- context:
    cluster: cluster
    user: user
  name: ctx
current-context: ctx
users:
- name: user
  user:
    token: ${token}
EOF
  )
  chmod 600 "${output_path}"
}

# Helper: kubectl/oc wrapper
kc() {
  local kubeconfig=$1
  shift
  "${KUBECTL}" --kubeconfig="${kubeconfig}" "$@"
}

# ========================================================================
# Phase 1: Stop ArgoCD on both clusters
# ========================================================================
stop_argocd() {
  local kubeconfig=$1
  local label=$2

  log "--- [${label}] Stopping ArgoCD ---"

  if ! kc "${kubeconfig}" get namespace argocd &>/dev/null; then
    log "  ArgoCD namespace not found, skipping"
    return 0
  fi

  # Scale down ArgoCD deployments
  kc "${kubeconfig}" -n argocd scale deployment --all --replicas=0 2>/dev/null || true
  kc "${kubeconfig}" -n argocd scale statefulset --all --replicas=0 2>/dev/null || true

  # Delete Applications and ApplicationSets
  kc "${kubeconfig}" -n argocd delete applicationset --all --wait=false --timeout=30s 2>/dev/null || true
  kc "${kubeconfig}" -n argocd delete application --all --wait=false --timeout=30s 2>/dev/null || true

  log "  ArgoCD stopped"
}

# ========================================================================
# Phase 2: Delete Gateway API resources
# ========================================================================
delete_gateway_resources() {
  local kubeconfig=$1
  local label=$2

  log "--- [${label}] Deleting Gateway API resources ---"

  for kind in gcpbackendpolicy healthcheckpolicy httproute gateway; do
    local count
    count=$(kc "${kubeconfig}" get "${kind}" --all-namespaces --no-headers 2>/dev/null | wc -l || echo "0")
    count=$((count + 0))
    if [[ ${count} -gt 0 ]]; then
      log "  Deleting ${count} ${kind} resource(s)"
      kc "${kubeconfig}" delete "${kind}" --all --all-namespaces --wait=false --timeout=30s 2>/dev/null || true
    fi
  done

  # Remove finalizers from stuck Gateway resources
  log "  Removing finalizers from Gateway resources"
  local gateways_json
  if gateways_json=$(kc "${kubeconfig}" get gateway --all-namespaces -o json 2>/dev/null); then
    echo "${gateways_json}" | jq -r '.items[] | select(.metadata.finalizers != null) | "\(.metadata.namespace) \(.metadata.name)"' 2>/dev/null | \
      while read -r ns name; do
        [[ -z "${ns}" || -z "${name}" ]] && continue
        log "    Patching gateway ${ns}/${name}"
        kc "${kubeconfig}" patch gateway "${name}" -n "${ns}" \
          --type=json -p='[{"op": "remove", "path": "/metadata/finalizers"}]' 2>/dev/null || true
      done
  else
    log "  WARNING: Could not get Gateway resources (may not exist or cluster unreachable)"
  fi
}

# ========================================================================
# Phase 3: Force-delete NEGs
# ========================================================================
delete_negs() {
  local project=$1
  local label=$2

  log "--- [${label}] Force-deleting NEGs in ${project} ---"

  # Zonal NEGs
  local zones
  zones=$(gcloud compute zones list --filter="region:${REGION}" --format="value(name)" 2>/dev/null || echo "")

  for zone in ${zones}; do
    local negs
    negs=$(gcloud compute network-endpoint-groups list \
      --project="${project}" \
      --zones="${zone}" \
      --format="value(name)" 2>/dev/null || echo "")

    if [[ -n "${negs}" ]]; then
      echo "${negs}" | while read -r neg_name; do
        [[ -z "${neg_name}" ]] && continue
        log "  Deleting zonal NEG: ${neg_name} (zone: ${zone})"
        gcloud compute network-endpoint-groups delete "${neg_name}" \
          --project="${project}" \
          --zone="${zone}" \
          --quiet 2>/dev/null || true
      done
    fi
  done

  # Regional NEGs
  local regional_negs
  regional_negs=$(gcloud compute network-endpoint-groups list \
    --project="${project}" \
    --regions="${REGION}" \
    --format="value(name)" 2>/dev/null || echo "")

  if [[ -n "${regional_negs}" ]]; then
    echo "${regional_negs}" | while read -r neg_name; do
      [[ -z "${neg_name}" ]] && continue
      log "  Deleting regional NEG: ${neg_name}"
      gcloud compute network-endpoint-groups delete "${neg_name}" \
        --project="${project}" \
        --region="${REGION}" \
        --quiet 2>/dev/null || true
    done
  fi
}

# ========================================================================
# Phase 4: Delete DNS records from regional zones
# ========================================================================
delete_dns_records() {
  local project=$1
  local label=$2

  log "--- [${label}] Cleaning DNS records in ${project} ---"

  local zones
  zones=$(gcloud dns managed-zones list --project="${project}" --format="value(name)" 2>/dev/null || echo "")

  if [[ -z "${zones}" ]]; then
    log "  No DNS zones found"
    return 0
  fi

  while IFS= read -r zone; do
    [[ -z "${zone}" ]] && continue
    # Skip GKE Cloud DNS Scope zones (internal cluster DNS) — deleted with the cluster
    if [[ "${zone}" == gke-* ]]; then
      log "  Skipping GKE internal zone: ${zone}"
      continue
    fi
    log "  Zone: ${zone}"

    local records
    records=$(gcloud dns record-sets list \
      --project="${project}" \
      --zone="${zone}" \
      --format="csv[no-heading](name,type)" 2>/dev/null || echo "")

    while IFS=',' read -r name type; do
      [[ -z "${name}" || -z "${type}" ]] && continue
      [[ "${type}" == "SOA" || "${type}" == "NS" ]] && continue
      log "    Deleting ${type} record: ${name}"
      gcloud dns record-sets delete "${name}" \
        --zone="${zone}" --project="${project}" --type="${type}" \
        --quiet 2>/dev/null || true
    done <<< "${records}"
  done <<< "${zones}"
}

# ========================================================================
# Phase 5: Force-delete GCP projects
# ========================================================================
delete_project() {
  local project=$1
  local label=$2

  log "--- [${label}] Force-deleting project: ${project} ---"

  local output
  local exit_code
  if output=$(gcloud projects delete "${project}" --quiet 2>&1); then
    exit_code=0
  else
    exit_code=$?
  fi
  
  echo "${output}" | tee -a "${LOG}"
  
  if [[ ${exit_code} -eq 0 ]]; then
    log "  Project ${project} deletion initiated"
    return 0
  else
    log "  ERROR: Failed to delete project ${project} (exit code: ${exit_code})"
    return 1
  fi
}

# ========================================================================
# Phase 5b: Delete the per-run E2E folder
# ========================================================================
delete_folder() {
  local folder_id=$1
  local label=$2
  local attempt
  local output

  if [[ -z "${folder_id}" ]]; then
    log "  ERROR: No folder ID available for ${label} cleanup"
    return 1
  fi

  log "--- [${label}] Deleting folder: ${folder_id} ---"
  for attempt in 1 2 3; do
    if output=$(gcloud resource-manager folders delete "${folder_id}" --quiet 2>&1); then
      echo "${output}" | tee -a "${LOG}"
      log "  Folder ${folder_id} deletion initiated"
      return 0
    fi

    echo "${output}" | tee -a "${LOG}"
    if [[ ${attempt} -lt 3 ]]; then
      log "  Folder deletion failed; waiting for project deletion to propagate (attempt ${attempt}/3)"
      sleep 5
    fi
  done

  log "  ERROR: Failed to delete folder ${folder_id} after 3 attempts"
  return 1
}

# Sweep projects still ACTIVE inside the per-run folder. A failed apply can
# leave projects whose IDs never reached SHARED_DIR (the customer project is
# the known case: its ID is only knowable from a successful apply's outputs).
# A single leftover keeps the folder undeletable
# (FOLDER_TO_DELETE_NON_EMPTY_VIOLATION) and leaks the folder and the TFC
# workspace with it. Projects deleted earlier in this run are skipped: their
# deletion may not have propagated to the listing yet.
delete_leftover_folder_projects() {
  local folder_id=$1
  local children leftover

  if [[ -z "${folder_id}" ]]; then
    return 0
  fi

  if ! children=$(gcloud projects list \
      --filter="parent.id=${folder_id} AND lifecycleState=ACTIVE" \
      --format="value(projectId)" 2>/dev/null); then
    log "  ERROR: Failed to enumerate children of folder ${folder_id}"
    return 1
  fi

  while IFS= read -r leftover; do
    [[ -z "${leftover}" ]] && continue
    case "${leftover}" in
      "${MC_PROJECT}"|"${REGION_PROJECT}"|"${SERVICE_PROJECT}"|"${CUSTOMER_PROJECT}")
        continue
        ;;
    esac
    if [[ "${leftover}" == e2e-* ]]; then
      delete_project "${leftover}" "Leftover" || return 1
    else
      log "  ERROR: Unexpected non-e2e project in run folder: ${leftover}"
      return 1
    fi
  done <<<"${children}"
  return 0
}

# ========================================================================
# Phase 6: Clear TFC workspace state
# ========================================================================
clear_tfc_workspace() {
  log "--- Clearing TFC workspace state ---"

  # Read workspace info from SHARED_DIR
  if [[ ! -f "${SHARED_DIR}/workspace-name" ]]; then
    log "  WARNING: No workspace-name in SHARED_DIR, skipping TFC cleanup"
    return 0
  fi

  local workspace_name
  workspace_name=$(<"${SHARED_DIR}/workspace-name")

  if [[ ! -r "${TF_CLI_CONFIG_FILE}" ]]; then
    log "  WARNING: HCP Terraform credentials not found, skipping TFC cleanup"
    return 0
  fi

  local tfc_token
  if ! tfc_token=$(jq -er '.credentials["app.terraform.io"].token | strings | select(length > 0)' "${TF_CLI_CONFIG_FILE}" 2>/dev/null); then
    log "  WARNING: HCP Terraform credentials are invalid, skipping TFC cleanup"
    return 0
  fi
  local tfc_org="${TFC_ORGANIZATION:-hp-platform-engineering}"

  log "  Workspace: ${workspace_name}"

  # Get workspace ID
  local workspace_id
  workspace_id=$(curl -sS \
    --max-time 30 \
    --connect-timeout 10 \
    --header "Authorization: Bearer ${tfc_token}" \
    --header "Content-Type: application/vnd.api+json" \
    "https://app.terraform.io/api/v2/organizations/${tfc_org}/workspaces/${workspace_name}" 2>/dev/null | \
    jq -r '.data.id // empty' 2>/dev/null || echo "")

  if [[ -z "${workspace_id}" ]]; then
    log "  WARNING: Could not find workspace ID, may already be deleted"
    return 0
  fi

  # Use terraform CLI to clear state, then safe-delete the workspace.
  # The GCP projects are already deleted, so the state is stale.
  # Install terraform, point it at the TFC workspace via cloud backend,
  # and run 'terraform state rm' at the module level for speed (~3s for 400+ resources).

  # Install terraform (same version as .tool-versions)
  # Read terraform version from the TFC workspace to avoid version mismatch
  # errors. The workspace was created by tf-provision with whatever version
  # .tool-versions specifies — the cleanup must use the same version.
  local tf_version
  tf_version=$(curl -sS --max-time 10 \
    --header "Authorization: Bearer ${tfc_token}" \
    "https://app.terraform.io/api/v2/organizations/${tfc_org}/workspaces/${workspace_name}" 2>/dev/null | \
    jq -r '.data.attributes["terraform-version"] // empty' 2>/dev/null || echo "")
  if [[ -z "${tf_version}" ]]; then
    tf_version="1.16.0"
    log "  WARNING: Could not read workspace terraform version, using ${tf_version}"
  fi
  log "  Installing terraform ${tf_version}..."
  if ! curl -fsSL --max-time 120 \
    "https://releases.hashicorp.com/terraform/${tf_version}/terraform_${tf_version}_linux_amd64.zip" \
    -o /tmp/terraform.zip; then
    log "  ERROR: Failed to download terraform; TFC cleanup is incomplete"
    CLEANUP_FAILED=1
    return 0
  fi
  if command -v unzip &>/dev/null; then
    unzip -o -q /tmp/terraform.zip -d /tmp
  else
    python3 -c "import zipfile; zipfile.ZipFile('/tmp/terraform.zip').extractall('/tmp')"
  fi
  chmod +x /tmp/terraform

  # Create minimal terraform config with cloud backend
  local tf_dir="/tmp/tfc-cleanup"
  mkdir -p "${tf_dir}"
  cat > "${tf_dir}/main.tf" <<TFEOF
terraform {
  cloud {
    organization = "${tfc_org}"
    workspaces {
      name = "${workspace_name}"
    }
  }
}
TFEOF

  export TF_INPUT=false
  export TF_IN_AUTOMATION=true

  log "  Initializing terraform against workspace ${workspace_name}..."
  if ! /tmp/terraform -chdir="${tf_dir}" init -no-color 2>&1 | tee -a "${LOG}"; then
    log "  ERROR: terraform init failed; TFC cleanup is incomplete"
    CLEANUP_FAILED=1
    return 0
  fi

  # Force-unlock if the workspace is locked from a previous run
  local lock_id
  lock_id=$(/tmp/terraform -chdir="${tf_dir}" state list -no-color 2>&1 | \
    grep -oP 'lock ID: "\K[^"]+' || echo "")
  if [[ -n "${lock_id}" ]]; then
    log "  Workspace locked (${lock_id}), force-unlocking..."
    /tmp/terraform -chdir="${tf_dir}" force-unlock -force "${lock_id}" -no-color 2>&1 | tee -a "${LOG}" || true
  fi

  # Remove all resources from state in one bulk operation.
  # E2E state has 3 top-level modules plus data sources. Removing at
  # module level clears child resources, then we remove any remaining
  # top-level resources (data sources).
  log "  Clearing all resources from state..."
  local state_resources
  if ! state_resources=$(/tmp/terraform -chdir="${tf_dir}" state list -no-color 2>>"${LOG}"); then
    log "  ERROR: Could not read TFC state; refusing force-delete"
    CLEANUP_FAILED=1
    return 0
  fi
  local resource_count
  resource_count=0
  if [[ -n "${state_resources}" ]]; then
    resource_count=$(printf '%s\n' "${state_resources}" | wc -l | tr -d ' ')
  fi
  local state_rm_succeeded=true

  if [[ ${resource_count} -eq 0 ]]; then
    log "  State is already empty"
  else
    log "  Removing ${resource_count} resources..."
    # Remove top-level modules in one bulk operation. This is intentionally
    # the fast path: removing a module address removes all of its children
    # without making one backend request per resource.
    local module_addresses
    module_addresses=$(printf '%s\n' "${state_resources}" | \
      sed -n -E 's/^(module\.[^.]+)\..*/\1/p' | sort -u)
    if [[ -n "${module_addresses}" ]]; then
      log "  Removing modules: ${module_addresses//$'\n'/, }"
      local -a module_address_list
      mapfile -t module_address_list < <(printf '%s\n' "${module_addresses}")
      if ! printf '%s\0' "${module_address_list[@]}" | \
        xargs -0 -r -n 100 /tmp/terraform -chdir="${tf_dir}" state rm -no-color >>"${LOG}" 2>&1; then
        log "  WARNING: module-level state removal was incomplete; sweeping exact addresses"
      fi
    fi

    # The module fast path does not cover top-level resources or data sources,
    # and it may leave unusual indexed addresses behind. Re-read state and
    # remove every remaining address exactly, preserving quoted keys.
    local state_after_modules
    if ! state_after_modules=$(/tmp/terraform -chdir="${tf_dir}" state list -no-color 2>>"${LOG}"); then
      log "  ERROR: Could not read TFC state after module removal"
      state_rm_succeeded=false
      CLEANUP_FAILED=1
    elif [[ -n "${state_after_modules}" ]]; then
      local -a remaining_addresses
      mapfile -t remaining_addresses < <(printf '%s\n' "${state_after_modules}")
      log "  Sweeping ${#remaining_addresses[@]} remaining exact state address(es)..."
      if ! printf '%s\0' "${remaining_addresses[@]}" | \
        xargs -0 -r -n 100 /tmp/terraform -chdir="${tf_dir}" state rm -no-color >>"${LOG}" 2>&1; then
        log "  ERROR: exact state sweep failed; workspace may not be safe-deletable"
        state_rm_succeeded=false
        CLEANUP_FAILED=1
      fi
    fi
  fi

  # The state version created by `terraform state rm` is committed
  # asynchronously by HCP Terraform. Give the backend time to report an empty
  # state before attempting safe-delete. This also catches resources that
  # could not be removed.
  local state_empty=false
  local state_after_rm
  local state_attempt
  for state_attempt in {1..12}; do
    if state_after_rm=$(/tmp/terraform -chdir="${tf_dir}" state list -no-color 2>>"${LOG}"); then
      if [[ -z "${state_after_rm}" ]]; then
        state_empty=true
        break
      fi
      log "  TFC state still contains resources after removal (attempt ${state_attempt}/12)"
    else
      log "  WARNING: Could not verify TFC state after removal (attempt ${state_attempt}/12)"
    fi
    sleep 5
  done

  if [[ "${state_rm_succeeded}" != "true" || "${state_empty}" != "true" ]]; then
    log "  ERROR: TFC state is not empty; refusing force-delete"
    log "  Workspace: https://app.terraform.io/app/${tfc_org}/workspaces/${workspace_name}"
    CLEANUP_FAILED=1
    return 0
  fi

  # Safe-delete may still briefly return 409 while the empty state version
  # propagates through HCP Terraform. Retry with bounded backoff before using
  # the force-delete endpoint as a last resort.
  log "  Deleting workspace..."
  local http_code
  local delete_attempt
  local safe_delete_succeeded=false
  local safe_delete_conflict=false
  for delete_attempt in {1..6}; do
    if http_code=$(curl -sS -o /dev/null -w "%{http_code}" \
      --max-time 30 \
      --connect-timeout 10 \
      --header "Authorization: Bearer ${tfc_token}" \
      --header "Content-Type: application/vnd.api+json" \
      --request POST \
      "https://app.terraform.io/api/v2/workspaces/${workspace_id}/actions/safe-delete" 2>>"${LOG}"); then
      if [[ "${http_code}" == "204" || "${http_code}" == "200" || "${http_code}" == "404" ]]; then
        safe_delete_succeeded=true
        break
      fi
      if [[ "${http_code}" == "409" ]]; then
        safe_delete_conflict=true
        log "  Workspace state is still propagating (safe-delete HTTP 409, attempt ${delete_attempt}/6)"
      else
        safe_delete_conflict=false
        log "  ERROR: Could not safe-delete TFC workspace (HTTP ${http_code})"
        break
      fi
    else
      safe_delete_conflict=false
      log "  ERROR: TFC workspace safe-delete request failed"
      break
    fi
    if [[ ${delete_attempt} -lt 6 ]]; then
      sleep $((5 * (2 ** (delete_attempt - 1))))
    fi
  done

  if [[ "${safe_delete_succeeded}" == "true" ]]; then
    log "  TFC workspace deleted: ${workspace_name}"
    return 0
  fi

  if [[ "${safe_delete_conflict}" != "true" ]]; then
    log "  ERROR: TFC workspace safe-delete did not return a retryable conflict"
    log "  Workspace: https://app.terraform.io/app/${tfc_org}/workspaces/${workspace_name}"
    CLEANUP_FAILED=1
    return 0
  fi

  # We have already deleted the GCP projects and verified that the remote
  # state is empty. Force-delete only in this narrow case; unlike safe-delete,
  # this endpoint requires org-owner/workspace-admin permission and does not
  # destroy managed infrastructure.
  log "  WARNING: safe-delete did not complete; attempting force-delete"
  if http_code=$(curl -sS -o /dev/null -w "%{http_code}" \
    --max-time 30 \
    --connect-timeout 10 \
    --header "Authorization: Bearer ${tfc_token}" \
    --header "Content-Type: application/vnd.api+json" \
    --request DELETE \
    "https://app.terraform.io/api/v2/workspaces/${workspace_id}" 2>>"${LOG}"); then
    if [[ "${http_code}" == "204" || "${http_code}" == "200" || "${http_code}" == "404" ]]; then
      log "  TFC workspace deleted: ${workspace_name}"
      return 0
    fi
    if [[ "${http_code}" == "403" ]]; then
      log "  ERROR: TFC force-delete is not permitted for this token (HTTP 403)"
    else
      log "  ERROR: Could not force-delete TFC workspace (HTTP ${http_code})"
    fi
  else
    log "  ERROR: TFC workspace force-delete request failed"
  fi
  log "  Workspace: https://app.terraform.io/app/${tfc_org}/workspaces/${workspace_name}"
  CLEANUP_FAILED=1
}

# ========================================================================
# Execute cleanup
# ========================================================================

# Build kubeconfigs with fresh tokens. Keep them private and remove them on
# every exit path because they contain live access tokens.
REGION_KC=""
MC_KC=""
cleanup_kubeconfigs() {
  [[ -z "${REGION_KC}" ]] || rm -f "${REGION_KC}"
  [[ -z "${MC_KC}" ]] || rm -f "${MC_KC}"
}
trap cleanup_kubeconfigs EXIT
REGION_KC="$(mktemp "${TMPDIR:-/tmp}/gcp-hcp-region-kubeconfig.XXXXXX")"
MC_KC="$(mktemp "${TMPDIR:-/tmp}/gcp-hcp-mc-kubeconfig.XXXXXX")"

if [[ -n "${REGION_PROJECT_NUMBER}" ]]; then
  build_kubeconfig "${REGION_PROJECT_NUMBER}" "${REGION_CLUSTER}" "${REGION_KC}"
  # MC is registered in region's fleet
  build_kubeconfig "${REGION_PROJECT_NUMBER}" "${MC_CLUSTER}" "${MC_KC}"
fi

# Verify connectivity
log "Verifying cluster connectivity..."
REGION_CONNECTED=false
MC_CONNECTED=false

if [[ -f "${REGION_KC}" ]] && kc "${REGION_KC}" get nodes --request-timeout=10s &>/dev/null; then
  log "  Region cluster: connected"
  REGION_CONNECTED=true
else
  log "  Region cluster: unreachable"
fi

if [[ -f "${MC_KC}" ]] && kc "${MC_KC}" get nodes --request-timeout=10s &>/dev/null; then
  log "  MC cluster: connected"
  MC_CONNECTED=true
else
  log "  MC cluster: unreachable"
fi
log ""

# Phase 1: Stop ArgoCD (MC first, then region)
if [[ "${MC_CONNECTED}" == "true" ]]; then
  stop_argocd "${MC_KC}" "MC" || true
fi
if [[ "${REGION_CONNECTED}" == "true" ]]; then
  stop_argocd "${REGION_KC}" "Region" || true
fi

# Phase 2: Delete Gateway API resources
if [[ "${MC_CONNECTED}" == "true" ]]; then
  delete_gateway_resources "${MC_KC}" "MC" || true
fi
if [[ "${REGION_CONNECTED}" == "true" ]]; then
  delete_gateway_resources "${REGION_KC}" "Region" || true
fi

# Wait for GKE Gateway controller to process deletions
# Note: 120s is a conservative estimate. GKE typically processes Gateway deletions
# within 60s, but we add buffer time to reduce NEG orphan risk. This wait can be
# tuned based on observed cleanup times.
if [[ "${REGION_CONNECTED}" == "true" || "${MC_CONNECTED}" == "true" ]]; then
  log ""
  log "Waiting 120s for GKE to process Gateway/NEG deletions..."
  sleep 120
fi

# Phase 3: Force-delete remaining NEGs
delete_negs "${REGION_PROJECT}" "Region" || true
delete_negs "${MC_PROJECT}" "MC" || true

# Phase 4: Delete DNS records
delete_dns_records "${REGION_PROJECT}" "Region" || true

# Phase 4b: Delete Cloud Endpoints services (blocks project deletion)
if [[ -n "${SERVICE_PROJECT}" ]]; then
  log "--- Deleting Cloud Endpoints service in ${SERVICE_PROJECT} ---"
  gcloud endpoints services delete "hcp-api.endpoints.${SERVICE_PROJECT}.cloud.goog" --project="${SERVICE_PROJECT}" --quiet 2>/dev/null || true
fi

# Use the original Terraform workspace before deleting the project and clearing state.
if ! cleanup_gar_secret_binding; then
  log "WARNING: HCP Terraform did not confirm removal of the run's shared Quay secret binding"
fi

# Phase 5: Force-delete projects (this is the key difference from terraform destroy)
log ""
log "=== Force-deleting GCP projects ==="
log "This bypasses terraform destroy for reliability — project deletion cascades to all resources"
delete_project "${MC_PROJECT}" "MC" || CLEANUP_FAILED=1
delete_project "${REGION_PROJECT}" "Region" || CLEANUP_FAILED=1
if [[ -n "${SERVICE_PROJECT}" ]]; then
  delete_project "${SERVICE_PROJECT}" "Service" || CLEANUP_FAILED=1
fi
if [[ -n "${CUSTOMER_PROJECT}" ]]; then
  delete_project "${CUSTOMER_PROJECT}" "Customer" || CLEANUP_FAILED=1
fi

if ! delete_leftover_folder_projects "${REGION_FOLDER_ID}"; then
  log "ERROR: Leftover sweep of the run folder failed"
  CLEANUP_FAILED=1
fi

folder_cleanup_succeeded=false
if [[ -n "${REGION_FOLDER_ID}" ]]; then
  if delete_folder "${REGION_FOLDER_ID}" "E2E Region"; then
    folder_cleanup_succeeded=true
  else
    CLEANUP_FAILED=1
  fi
else
  log "ERROR: No E2E region folder ID available; retaining TFC workspace and state for auto-destroy"
  CLEANUP_FAILED=1
fi

# Phase 6: Clear TFC workspace state
log ""
if [[ "${GAR_TFC_RUN_PENDING}" == "true" ]]; then
  log "WARNING: Could not confirm the GAR Terraform run ended; leaving workspace state untouched"
elif [[ "${folder_cleanup_succeeded}" == "true" ]]; then
  clear_tfc_workspace || CLEANUP_FAILED=1
else
  log "Skipping TFC workspace cleanup because folder cleanup did not complete"
fi

log ""
if [[ "${CLEANUP_FAILED}" -ne 0 ]]; then
  log "=== Cleanup completed with errors ==="
  log "One or more resources could not be cleaned up; manual cleanup may be required"
  exit 1
fi

log "=== Cleanup complete ==="
log "Projects and the per-run folder are now in PENDING_DELETE state (30-day soft delete)"
if [[ "${GAR_TFC_RUN_PENDING}" != "true" ]]; then
  log "TFC workspace state has been cleared"
fi
