#!/bin/bash
set -euo pipefail
set -x

# MicroShift CI Doctor: analyzes periodic jobs and pull requests.
#
# CI_DOCTOR_HARNESS and CI_DOCTOR_MODEL select the analyzer runtime.
# CI_DOCTOR_PARALLELISM limits concurrent analyzer sessions.

# Set global variables
WORKDIR="/tmp/microshift-ci-doctor-workdir.$(date +%y%m%d)"
mkdir -p "${WORKDIR}"

CLAUDE_HOME="/home/claude/.claude"

# The procedure to copy reports and session logs to artifacts, executed at exit
atexit_handler() {
    if [[ -d "${WORKDIR:-}" ]]; then
        echo "Copying report files to the artifact directory..."
        # Publish reports and logs from the first level; keep working data out of artifacts.
        rsync -am --no-perms \
            --exclude='microshift/' --exclude='artifacts/' --exclude='sos*/' --exclude='/flakes/' \
            --include='/*/' --exclude='*/' \
            --include='*.html' --include='*.json' --include='*.txt' --include='*.log' \
            --exclude='*' \
            "${WORKDIR}/" "${ARTIFACT_DIR}/"
    fi

    # Check if the HTML report was produced
    if ls "${WORKDIR}"/*.html &>/dev/null; then
        touch "${SHARED_DIR}/ci-doctor-report-available"
        echo "Analysis complete"
    else
        echo "ERROR: No HTML report was generated"
        return 1
    fi
}

github_app_token() {
    local -r jwt="$1"
    local -r repo="$2"

    local install_id
    install_id="$(curl -s \
        -H "Authorization: Bearer ${jwt}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${repo}/installation" \
        | jq -r '.id')"
    if [ -z "${install_id}" ] || [ "${install_id}" = "null" ]; then
        echo "ERROR: Failed to get installation ID for ${repo}" >&2
        return 1
    fi

    curl -s -X POST \
        -H "Authorization: Bearer ${jwt}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/app/installations/${install_id}/access_tokens" \
        | jq -r '.token'
}

load_secrets() {
    # Disable command tracing to prevent leaking credentials in logs
    # and restore it after the secrets are loaded
    trap 'set -x' RETURN
    set +x

    echo "Loading secrets..."
    if [ -f "${GITHUB_APP_ID_PATH}" ] && [ -f "${GITHUB_KEY_PATH}" ]; then
        GITHUB_APP_JWT="$(gh-token generate \
            --app-id "$(< "${GITHUB_APP_ID_PATH}")" \
            --key "${GITHUB_KEY_PATH}" \
            --jwt \
            --token-only)"
        if [ -z "${GITHUB_APP_JWT}" ]; then
            echo "ERROR: Failed to generate GitHub App JWT"
            return 1
        fi

        GITHUB_TOKEN="$(github_app_token "${GITHUB_APP_JWT}" openshift/microshift)"
        if [ -z "${GITHUB_TOKEN}" ] || [ "${GITHUB_TOKEN}" = "null" ]; then
            echo "ERROR: Failed to generate installation access token for openshift/microshift"
            return 1
        fi
        export GITHUB_TOKEN

        echo "GitHub tokens generated."
    else
        echo "WARNING: GitHub App credentials not found at ${GITHUB_APP_ID_PATH} and ${GITHUB_KEY_PATH}. GitHub operations will not be available."
    fi

    if [ -f "${JIRA_API_TOKEN_PATH}" ]; then
        JIRA_API_TOKEN=$(cat "${JIRA_API_TOKEN_PATH}")
        export JIRA_API_TOKEN
        echo "Jira API token loaded."
    else
        echo "WARNING: Jira API token not found at ${JIRA_API_TOKEN_PATH}. Jira operations will not be available."
    fi

    if [ -f "${JIRA_USERNAME_PATH}" ]; then
        JIRA_USERNAME=$(cat "${JIRA_USERNAME_PATH}")
        export JIRA_USERNAME
        echo "Jira username loaded."
    else
        echo "WARNING: Jira username not found at ${JIRA_USERNAME_PATH}. Jira operations will not be available."
    fi
}

configure_claude() {
    echo "Configuring Claude..."

    mkdir -p "${CLAUDE_HOME}"

    # Create an empty configuration file to avoid the "Claude configuration file
    # not found at: /home/claude/.claude/.claude.json" warning
    if [ ! -f "${CLAUDE_HOME}/.claude.json" ]; then
        echo "{}" > "${CLAUDE_HOME}/.claude.json"
    fi

    # Configure Claude permission-related settings
    cat > "${CLAUDE_HOME}/settings.json" <<'EOF'
{
  "permissions": {
    "allow": [
      "Read(//tmp/**)",
      "Write(//tmp/**)",
      "Bash(bash plugins/*/scripts/*)",
      "Bash(python3 plugins/*/scripts/*)",
      "Skill(microshift-ci:*)"
    ]
  }
}
EOF
    echo "Claude permissions configured."
    cat "${CLAUDE_HOME}/settings.json"
}

configure_opencode() {
    echo "Configuring OpenCode..."

    export GOOGLE_VERTEX_PROJECT="${ANTHROPIC_VERTEX_PROJECT_ID}"
    export GOOGLE_VERTEX_LOCATION="${CLOUD_ML_REGION}"

    # Prow's runtime user cannot write to the image's /home/claude.
    local runtime_dir
    runtime_dir="$(mktemp -d /tmp/ci-doctor-opencode.XXXXXX)"
    export XDG_CONFIG_HOME="${runtime_dir}/config"
    export XDG_DATA_HOME="${runtime_dir}/data"
    export XDG_CACHE_HOME="${runtime_dir}/cache"
    export XDG_STATE_HOME="${runtime_dir}/state"
    mkdir -p "${XDG_CONFIG_HOME}" "${XDG_DATA_HOME}" \
        "${XDG_CACHE_HOME}" "${XDG_STATE_HOME}"
}

configure_harness() {
    # Disable command tracing to prevent leaking credentials in logs
    # and restore it after the function is executed
    trap 'set -x' RETURN
    set +x

    echo "Configuring the '${CI_DOCTOR_HARNESS}' harness..."

    case "${CI_DOCTOR_HARNESS}" in
        opencode|claude)
            ;;
        *)
            echo "ERROR: Unsupported CI_DOCTOR_HARNESS '${CI_DOCTOR_HARNESS}' (expected 'opencode' or 'claude')" >&2
            return 1
            ;;
    esac

    if ! command -v "${CI_DOCTOR_HARNESS}" &>/dev/null; then
        echo "ERROR: The '${CI_DOCTOR_HARNESS}' executable was not found on PATH" >&2
        return 1
    fi

    # The Google service account mounted at GOOGLE_APPLICATION_CREDENTIALS
    # provides Vertex AI access for both harnesses through Application
    # Default Credentials. Only verify its presence; never print its contents.
    if [[ ! -r "${GOOGLE_APPLICATION_CREDENTIALS}" ]]; then
        echo "ERROR: Google credentials not readable at ${GOOGLE_APPLICATION_CREDENTIALS}" >&2
        return 1
    fi

    case "${CI_DOCTOR_HARNESS}" in
        opencode)
            configure_opencode
            ;;
        claude)
            configure_claude
            ;;
    esac
}

#
# Main
#
if [[ -z "${CI_DOCTOR_HARNESS:-}" || -z "${CI_DOCTOR_MODEL:-}" || -z "${CI_DOCTOR_PARALLELISM:-}" ]]; then
    echo "ERROR: CI_DOCTOR_HARNESS, CI_DOCTOR_MODEL, and CI_DOCTOR_PARALLELISM must be set" >&2
    exit 1
fi

echo "Starting MicroShift CI Doctor (harness: ${CI_DOCTOR_HARNESS}, model: ${CI_DOCTOR_MODEL})"

# This job should only run from the main branch
if [[ "${JOB_NAME}" != *-main-microshift-ci-doctor ]]; then
    echo "ERROR: This job should only run from the main branch (JOB_NAME=${JOB_NAME})"
    exit 1
fi

# Ensure reports and session logs are copied to artifacts
trap atexit_handler EXIT TERM INT

load_secrets
configure_harness

# TMP: follow the head branch of openshift-eng/edge-tooling#379 on each run
# until the PR has merged and the updated edge-tooling-ai-helpers image is published.
SRC_DIR="$(mktemp -d /tmp/edge-tooling-pr379.XXXXXX)"
git clone --quiet --depth=1 --single-branch --branch flake-hunter https://github.com/ggiguash/edge-tooling.git "${SRC_DIR}"
git -C "${SRC_DIR}" rev-parse --short HEAD > "${SRC_DIR}/.commit-sha"
git -C "${SRC_DIR}" log -1 --format='%s' > "${SRC_DIR}/.commit-subject"
git -C "${SRC_DIR}" log -1 --format='%aI' > "${SRC_DIR}/.commit-date"
export EDGE_TOOLING_DIR="${SRC_DIR}"

PLUGIN_DIR="${SRC_DIR}/plugins/microshift-ci"
cd "${SRC_DIR}"

# Close duplicate rebase PRs before running the analysis to prevent them
# from being included in the analysis and bug creation.
echo "Running automatic closing of duplicate rebase PRs..."
"${PLUGIN_DIR}/scripts/prow-jobs-for-pull-requests.sh" \
    --component microshift \
    --mode close-duplicates \
    --execute \
    --author 'microshift-rebase-script[bot]' \
    --filter 'NO-ISSUE: rebase-release'
echo "Automatic closing of duplicate rebase PRs completed"

# Run the deterministic doctor pipeline.
echo "Running CI doctor pipeline..."
python3 "${PLUGIN_DIR}/scripts/run-doctor.py" \
    --releases "${RELEASE_VERSIONS}" \
    --workdir "${WORKDIR}" \
    --harness "${CI_DOCTOR_HARNESS}" \
    --model "${CI_DOCTOR_MODEL}" \
    --parallel "${CI_DOCTOR_PARALLELISM}" \
    --pull-requests \
    --presubmit-flakes \
    --repo openshift/microshift
echo "CI doctor pipeline completed"

# Now attempt to restart failed rebase PRs tests. If the restarted tests
# complete successfully, the PR will be automatically merged.
echo "Running automatic restart of failed rebase PRs tests..."
"${PLUGIN_DIR}/scripts/prow-jobs-for-pull-requests.sh" \
    --component microshift \
    --mode restart \
    --execute \
    --author 'microshift-rebase-script[bot]'
echo "Automatic restart of failed rebase PRs tests completed"
