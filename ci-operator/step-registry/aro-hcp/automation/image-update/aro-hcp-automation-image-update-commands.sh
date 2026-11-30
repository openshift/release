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

# Security: Explicitly disable command tracing to prevent credential exposure
set +o xtrace

# Security: Trap to ensure xtrace is never accidentally enabled
trap 'set +o xtrace' DEBUG

# ShellCheck directives
# shellcheck disable=SC2034  # Unused variables are exported for external tools

# Environment variable defaults (overridable via ref.yaml)
VERBOSITY=${VERBOSITY:-1}

# Internal variables (not configurable via ref.yaml)
readonly IMAGE_UPDATER_OUTPUT="/tmp/image-updater-updates.json"
readonly IMAGE_UPDATER_OUTPUT_FORMAT="json"
readonly AUTOMATION_REPO_URL="https://github.com/Azure/ARO-HCP.git"

# Logging functions with timestamps and severity levels
log() { echo "[$(date +%Y-%m-%dT%H:%M:%S%z)] ${*}"; }
info()  { if [[ ${VERBOSITY-0} -ge 1 ]]; then log "[info] ${*}"; fi }
debug() { if [[ ${VERBOSITY-0} -ge 2 ]]; then log "[debug] ${*}"; fi }
error() { log "[error] ${*}"; exit ${ERR_EXIT_CODE:-1}; }


# Cleanup function to handle failures gracefully
cleanup() {
  readonly EXIT_CODE=${?}
  if [[ ${EXIT_CODE} -ne 0 ]]; then
    # The per-bundle aggregate already reported the failure and its published PRs.
    if [[ "${NOTIFIED:-0}" = "1" ]]; then
      log "cleanup: failure already reported"
      return 0
    fi
    notify "❌ Image digest updater job failed with exit code ${EXIT_CODE}. Please check prow at ${PROW_JOB_URL:-https://prow.ci.openshift.org}"
    error "Script failed with exit code ${EXIT_CODE}. Cleaning up..."
  fi
}
trap cleanup EXIT

# Notify function with error handling for Slack notifications
notify() {

  if [[ ! -f "${SLACK_WEBHOOK_PATH}" ]]; then
    error "slack: webhook file not found at ${SLACK_WEBHOOK_PATH}"
  fi

  local webhook_url
  webhook_url=$(cat "${SLACK_WEBHOOK_PATH}") || {
    error "slack: failed to read Slack webhook file"
  }

  # Security: Use silent curl to prevent webhook URL exposure in logs
  if ! curl -f -s -o /dev/null -X POST -H 'Content-type: application/json' \
    --data "{\"text\":\"${*}\"}" "${webhook_url}" 2>/dev/null; then
    error "slack: failed to send Slack notification"
  fi

  debug "slack: notification sent successfully"

}

# Helper function to run commands with conditional verbosity
# Security Note: In VERBOSITY mode (>=2), command output is visible. Ensure no sensitive
# data is passed through commands executed via this function.
run() {
  if [[ ${VERBOSITY-0} -ge 2 ]]; then
    "$@"
  else
    "$@" > /dev/null 2>&1
  fi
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

# Precheck: Ensure we're in a git repository
if [[ ! -d ".git" ]]; then
  error "precheck: not in a git repository"
fi

# Precheck: Ensure all required tools are present
debug "precheck: ensure required tools are present"
required_tools=(git az bicep yq jq curl)
for cmd in "${required_tools[@]}"; do
  command -v "${cmd}" &> /dev/null || error "required tool '${cmd}' is not installed or not in PATH."
done
debug "precheck: all required tools are present"

# Checkout: refresh the promoted image tree to the base branch
debug "checkout: refreshing ${REPO_ROOT} to ${GITHUB_REPO_BRANCH}"
git fetch --quiet "${AUTOMATION_REPO_URL}" "${GITHUB_REPO_BRANCH}" || error "checkout: failed to fetch ${GITHUB_REPO_BRANCH}"
git checkout --quiet -B image-updater-run FETCH_HEAD || error "checkout: failed to check out ${GITHUB_REPO_BRANCH}"

# Publication: fix the commit this run prepares from.
BASE_COMMIT="$(git rev-parse HEAD)"
readonly BASE_COMMIT
log "checkout: running ${GITHUB_REPO_BRANCH} at ${BASE_COMMIT}"

# Render: reuse the templatize the image already built instead of compiling it again
PREBUILT_TEMPLATIZE="/opt/app-root/src/github.com/Azure/ARO-HCP/tooling/templatize/templatize-$(uname -m)"
if [[ -x "${PREBUILT_TEMPLATIZE}" ]]; then
  cp "${PREBUILT_TEMPLATIZE}" "${REPO_ROOT}/tooling/templatize/templatize-$(uname -m)" || error "render: failed to stage the prebuilt templatize"
  export TEMPLATIZE_USE_PREBUILT=1
  log "render: using the prebuilt templatize from the image"
else
  log "render: no prebuilt templatize found, building it from source"
fi

SUMMARY_FLAGS=()
if [[ "${TEMPLATIZE_USE_PREBUILT:-0}" = "1" ]]; then
  SUMMARY_FLAGS+=(--prebuilt)
fi

# Configuration: Validate GitHub App credentials
debug "cfg: validating GitHub App credentials"
if [[ ! -f "${GITHUB_APP_ID_PATH}" ]]; then
  error "github: App ID file not found at ${GITHUB_APP_ID_PATH}"
fi
if [[ ! -f "${GITHUB_APP_KEY_PATH}" ]]; then
  error "github: App private key file not found at ${GITHUB_APP_KEY_PATH}"
fi
debug "cfg: GitHub App credentials validated successfully"

# Git: Configure git user and email for local commits
debug "git: configure git user and email"
git config user.name "${GITHUB_PR_USER}"
git config user.email "${GITHUB_PR_EMAIL}"

# Azure: Configure Azure Authentication with credential validation
debug "azure: configure Azure Authentication"

# Validate credential files exist before reading
for cred_file in "client-id" "client-secret" "tenant"; do
  if [[ ! -f "${AZURE_CREDENTIALS_DIR}/${cred_file}" ]]; then
    error "azure: credential file not found: ${AZURE_CREDENTIALS_DIR}/${cred_file}"
  fi
done

# Security: Load credentials without printing them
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

debug "azure: authentication configured successfully (credentials redacted)"

# Image Updater: update each bundle into its own pull request
BUNDLES="$(yq -r '.bundles | keys | join(" ")' tooling/image-updater/config.yaml)"
if [[ -z "${BUNDLES}" ]]; then
  error "bundle: no bundles configured"
fi

readonly ARTIFACT_DIR="${ARTIFACT_DIR:-}"
PUBLISHED=()
FAILED=()

fail() { log "[error] $*"; return 1; }

process_bundle() {
  local bundle="${1}"
  local groups bundle_output paths_file body_file body_table_file status_out
  local publish_out publish_err pr_url path entry

  log "bundle: starting ${bundle}"
  groups="$(BUNDLE="${bundle}" yq -r '.bundles[strenv(BUNDLE)] | join(",")' tooling/image-updater/config.yaml)" ||
    { fail "bundle: cannot read the groups of ${bundle}"; return 1; }
  [[ -n "${groups}" ]] || { fail "bundle: ${bundle} has no groups"; return 1; }

  # Start every bundle from the same base so its change set is independent.
  git checkout --quiet -- . || { fail "bundle: cannot reset tracked files for ${bundle}"; return 1; }
  git reset --quiet --hard "${BASE_COMMIT}" || { fail "bundle: cannot reset ${bundle} to ${BASE_COMMIT}"; return 1; }
  git clean --quiet -fd -- config tooling/image-updater || { fail "bundle: cannot clean the ${bundle} outputs"; return 1; }
  git clean --quiet -fd -- '*zz_fixture_TestHelmTemplate*' || { fail "bundle: cannot clean the ${bundle} fixtures"; return 1; }

  bundle_output="/tmp/image-updater-updates-${bundle}.json"
  info "image: fetching the latest image digests for ${bundle}"
  make image-updater GROUPS="${groups}" OUTPUT_FILE="${bundle_output}" OUTPUT_FORMAT=json ||
    { fail "bundle: ${bundle} digest resolution failed"; return 1; }

  status_out="$(git status --porcelain)" || { fail "bundle: cannot inspect the ${bundle} changes"; return 1; }
  if [[ -z "${status_out}" ]]; then
    log "bundle: ${bundle} has no changes"
    return 0
  fi
  log "bundle: ${bundle} has new digests"

  run make yamlfmt || { fail "bundle: ${bundle} yaml formatting failed"; return 1; }
  run make update-helm-fixtures || { fail "bundle: ${bundle} helm fixture update failed"; return 1; }
  run make -C config materialize || { fail "bundle: ${bundle} configuration materialization failed"; return 1; }
  log "bundle: ${bundle} configuration materialized"

  # Re-read the changes: the render targets can create or modify files.
  status_out="$(git status --porcelain)" || { fail "bundle: cannot inspect the rendered ${bundle} changes"; return 1; }
  if [[ -z "${status_out}" ]]; then
    fail "bundle: ${bundle} produced no changes after rendering"
    return 1
  fi

  paths_file="/tmp/image-updater-paths-${bundle}.txt"
  body_file="/tmp/image-updater-body-${bundle}.md"
  body_table_file="/tmp/image-updater-table-${bundle}.md"
  : > "${paths_file}"
  while IFS= read -r entry; do
    [[ -n "${entry}" ]] || continue
    path="${entry:3}"
    case "${path}" in
      "tooling/image-updater/config.yaml"|config/*|*zz_fixture_TestHelmTemplate*)
        printf '%s\n' "${path}" >> "${paths_file}" ;;
      *)
        fail "bundle: ${bundle} changed an unexpected path: ${path}"; return 1 ;;
    esac
  done <<< "${status_out}"

  if [[ ! -s "${paths_file}" ]]; then
    fail "bundle: ${bundle} produced no publishable changes"; return 1
  fi

  info "summary: preparing the pull request body for ${bundle}"
  ./tooling/image-updater/image-updater summary \
    --updates "${bundle_output}" \
    --revision "${BASE_COMMIT}" \
    --branch "${GITHUB_REPO_BRANCH}" \
    --bundle "${bundle}" \
    "${SUMMARY_FLAGS[@]}" \
    --body-output "${body_table_file}" || { fail "summary: cannot prepare the body for ${bundle}"; return 1; }

  local table_content
  table_content="$(cat "${body_table_file}")" ||
    { fail "summary: cannot read the ${bundle} body table"; return 1; }

  {
    printf 'This automated PR updates the %s image digests in ARO-HCP to the latest versions from registries.\n\n' "${bundle}"
    printf '%s\n' "${table_content}"
    printf '\n---\n**Bundle:** %s\n' "${bundle}"
    printf '**Schedule:** Monday through Friday at 2 AM UTC\n'
    printf '**Generated by:** [%s](%s)\n' "${JOB_NAME:-image-updater}" "${PROW_JOB_URL}"
    printf '**Generated at:** %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)"
  } > "${body_file}"

  publish_out="/tmp/image-updater-publish-${bundle}.out"
  publish_err="/tmp/image-updater-publish-${bundle}.err"
  info "github: publishing the ${bundle} pull request"
  if ! ./tooling/image-updater/image-updater publish \
    --repo . \
    --base "${GITHUB_REPO_BRANCH}" \
    --head-repo "${GITHUB_REPO_ORG}/${GITHUB_REPO_NAME}" \
    --base-commit "${BASE_COMMIT}" \
    --branch "bot/image-updater-${bundle}" \
    --marker "<!-- aro-hcp-image-updater-${bundle} -->" \
    --title "chore: update ${bundle} image digests" \
    --commit-message "chore: update ${bundle} image digests" \
    --paths-file "${paths_file}" \
    --body-file "${body_file}" \
    --git-name "${GITHUB_PR_USER}" \
    --git-email "${GITHUB_PR_EMAIL}" \
    --app-id-file "${GITHUB_APP_ID_PATH}" \
    --app-key-file "${GITHUB_APP_KEY_PATH}" >"${publish_out}" 2>"${publish_err}"; then
    cat "${publish_err}" >&2 || true
    cat "${publish_out}" >&2 || true
    fail "github: ${bundle} publish command failed"
    return 1
  fi

  pr_url="$(jq -r '.URL // empty' "${publish_out}")" || { fail "github: cannot read the ${bundle} receipt"; return 1; }
  if [[ -z "${pr_url}" ]]; then
    fail "github: ${bundle} publish returned no pull request URL"
    return 1
  fi
  log "publish: ${bundle} ${pr_url}"
  # Record the published pull request before rendering its card, so a card
  # failure still reports what the run created.
  PUBLISHED+=("${bundle}: ${pr_url}")

  if [[ -n "${ARTIFACT_DIR}" ]]; then
    ./tooling/image-updater/image-updater summary \
      --updates "${bundle_output}" \
      --receipt "${publish_out}" \
      --revision "${BASE_COMMIT}" \
      --branch "${GITHUB_REPO_BRANCH}" \
      --bundle "${bundle}" \
      "${SUMMARY_FLAGS[@]}" \
      --output "${ARTIFACT_DIR}/image-updater-${bundle}.html" \
      --json-output "${ARTIFACT_DIR}/image-updater-${bundle}.json" ||
      { fail "summary: cannot render the ${bundle} report"; return 1; }
    log "summary: wrote ${ARTIFACT_DIR}/image-updater-${bundle}.html"
  fi

  return 0
}

for bundle in ${BUNDLES}; do
  if ! process_bundle "${bundle}"; then
    FAILED+=("${bundle}")
    log "bundle: ${bundle} failed, continuing with the remaining bundles"
  fi
done

REPORTED=""
if [[ ${#PUBLISHED[@]} -gt 0 ]]; then
  REPORTED="$(printf '%s; ' "${PUBLISHED[@]}")"
  REPORTED="${REPORTED%; }"
fi

if [[ ${#FAILED[@]} -gt 0 ]]; then
  notify "❌ Image digest updater job finished with failed bundles: ${FAILED[*]}. Published: ${REPORTED:-none}. Please check prow at ${PROW_JOB_URL}"
  NOTIFIED=1
  exit 1
fi

if [[ ${#PUBLISHED[@]} -eq 0 ]]; then
  notify "⚠️ Image digest updater job completed but no bundle had new digests. Please check prow at ${PROW_JOB_URL}"
  exit 0
fi

notify "✅ Image digest update PRs ready to review: ${REPORTED}"
exit 0
