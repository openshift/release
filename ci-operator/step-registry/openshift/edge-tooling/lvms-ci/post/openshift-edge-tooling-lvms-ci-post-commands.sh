#!/bin/bash
set -euo pipefail
set -x

if [ "${JOB_TYPE:-}" = "presubmit" ]; then
    GCSWEB_JOB_URL="https://gcs.ci.openshift.org/gcs/test-platform-results-public/pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}/${JOB_NAME}/${BUILD_ID}"
else
    GCSWEB_JOB_URL="https://gcs.ci.openshift.org/gcs/test-platform-results-public/logs/${JOB_NAME}/${BUILD_ID}"
fi

# Spyglass previews the downloaded copy of the report in a sandboxed frame,
# where some report features do not work. Add a link to the original report
# of this run on the line below the report heading of the copy. The original
# report is not changed. If the heading is not found or the link cannot be
# added, keep the copy as downloaded and do not fail the step.
add_full_report_link() {
    local -r preview_file="$1"
    local -r report_url="$2"
    local -r tmp_file="${ARTIFACT_DIR}/.full-report-link.tmp"

    local link_url
    if link_url="$(jq -rn --arg url "${report_url}" '$url | @html')" &&
        FULL_REPORT_LINK="<br><a href=\"${link_url}\" target=\"_blank\" rel=\"noopener\">Open full report</a><br>" \
        LC_ALL=C awk '
            # Print the link after the first line outside <script> elements
            # that holds only the report heading. Exit with an error if there
            # is no such line.
            !added && !in_script && /^[ \t]*<h1 id="report-title"><\/h1>[ \t\r]*$/ {
                print
                print ENVIRON["FULL_REPORT_LINK"]
                added = 1
                next
            }
            {
                print
                # Track whether the next line starts inside a <script> element.
                rest = tolower($0)
                while ((i = index(rest, (in_script ? "</script" : "<script"))) > 0) {
                    in_script = !in_script
                    rest = substr(rest, i + 1)
                }
            }
            END { exit !added }
        ' "${preview_file}" > "${tmp_file}" &&
        mv -f "${tmp_file}" "${preview_file}"; then
        echo "Added the full report link to the preview."
    else
        rm -f "${tmp_file}" || true
        echo "WARNING: Could not add the full report link. Keeping the preview as downloaded."
    fi
}

download_report() {
    local -r report_name="report-lvm-operator-ci-doctor.html"
    local -r report_url="${GCSWEB_JOB_URL}/artifacts/lvms-ci-doctor/openshift-edge-tooling-lvms-ci-doctor/artifacts/${report_name}"
    local -r output_file="${ARTIFACT_DIR}/0-${report_name%.html}-summary.html"

    echo "Downloading report from artifacts..."
    curl -sSfL --retry 3 --max-time 300 -o "${output_file}" "${report_url}"
    echo "Report downloaded successfully."

    add_full_report_link "${output_file}" "${report_url}"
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

#
# Send Slack notification to #team-ocp-edge-notifications
# (Prow reporter_config already sends to #lvms-release-coordination)
#
WEBHOOK_FILE="/var/run/slack-webhook/team-ocp-edge-notifications"
if [[ -f "${WEBHOOK_FILE}" ]] && [[ "${JOB_TYPE:-}" == "periodic" ]]; then
    REPORT_URL="${GCSWEB_JOB_URL}/artifacts/lvms-ci-doctor/openshift-edge-tooling-lvms-ci-doctor/artifacts/report-lvm-operator-ci-doctor.html"
    NL=$'\n'
    MESSAGE=":robot_face: *LVMS CI Doctor* report available. | <${REPORT_URL}|Report> | <https://prow.ci.openshift.org/view/gs/test-platform-results-public/logs/${JOB_NAME}/${BUILD_ID}|Logs> |"
    MESSAGE+="${NL}<@U0AKNPBBVT7> analyze the report and list 5 top issues from the last 24 hours only requiring immediate attention."
    PAYLOAD=$(jq -nc --arg text "${MESSAGE}" '{"text": $text}')
    set +x
    curl -sf --connect-timeout 10 --max-time 30 -X POST -H 'Content-type: application/json' \
        --data "${PAYLOAD}" \
        "$(cat "${WEBHOOK_FILE}")" \
        && echo "Slack notification sent to #team-ocp-edge-notifications." \
        || echo "Warning: Slack notification failed (non-fatal)."
    set -x
else
    echo "Skipping Slack notification (webhook not available or not a periodic job)."
fi
