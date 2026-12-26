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

    # Spyglass also lists custom-link-*.html pages. Link to the original report
    # of this run, which keeps all report features, in a new browser tab. A
    # failure here must not change the result of the step.
    local link_url
    if ! link_url="$(jq -rn --arg url "${report_url}" '$url | @html')" ||
        ! cat > "${ARTIFACT_DIR}/custom-link-${report_name}" <<EOF
<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>Open the original MicroShift CI Doctor report</title></head>
<body><p><a href="${link_url}" target="_blank" rel="noopener">Open the original MicroShift CI Doctor report</a> in a new tab.</p></body>
</html>
EOF
    then
        echo "WARNING: Failed to write the report link page."
    fi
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
