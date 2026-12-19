#!/bin/bash

set -euo pipefail
shopt -s inherit_errexit

LOG="${ARTIFACT_DIR}/leak-sweep.log"
log() { echo "$(date -u '+%Y-%m-%d %H:%M:%S UTC') | $*" | tee -a "${LOG}"; }

# Authenticate with WIF (written by hypershift-gcp-wif-auth in the pre phase)
if [[ ! -f "${SHARED_DIR}/wif-cred.json" ]]; then
  echo "ERROR: WIF credential not found in SHARED_DIR" >&2
  exit 1
fi
gcloud auth login --cred-file="${SHARED_DIR}/wif-cred.json" --quiet

# The platform-ci parent folder hosting every per-run e2e folder. Source of
# truth: platform-ci parent_folder_id in terraform/metadata/environments.yaml
# (openshift-online/gcp-hcp-infra).
PARENT_FOLDER_ID="${E2E_PARENT_FOLDER_ID:?E2E_PARENT_FOLDER_ID must be set}"
STALE_HOURS="${E2E_LEAK_STALE_HOURS:-26}"

# Runs provision and clean up within ~2h, and the TFC workspace auto-destroy
# fires within 24h of a run, so anything older than the cutoff leaked. Both
# timestamps are ISO-8601 UTC, so a lexicographic comparison orders them.
cutoff="$(date -u -d "${STALE_HOURS} hours ago" '+%Y-%m-%dT%H:%M:%S')"
leaks=0

log "=== GCP HCP e2e leak sweep (report-only) ==="
log "Parent folder: ${PARENT_FOLDER_ID}"
log "Stale cutoff:  created before ${cutoff}Z (${STALE_HOURS}h)"

# ACTIVE e2e-* projects anywhere: the prefix belongs to the e2e template, and
# a leaked project outlives its folder. Soft-deleted projects are ignored:
# they stop billing and self-purge within 30 days.
log ""
log "Scanning for ACTIVE e2e-* projects..."
while IFS=$'\t' read -r project_id created; do
  [[ -z "${project_id}" ]] && continue
  if [[ "${created}" < "${cutoff}" ]]; then
    log "LEAK: ACTIVE project ${project_id} (created ${created})"
    leaks=$((leaks + 1))
  fi
done < <(gcloud projects list \
  --filter="id:e2e-* AND lifecycleState=ACTIVE" \
  --format="value(projectId, createTime)" 2>/dev/null)

# Per-run folders are deleted by the cleanup step within the run; the TFC
# auto-destroy never removes them, so any folder past the cutoff leaked.
log ""
log "Scanning for leftover per-run folders under ${PARENT_FOLDER_ID}..."
while IFS=$'\t' read -r folder_id display created; do
  [[ -z "${folder_id}" ]] && continue
  if [[ "${created}" < "${cutoff}" ]]; then
    log "LEAK: leftover folder ${display} (${folder_id}, created ${created})"
    leaks=$((leaks + 1))
  fi
done < <(gcloud resource-manager folders list --folder="${PARENT_FOLDER_ID}" \
  --format="value(name.scope(folders), displayName, createTime)" 2>/dev/null)

log ""
if (( leaks > 0 )); then
  log "=== Leak sweep found ${leaks} leaked resource(s) ==="
  log "Manual cleanup: force-delete the listed projects, then delete the listed folders"
  exit 1
fi
log "=== Leak sweep clean: no leaked e2e resources ==="
