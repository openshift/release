#!/bin/bash
set -euo pipefail
set -x

if [ "${JOB_TYPE:-}" = "presubmit" ]; then
    GCSWEB_JOB_URL="https://gcs.ci.openshift.org/gcs/test-platform-results-public/pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}/${JOB_NAME}/${BUILD_ID}"
else
    GCSWEB_JOB_URL="https://gcs.ci.openshift.org/gcs/test-platform-results-public/logs/${JOB_NAME}/${BUILD_ID}"
fi

download_report() {
    local -r report_name="report-microshift-ci-doctor.html"
    local -r report_url="${GCSWEB_JOB_URL}/artifacts/microshift-ci-doctor/openshift-edge-tooling-microshift-ci-doctor/artifacts/${report_name}"
    local -r output_file="${ARTIFACT_DIR}/0-${report_name%.html}-summary.html"

    echo "Downloading report from artifacts..."
    curl -sSfL --retry 3 --max-time 300 -o "${output_file}" "${report_url}"
    echo "Report downloaded successfully."
}

#
# Main
#
echo "Generating the report pages..."

if [[ -f "${SHARED_DIR}/ci-doctor-report-available" ]]; then
    download_report
else
    echo "No CI doctor report found. Skipping."
fi
