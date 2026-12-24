#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Uploads WMCO OTE JUnit results to Datadog CI Visibility. Reads JUnit files
# from SHARED_DIR/datadog-junit, which the test step copies there. This step
# mounts the Datadog API key so test processes cannot access it.

if [[ "${DATADOG_CI_UPLOAD:-false}" != "true" ]]; then
    echo "Datadog upload disabled"
    exit 0
fi

if [[ -z "${DATADOG_CI_SERVICE:-}" ]]; then
    echo "Datadog upload skipped: DATADOG_CI_SERVICE is not set" >&2
    exit 0
fi

api_key_file="${DATADOG_API_KEY_FILE:-/var/run/datadog/api-key}"
if [[ ! -s "${api_key_file}" ]]; then
    echo "Datadog upload skipped: API key file ${api_key_file} is missing" >&2
    exit 0
fi

junit_dir="/tmp/datadog-junit"
if [[ -f "${SHARED_DIR}/datadog-junit.tar.gz" ]]; then
    mkdir -p "${junit_dir}" 2>/dev/null || true
    tar -xzf "${SHARED_DIR}/datadog-junit.tar.gz" -C "${junit_dir}" 2>/dev/null || true
fi
if ! ls "${junit_dir}"/*.xml >/dev/null 2>&1 && ! ls "${junit_dir}"/junit/*.xml >/dev/null 2>&1; then
    echo "Datadog upload skipped: no JUnit files in ${junit_dir}" >&2
    exit 0
fi
# Use the extracted junit subdirectory if present
if [[ -d "${junit_dir}/junit" ]]; then
    junit_dir="${junit_dir}/junit"
fi

version="${DATADOG_CI_VERSION:-v6.0.0}"
download_timeout="${DATADOG_CI_DOWNLOAD_TIMEOUT:-60}"
upload_timeout="${DATADOG_CI_UPLOAD_TIMEOUT:-120}"
workdir=""
workdir=$(mktemp -d) || {
    echo "Datadog upload skipped: failed to create temporary directory" >&2
    exit 0
}
trap 'rm -rf "${workdir}"' EXIT
base_url="https://github.com/DataDog/datadog-ci/releases/download/${version}"

if ! timeout --kill-after=5s "${download_timeout}" curl -fsSL --retry 3 --connect-timeout 10 \
    "${base_url}/datadog-ci_linux-x64" -o "${workdir}/datadog-ci_linux-x64"; then
    echo "Datadog upload skipped: failed to download datadog-ci" >&2
    exit 0
fi
if ! timeout --kill-after=5s "${download_timeout}" curl -fsSL --retry 3 --connect-timeout 10 \
    "${base_url}/checksums.txt" -o "${workdir}/checksums.txt"; then
    echo "Datadog upload skipped: failed to download datadog-ci checksums" >&2
    exit 0
fi
if ! (cd "${workdir}" && grep ' datadog-ci_linux-x64$' checksums.txt | sha256sum -c - >/dev/null 2>&1); then
    echo "Datadog upload skipped: datadog-ci checksum verification failed" >&2
    exit 0
fi
chmod +x "${workdir}/datadog-ci_linux-x64"

tags=(--tags "prow.job_name:${JOB_NAME:-unknown}")
if [[ -n "${BUILD_ID:-}" ]]; then
    tags+=(--tags "prow.build_id:${BUILD_ID}")
fi
if [[ -n "${PULL_NUMBER:-}" ]]; then
    tags+=(--tags "pr.number:${PULL_NUMBER}")
fi

prow_url="${BUILD_URL:-}"
if [[ -z "${prow_url}" && -n "${JOB_NAME:-}" && -n "${BUILD_ID:-}" ]]; then
    if [[ -n "${PULL_NUMBER:-}" && -n "${REPO_OWNER:-}" && -n "${REPO_NAME:-}" ]]; then
        prow_url="https://prow.ci.openshift.org/view/gs/test-platform-results/pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}/${JOB_NAME}/${BUILD_ID}"
    else
        prow_url="https://prow.ci.openshift.org/view/gs/test-platform-results/logs/${JOB_NAME}/${BUILD_ID}"
    fi
fi
if [[ -n "${prow_url}" ]]; then
    tags+=(--tags "prow.url:${prow_url}")
fi

export DD_GIT_REPOSITORY_URL="${DATADOG_GIT_REPOSITORY_URL:-https://github.com/openshift/windows-machine-config-operator.git}"
if [[ "${REPO_NAME:-}" == "release" ]]; then
    tags+=(--tags "rehearsal:true")
    export DD_GIT_BRANCH="${DATADOG_GIT_BRANCH:-master}"
    unset DD_GIT_COMMIT_SHA
else
    if [[ -n "${PULL_PULL_SHA:-${PULL_BASE_SHA:-}}" ]]; then
        export DD_GIT_COMMIT_SHA="${PULL_PULL_SHA:-${PULL_BASE_SHA}}"
    fi
    if [[ -n "${PULL_HEAD_REF:-${PULL_BASE_REF:-}}" ]]; then
        export DD_GIT_BRANCH="${PULL_HEAD_REF:-${PULL_BASE_REF}}"
    else
        export DD_GIT_BRANCH="${DATADOG_GIT_BRANCH:-master}"
    fi
fi

upload_args=(--skip-git-metadata-upload)
if [[ "${DATADOG_CI_DRY_RUN:-false}" == "true" ]]; then
    upload_args+=(--dry-run --verbose)
fi
if [[ "${DATADOG_CI_LOGS:-false}" == "true" ]]; then
    upload_args+=(--logs)
fi

DATADOG_API_KEY="$(<"${api_key_file}")"
export DATADOG_API_KEY
if [[ -n "${DATADOG_SITE:-}" ]]; then
    export DATADOG_SITE
else
    unset DATADOG_SITE
fi
export DD_ENV="${DD_ENV:-ci}"

echo "Uploading JUnit results to Datadog CI Visibility..."
if ! timeout --kill-after=10s "${upload_timeout}" "${workdir}/datadog-ci_linux-x64" junit upload \
    --service "${DATADOG_CI_SERVICE}" \
    "${tags[@]}" \
    "${upload_args[@]}" \
    "${junit_dir}"; then
    echo "WARNING: Datadog JUnit upload failed or timed out" >&2
fi
unset DATADOG_API_KEY