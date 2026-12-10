#!/bin/bash

# Disable tracing because the sender receives the Slack webhook.
set +x
set -euo pipefail

main() {
  if [[ -f "${SHARED_DIR}/skip.txt" ]]; then
    echo "Detected skip.txt — skipping"
    return 0
  fi

  if [[ "${JOB_TYPE}" == "presubmit" ]]; then
    echo "JOB_TYPE=presubmit — skipping"
    return 0
  fi

  local webhook_file=/var/run/slack-webhook-url/url
  local required_file
  for required_file in "${webhook_file}" "${SHARED_DIR}/ibi-seed-version" "${SHARED_DIR}/ibi-reportportal-url"; do
    if [[ ! -s "${required_file}" ]]; then
      echo "Missing or empty IBI notification file: ${required_file}" >&2
      return 1
    fi
  done

  local build_version reportportal_url webhook_url job_url
  build_version=$(cat "${SHARED_DIR}/ibi-seed-version")
  reportportal_url=$(cat "${SHARED_DIR}/ibi-reportportal-url")
  webhook_url=$(cat "${webhook_file}")
  job_url="https://prow.ci.openshift.org/view/gs/test-platform-results-public/logs/${JOB_NAME}/${BUILD_ID}"

  python3 /eco-ci-cd/scripts/ran/send-ran-slack-notification.py \
    --webhook-url "${webhook_url}" \
    --build "${build_version}" \
    --job-url "${job_url}" \
    --reportportal-url-ibi "${reportportal_url}"

  echo "IBI Slack notification sent successfully"
}

main "$@"
