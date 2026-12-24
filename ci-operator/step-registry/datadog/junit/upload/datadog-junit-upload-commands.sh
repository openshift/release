#!/bin/bash

# Never trace credential reads, even when invoked with bash -x.
set +x
set -o nounset
set -o errexit
set -o pipefail

# Upload JUnit reports prepared by any test runner. A team-owned wrapper
# mounts the API key in this container only, never in the test container.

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

archive="${DATADOG_JUNIT_ARCHIVE:-${SHARED_DIR}/datadog-junit.tar.gz}"
if [[ ! -s "${archive}" ]]; then
    echo "Datadog upload skipped: JUnit archive is missing or empty" >&2
    exit 0
fi
# Leave room for other shared files within ci-operator's 1 MiB limit.
if [[ $(wc -c < "${archive}") -gt 921600 ]]; then
    echo "Datadog upload skipped: JUnit archive exceeds 900 KiB" >&2
    exit 0
fi

version="${DATADOG_CI_VERSION:-v6.0.0}"
download_timeout="${DATADOG_CI_DOWNLOAD_TIMEOUT:-60}"
upload_timeout="${DATADOG_CI_UPLOAD_TIMEOUT:-120}"
workdir=""
workdir=$(mktemp -d) || {
    echo "Datadog upload skipped: failed to create temporary directory" >&2
    exit 0
}
trap 'rm -rf "${workdir}" || true' EXIT
junit_dir="${workdir}/junit"
mkdir "${junit_dir}"

# Reports come from test code. Reject links and unsafe paths before extraction,
# and bound both the unpacked size (32 MiB) and time spent inspecting the archive.
if ! timeout --kill-after=5s 30 tar -tzf "${archive}" > "${workdir}/members" ||
    ! awk '
        /^\// || /(^|\/)\.\.(\/|$)/ || /\\/ { exit 1 }
        END { if (NR == 0) exit 1 }
    ' "${workdir}/members" ||
    ! timeout --kill-after=5s 30 tar --numeric-owner -tvzf "${archive}" |
        awk '
            substr($0, 1, 1) != "-" && substr($0, 1, 1) != "d" { bad = 1 }
            $3 !~ /^[0-9]+$/ { bad = 1 }
            { size += $3 }
            END { if (bad || size > 33554432) exit 1 }
        '; then
    echo "Datadog upload skipped: invalid or oversized JUnit archive" >&2
    exit 0
fi
if ! timeout --kill-after=5s 30 tar -xzf "${archive}" -C "${junit_dir}" \
    --no-same-owner --no-same-permissions; then
    echo "Datadog upload skipped: JUnit extraction failed" >&2
    exit 0
fi
if ! find "${junit_dir}" -type f -name '*.xml' -print0 > "${workdir}/reports"; then
    echo "Datadog upload skipped: failed to enumerate XML reports" >&2
    exit 0
fi
junit_files=()
while IFS= read -r -d '' junit_file; do
    junit_files+=("${junit_file}")
done < "${workdir}/reports"
if [[ ${#junit_files[@]} -eq 0 ]]; then
    echo "Datadog upload skipped: no XML reports in JUnit archive" >&2
    exit 0
fi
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

if [[ -n "${JOB_TYPE:-}" ]]; then
    tags+=(--tags "prow.job_type:${JOB_TYPE}")
fi
if [[ -n "${BUILD_URL:-}" ]]; then
    tags+=(--tags "prow.url:${BUILD_URL}")
fi

# Never assume a repository or branch for another team's results.
repository="${DATADOG_GIT_REPOSITORY_URL:-${DD_GIT_REPOSITORY_URL:-}}"
if [[ -z "${repository}" && -n "${REPO_OWNER:-}" && -n "${REPO_NAME:-}" ]]; then
    repository="https://github.com/${REPO_OWNER}/${REPO_NAME}.git"
fi
export DD_GIT_REPOSITORY_URL="${repository}"
export DD_GIT_BRANCH="${DATADOG_GIT_BRANCH:-${DD_GIT_BRANCH:-${PULL_HEAD_REF:-${PULL_BASE_REF:-}}}}"
export DD_GIT_COMMIT_SHA="${DATADOG_GIT_COMMIT_SHA:-${DD_GIT_COMMIT_SHA:-${PULL_PULL_SHA:-${PULL_BASE_SHA:-}}}}"

upload_args=(--skip-git-metadata-upload)
if [[ "${DATADOG_CI_DRY_RUN:-false}" == "true" ]]; then
    upload_args+=(--dry-run --verbose)
fi
if [[ "${DATADOG_CI_LOGS:-false}" == "true" ]]; then
    upload_args+=(--logs)
fi

if ! DATADOG_API_KEY="$(cat "${api_key_file}")"; then
    echo "Datadog upload skipped: unable to read API key" >&2
    exit 0
fi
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
    "${junit_files[@]}"; then
    echo "WARNING: Datadog JUnit upload failed or timed out" >&2
fi
unset DATADOG_API_KEY
