#!/bin/bash
set -o errexit
set -o nounset
set -o pipefail

# ============================================================================
# SECURITY WARNING: This script handles sensitive credentials
# ============================================================================
# - GitHub App credentials (App ID + private key)
# - Azure credentials (AZURE_CLIENT_ID, AZURE_CLIENT_SECRET, AZURE_TENANT_ID)
# - Slack webhook URLs
#
# NEVER enable 'set -x' or 'set -o xtrace' as it will expose credentials in logs
# Use VERBOSITY environment variable (0-2) for controlled verbosity instead
# ============================================================================

set +o xtrace
trap 'set +o xtrace' DEBUG

VERBOSITY=${VERBOSITY:-1}

readonly AUTOMATION_REPO_URL="https://github.com/Azure/ARO-HCP.git"

# Publication safety: only the exact production job may publish. Start read-only
# and allow publication once the job identity matches the component, so a
# rehearsal, a local run, a parse failure or a COMPONENT/job-name mismatch
# stays read-only. Any run that carries the production job name — including a
# Prow rerun of the periodic — publishes.
JOB_IDENTITY="${JOB_NAME:-}"
if [[ -z "${JOB_IDENTITY}" && -n "${JOB_SPEC:-}" ]]; then
  JOB_IDENTITY="$(printf '%s' "${JOB_SPEC}" | sed -n 's/.*"job"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
fi
REHEARSAL=1

log() { echo "[$(date +%Y-%m-%dT%H:%M:%S%z)] ${*}"; }
info()  { if [[ ${VERBOSITY-0} -ge 1 ]]; then log "[info] ${*}"; fi; }
debug() { if [[ ${VERBOSITY-0} -ge 2 ]]; then log "[debug] ${*}"; fi; }
error() { log "[error] ${*}"; exit ${ERR_EXIT_CODE:-1}; }

# Cleanup function to handle failures gracefully
cleanup() {
  readonly EXIT_CODE=${?}
  if [[ ${EXIT_CODE} -ne 0 ]]; then
    notify "❌ Component updater job for the ${COMPONENT:-unknown} component failed with exit code ${EXIT_CODE}. Please check prow at ${PROW_JOB_URL:-https://prow.ci.openshift.org}"
    error "Script failed with exit code ${EXIT_CODE}. Cleaning up..."
  fi
}
trap cleanup EXIT

# Slack notifications; jq builds the payload so tool output cannot break the JSON.
notify() {
  if [[ "${REHEARSAL}" == 1 ]]; then
    log "slack: ${JOB_IDENTITY:-unknown job} is read-only, skipping notification"
    return 0
  fi

  if [[ ! -f "${SLACK_WEBHOOK_PATH}" ]]; then
    error "slack: webhook file not found at ${SLACK_WEBHOOK_PATH}"
  fi

  local webhook_url
  webhook_url=$(cat "${SLACK_WEBHOOK_PATH}") || {
    error "slack: failed to read Slack webhook file"
  }

  local payload
  payload=$(jq -n --arg text "${*}" '{text: $text}') || {
    error "slack: failed to build the notification payload"
  }

  # Security: Use silent curl to prevent webhook URL exposure in logs
  if ! curl -f -s -o /dev/null -X POST -H 'Content-type: application/json' \
    --data "${payload}" "${webhook_url}" 2>/dev/null; then
    error "slack: failed to send Slack notification"
  fi

  debug "slack: notification sent successfully"
}

# The success path must not fail the job: the PR already exists. notify exits
# on failure, so run it in a subshell to contain that exit.
notify_soft() {
  ( notify "$@" ) || log "slack: notification failed; the run succeeded, continuing"
}

# Precheck: run from the job checkout, not the image copy
REPO_ROOT="${REPO_ROOT:-/go/src/github.com/Azure/ARO-HCP}"
if [[ ! -d "${REPO_ROOT}/.git" ]]; then
  error "precheck: repository checkout not found at ${REPO_ROOT}"
fi
cd "${REPO_ROOT}"

# Git: trust the checkout even when the clone is owned by another uid
export GIT_CONFIG_GLOBAL=/tmp/gitconfig
git config --global --add safe.directory "${REPO_ROOT}"

# Precheck: the component is selected by the job
if [[ -z "${COMPONENT:-}" ]]; then
  error "precheck: COMPONENT must name the component this job publishes"
fi
log "component: publishing ${COMPONENT}"

PRODUCTION_JOB="periodic-ci-Azure-ARO-HCP-main-component-updater-component-updater-${COMPONENT}"
if [[ "${JOB_IDENTITY}" == "${PRODUCTION_JOB}" ]]; then
  REHEARSAL=0
  log "publish: production job ${JOB_IDENTITY}"
else
  if [[ "${JOB_IDENTITY}" == periodic-* ]]; then
    log "publish: WARNING: ${JOB_IDENTITY} is a periodic job but not ${PRODUCTION_JOB}; if this is a renamed production job it will silently run read-only forever"
  fi
  log "publish: ${JOB_IDENTITY:-unknown job} is not ${PRODUCTION_JOB}, running read-only"
fi

# Precheck: Ensure all required tools are present
debug "precheck: ensure required tools are present"
required_tools=(git jq curl)
for cmd in "${required_tools[@]}"; do
  command -v "${cmd}" &> /dev/null || error "required tool '${cmd}' is not installed or not in PATH."
done
debug "precheck: all required tools are present"

# Checkout: refresh the job checkout to the base branch
debug "checkout: refreshing ${REPO_ROOT} to ${GITHUB_REPO_BRANCH}"
git fetch --quiet "${AUTOMATION_REPO_URL}" "${GITHUB_REPO_BRANCH}" || error "checkout: failed to fetch ${GITHUB_REPO_BRANCH}"
git checkout --quiet -B "component-updater-${COMPONENT}" FETCH_HEAD || error "checkout: failed to check out ${GITHUB_REPO_BRANCH}"

BASE_COMMIT="$(git rev-parse HEAD)"
readonly BASE_COMMIT
log "checkout: running ${GITHUB_REPO_BRANCH} at ${BASE_COMMIT}"

# Configuration: Validate GitHub App credentials
debug "cfg: validating GitHub App credentials"
for path in "${GITHUB_APP_ID_PATH}" "${GITHUB_APP_KEY_PATH}"; do
  if [[ ! -f "${path}" ]]; then
    error "github: credential file not found at ${path}"
  fi
done
debug "cfg: GitHub App credentials validated successfully"

# Azure: configure authentication for component discovery
debug "azure: configure Azure Authentication"
for cred_file in "client-id" "client-secret" "tenant"; do
  if [[ ! -f "${AZURE_CREDENTIALS_DIR}/${cred_file}" ]]; then
    error "azure: credential file not found: ${AZURE_CREDENTIALS_DIR}/${cred_file}"
  fi
done

AZURE_CLIENT_ID="$(cat "${AZURE_CREDENTIALS_DIR}/client-id")"
readonly AZURE_CLIENT_ID
export AZURE_CLIENT_ID

AZURE_CLIENT_SECRET="$(cat "${AZURE_CREDENTIALS_DIR}/client-secret")"
readonly AZURE_CLIENT_SECRET
export AZURE_CLIENT_SECRET

AZURE_TENANT_ID="$(cat "${AZURE_CREDENTIALS_DIR}/tenant")"
readonly AZURE_TENANT_ID
export AZURE_TENANT_ID
export AZURE_TOKEN_CREDENTIALS=prod
export AZURE_SUBSCRIPTION_ID

debug "azure: authentication configured successfully (credentials redacted)"

# Render: build the tools from the refreshed checkout. A binary baked into the
# image can predate a schema change in the checkout, which breaks materialize.
info "component: building the updater and templatize from the checkout"
make -C "${REPO_ROOT}/tooling/component-updater" build >&2 || error "component: failed to build the updater"
make -C "${REPO_ROOT}/tooling/templatize" templatize >&2 || error "render: failed to build templatize"

# Publication: rehearsals run read-only, so a pull request rehearsal cannot
# create real component bump pull requests.
REHEARSAL_FLAGS=()
if [[ "${REHEARSAL}" == 1 ]]; then
  REHEARSAL_FLAGS+=(--dry-run)
fi

# Component Updater: publish this component as its own pull request
info "component: publishing the ${COMPONENT} bump"
RELEASE_OUTPUT="/tmp/component-updater-release.out"
RELEASE_ERROR="/tmp/component-updater-release.err"
if ! (
  cd "${REPO_ROOT}/tooling/component-updater" &&
    ./component-updater release \
      --config config.yaml \
      --component "${COMPONENT}" \
      --timeout 20m \
      --repo "${REPO_ROOT}" \
      --base "${GITHUB_REPO_BRANCH}" \
      --base-commit "${BASE_COMMIT}" \
      --head-repo "${GITHUB_REPO_ORG}/${GITHUB_REPO_NAME}" \
      --git-name "${GITHUB_PR_USER}" \
      --git-email "${GITHUB_PR_EMAIL}" \
      --actor "${GITHUB_PR_USER}" \
      --artifact-dir "${ARTIFACT_DIR:-}" \
      --job-url "${PROW_JOB_URL:-}" \
      "${REHEARSAL_FLAGS[@]}" \
      --app-id-file "${GITHUB_APP_ID_PATH}" \
      --app-key-file "${GITHUB_APP_KEY_PATH}"
) >"${RELEASE_OUTPUT}" 2>"${RELEASE_ERROR}"; then
  cat "${RELEASE_ERROR}" >&2 || true
  cat "${RELEASE_OUTPUT}" >&2 || true
  error "component: the ${COMPONENT} release failed"
fi

cat "${RELEASE_ERROR}" >&2 || true
cat "${RELEASE_OUTPUT}" >&2 || true

if [[ ${#REHEARSAL_FLAGS[@]} -gt 0 ]]; then
  log "rehearsal: ${COMPONENT} ran read-only without publishing"
  exit 0
fi

# A blocked discovery defers all future bumps until a human resolves it; the
# quiet no-changes path below would otherwise hide it forever.
if grep -q "is blocked:" "${RELEASE_OUTPUT}"; then
  BLOCKED_DETAIL="$(grep 'is blocked:' "${RELEASE_OUTPUT}" | tail -1)"
  log "${BLOCKED_DETAIL}"
  notify "⚠️ ${BLOCKED_DETAIL}. All future ${COMPONENT} bumps are deferred until this is resolved. Please check prow at ${PROW_JOB_URL}"
  exit 0
fi

# An open proposal whose checks failed after the one automatic retest needs a
# human; it must not look like the healthy quiet no-op below.
if grep -q "needs attention:" "${RELEASE_OUTPUT}"; then
  ATTENTION_DETAIL="$(grep 'needs attention:' "${RELEASE_OUTPUT}" | tail -1)"
  log "${ATTENTION_DETAIL}"
  notify "⚠️ ${ATTENTION_DETAIL}. Please check prow at ${PROW_JOB_URL}"
  exit 0
fi

# No changes is the common healthy outcome (no eligible version, or the
# component is paused); log it and stay quiet rather than posting to the
# failures channel on every scheduled run.
if grep -q "has no changes" "${RELEASE_OUTPUT}"; then
  log "component: ${COMPONENT} has no changes"
  exit 0
fi

if grep -q "is held" "${RELEASE_OUTPUT}"; then
  HELD_URL="$(grep -E '^https://' "${RELEASE_OUTPUT}" | tail -1)"
  log "component: ${COMPONENT} is held, leaving it for a human"
  notify "⚠️ Component updater left a held proposal for the ${COMPONENT} component for a human: ${HELD_URL:-check prow at ${PROW_JOB_URL}}"
  exit 0
fi

PR_URL="$(grep -E '^https://' "${RELEASE_OUTPUT}" | tail -1)"
if [[ -z "${PR_URL}" ]]; then
  error "component: the ${COMPONENT} release returned no pull request URL"
fi

log "publish: ${COMPONENT} ${PR_URL}"
notify_soft "✅ Component version bump PR for the ${COMPONENT} component is ready to review: ${PR_URL}"
exit 0
