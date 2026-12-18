#!/bin/bash

set -o errexit
set +o nounset

# Mode of this run: "send" for the nightly, "dry-run" for a rehearsal, in which the artifacts
# links are resolved and the alert text is logged but nothing is sent to Slack.
ALERT_MODE="send"

if [[ "${MULTISTAGE_PARAM_OVERRIDE_SKIP_SEND_ALERT}" == "true" ]]; then
  echo "SKIP_SEND_ALERT override is set to true, skipping alert."
  exit 0
fi

if [[ "$JOB_TYPE" != "periodic" ]]; then
  # Rehearsals are presubmits named "rehearse-<pr>-<job>"; they exercise this step so that its
  # links and message can be checked before a nightly runs.
  if [[ "${JOB_NAME}" =~ ^rehearse-[0-9]+- ]]; then
    ALERT_MODE="dry-run"
    echo "This job is a rehearsal, running in dry-run mode."
  else
    echo "This job is not a nightly job, skipping alert."
    exit 0
  fi
fi

# Webhook the alert is sent to, loaded only when the alert is actually sent.
load_slack_webhook_url() {
  local webhook_file="/tmp/secrets/SLACK_ALERTS_WEBHOOK_URL"

  if [[ "${JOB_NAME}" =~ release-([0-9]+\.[0-9]+) ]]; then
    local release_version="${BASH_REMATCH[1]}"
    local versioned_file="/tmp/secrets/SLACK_ALERTS_WEBHOOK_URL_${release_version//./_}"
    if [[ -f "${versioned_file}" ]]; then
      echo "Using release-specific webhook URL from ${versioned_file}"
      webhook_file="${versioned_file}"
    else
      echo "Versioned webhook file ${versioned_file} not found, falling back to default."
    fi
  fi

  SLACK_ALERTS_WEBHOOK_URL=$(cat "${webhook_file}")
  export SLACK_ALERTS_WEBHOOK_URL
}

ARTIFACTS_GCSWEB_BASE_URL="https://gcs.ci.openshift.org/gcs"

# Path of the job directory inside the artifacts bucket, e.g. "logs/<job>/<build>" or
# "pr-logs/pull/<org>_<repo>/<pr>/<job>/<build>".
get_artifacts_job_path() {
  if [ -n "${PULL_NUMBER:-}" ]; then
    echo "pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}/${JOB_NAME}/${BUILD_ID}"
  else
    echo "logs/${JOB_NAME}/${BUILD_ID}"
  fi
}

# Bucket the job uploads its artifacts to. Prow reports it in JOB_SPEC; fall back to the public
# test results bucket when a job spec without decoration configuration is provided.
get_artifacts_bucket() {
  local bucket=""
  if [ -n "${JOB_SPEC:-}" ]; then
    bucket=$(echo "${JOB_SPEC}" | jq -r '.decoration_config.gcs_configuration.bucket // empty' 2>/dev/null) || bucket=""
  fi
  echo "${bucket:-test-platform-results-public}"
}

# List the artifacts prefixes of one deployment label in the bucket, following the given page.
list_test_step_prefixes() {
  local bucket=$1
  local test_path=$2
  local label_suffix=$3
  local page_token=$4
  local args=(
    --retry 2
    --retry-delay 2
    --retry-all-errors
    --data-urlencode "prefix=${test_path}/"
    --data-urlencode "startOffset=${test_path}/redhat-developer-rhdh-"
    --data-urlencode "delimiter=${label_suffix}"
    --data-urlencode "fields=prefixes,nextPageToken"
  )
  if [ -n "${page_token}" ]; then
    args+=(--data-urlencode "pageToken=${page_token}")
  fi
  curl -sf -m 20 -G "https://storage.googleapis.com/storage/v1/b/${bucket}/o" "${args[@]}"
}

# ci-operator names the per-test artifacts directory after the `steps.test` ref, not after the
# job, and several jobs share one ref (OSD variants, per-OCP-version variants, ARM64 variants).
# The job cannot reveal that name, but the bucket can: RHDH publishes the results of every
# attempted deployment under <test step directory>/artifacts/<label>, where <label> is the value
# reported in STATUS_DEPLOYMENT_NAMESPACE.
get_test_artifacts_path_from_bucket() {
  local job_path=$1
  local bucket=$2
  local label=$3
  local test_path="${job_path}/artifacts/${JOB_NAME_SAFE}"
  local label_suffix="/artifacts/${label}/"
  local label_path=""
  local page_token=""
  local page=0
  local response=""

  # The gather steps publish thousands of objects before the test step directory, so start the
  # scan at the first RHDH step directory and use the deployment label as the delimiter. Objects
  # without the delimiter still consume a page, so follow the page tokens; the cap (50 pages of
  # 1000 objects) keeps the alert step short if the listing never yields a match.
  while [ "${page}" -lt 50 ]; do
    page=$((page + 1))
    if ! response=$(list_test_step_prefixes "${bucket}" "${test_path}" "${label_suffix}" "${page_token}"); then
      echo "Warning: listing the artifacts of ${label} in ${bucket} failed." >&2
      return 0
    fi
    # Ignore steps that publish per-deployment artifacts after the test, such as a reporting step.
    label_path=$(echo "${response}" | jq -r '[.prefixes[]? | select(test("/artifacts/[^/]+/redhat-developer-rhdh-send-[^/]+/artifacts/") | not)] | first // empty')
    if [ -n "${label_path}" ]; then
      break
    fi
    page_token=$(echo "${response}" | jq -r '.nextPageToken // empty')
    if [ -z "${page_token}" ]; then
      break
    fi
  done

  if [ -z "${label_path}" ]; then
    echo "Warning: could not resolve the test step directory for ${label} from the bucket." >&2
    return 0
  fi

  local step_dir="${label_path%"${label_suffix}"}"
  echo "Resolved the test step directory for ${label} from the bucket: ${step_dir}" >&2
  echo "${step_dir}"
}

# Path of the test step artifacts derived from the job name, used when the bucket lookup does not
# return a directory. ci-operator takes the second component from the `steps.test` ref, so jobs
# that do not follow the naming convention need an explicit mapping here.
get_test_artifacts_path_from_job_name() {
  local job_path=$1
  local part_1="${JOB_NAME_SAFE}"
  local part_2
  local suite_name="${part_1#e2e-}"

  part_2="redhat-developer-rhdh-${suite_name}" # e.g. "redhat-developer-rhdh-aks-helm-nightly"

  # Override part_2 based for specific cases that do not follow the standard naming convention.
  case "${part_1}" in
    e2e-osd-gcp*)
      part_2="redhat-developer-rhdh-osd-gcp-helm-nightly"
      ;;
    e2e-ocp-v*helm*-nightly*)
      part_2="redhat-developer-rhdh-ocp-helm-nightly"
      ;;
    e2e-ocp-helm-localization-nightly | e2e-ocp-helm-runtime-localization-nightly)
      part_2="redhat-developer-rhdh-ocp-helm-nightly"
      ;;
    e2e-ocp-operator-runtime-nightly)
      part_2="redhat-developer-rhdh-ocp-operator-nightly"
      ;;
    e2e-ocp-disconnected-helm-nightly)
      part_2="redhat-developer-rhdh-ocp-helm-disconnected-nightly"
      ;;
    e2e-ocp-disconnected-operator-nightly)
      part_2="redhat-developer-rhdh-ocp-operator-disconnected-nightly"
      ;;
    *arm64*-nightly*)
      # ARM64 jobs reuse the amd64 test refs, so drop the -arm64 suffix.
      part_2="${part_2//-arm64/}"
      ;;
  esac

  echo "${job_path}/artifacts/${part_1}/${part_2}"
}

get_artifacts_url() {
  local namespace=$1
  local bucket
  local job_path
  local test_path=""

  bucket=$(get_artifacts_bucket)
  job_path=$(get_artifacts_job_path)

  # Without a deployment label there is no per-deployment directory to link, keep the job-name
  # based test directory, which lists the artifacts of every step.
  if [ -z "${namespace}" ]; then
    echo "Warning: namespace parameter is empty (this is expected only for top level artifacts directory)" >&2
    echo "${ARTIFACTS_GCSWEB_BASE_URL}/${bucket}/$(get_test_artifacts_path_from_job_name "${job_path}")/artifacts/"
    return
  fi

  if [[ -n "${JOB_NAME_SAFE:-}" ]]; then
    test_path=$(get_test_artifacts_path_from_bucket "${job_path}" "${bucket}" "${namespace}")
  fi
  # Fall back to the job name convention when the lookup is not possible or found nothing.
  if [ -z "${test_path}" ]; then
    test_path=$(get_test_artifacts_path_from_job_name "${job_path}")
  fi

  echo "${ARTIFACTS_GCSWEB_BASE_URL}/${bucket}/${test_path}/artifacts/${namespace}"
}

# Log the artifacts links the alert would use.
log_artifacts_urls() {
  local label

  if [[ "${#STATUS_DEPLOYMENT_NAMESPACE[@]}" -eq 0 ]]; then
    echo "Test step artifacts: $(get_artifacts_url)"
    return
  fi
  for label in "${STATUS_DEPLOYMENT_NAMESPACE[@]}"; do
    echo "Test step artifacts: $(get_artifacts_url "${label}")"
  done
}

get_job_url() {
  local job_base_url="https://prow.ci.openshift.org/view/gs/test-platform-results-public"
  local job_complete_url
  if [ -n "${PULL_NUMBER:-}" ]; then
    job_complete_url="${job_base_url}/pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}/${JOB_NAME}/${BUILD_ID}"
  else
    job_complete_url="${job_base_url}/logs/${JOB_NAME}/${BUILD_ID}"
  fi
  echo "${job_complete_url}"
}

get_slack_alert_text() {
  URL_CI_RESULTS=$(get_job_url)
  local notification_text
  local status_icon
  local needs_mention=false

  if [[ $OVERALL_RESULT == 0 ]]; then
    status_icon=":done-circle-check:"
  else
    status_icon=":failed:"
    needs_mention=true
  fi

  # Build base notification
  notification_text="${status_icon} \`${JOB_NAME}\`, 📜 <$URL_CI_RESULTS|logs>"

  # Add mention for failures
  if [[ "$needs_mention" == "true" ]]; then
    notification_text="${notification_text}, <@U08UP0REWG1>"
  fi

  notification_text="${notification_text}."

  # Add deployment details for failures
  if [[ $OVERALL_RESULT != 0 ]]; then
    for ((i = 0; i < ${#STATUS_DEPLOYMENT_NAMESPACE[@]}; i++)); do
      URL_ARTIFACTS[i]=$(get_artifacts_url "${STATUS_DEPLOYMENT_NAMESPACE[i]}")
      URL_PLAYWRIGHT[i]="${URL_ARTIFACTS[i]}/index.html"
      if [[ "${STATUS_FAILED_TO_DEPLOY[i]}" == "true" ]]; then
        notification_text="${notification_text}\n• \`${STATUS_DEPLOYMENT_NAMESPACE[i]}\` :circleci-fail: failed to deploy, "
      else
        notification_text="${notification_text}\n• \`${STATUS_DEPLOYMENT_NAMESPACE[i]}\` :deployments: deployed, "
        if [[ "${STATUS_TEST_FAILED[i]}" == "true" ]]; then
          notification_text="${notification_text}:circleci-fail: ${STATUS_NUMBER_OF_TEST_FAILED[i]} tests failed, "
        else
          notification_text="${notification_text}:circleci-pass: tests passed, "
        fi
        notification_text="${notification_text}:playwright: <${URL_PLAYWRIGHT[i]}|Playwright>, "
      fi
      notification_text="${notification_text}📦 <${URL_ARTIFACTS[i]}|artifacts>."
    done
  fi

  echo "${notification_text}"
}

main() {
  echo "Reading status from $SHARED_DIR"
  local status_variables=(
    "STATUS_DEPLOYMENT_NAMESPACE"
    "STATUS_FAILED_TO_DEPLOY"
    "STATUS_TEST_FAILED"
    "STATUS_NUMBER_OF_TEST_FAILED"
  )
  for status in "${status_variables[@]}"; do
    local file_name="${status}.txt"
    if [[ -f "$SHARED_DIR/$file_name" ]]; then
      echo "Reading $SHARED_DIR/$file_name"
      mapfile -t "${status}" < "$SHARED_DIR/$file_name"
    else
      echo "Notice: $SHARED_DIR/$file_name not found." >&2
    fi
  done

  if [[ -f "$SHARED_DIR/OVERALL_RESULT.txt" ]]; then
    echo "Reading $SHARED_DIR/OVERALL_RESULT.txt"
    OVERALL_RESULT=$(<"$SHARED_DIR/OVERALL_RESULT.txt")
  else
    echo "Notice: $SHARED_DIR/OVERALL_RESULT.txt not found, setting OVERALL_RESULT to 1." >&2
    OVERALL_RESULT=1
  fi

  # Dry runs log the artifacts links the alert would use.
  if [[ "${ALERT_MODE}" == "dry-run" ]]; then
    log_artifacts_urls
  fi

  echo "Getting Slack alert message"
  SLACK_ALERT_MESSAGE=$(get_slack_alert_text)

  local no_fine_grained_results="false"
  if [[ -z "${SLACK_ALERT_MESSAGE}" || "${#STATUS_DEPLOYMENT_NAMESPACE[@]}" -eq 0 ]]; then
    no_fine_grained_results="true"
    URL_CI_RESULTS=$(get_job_url)
    URL_ARTIFACTS_TOP=$(get_artifacts_url)
    SLACK_ALERT_MESSAGE=":failed: \`$JOB_NAME\`, 📜 <$URL_CI_RESULTS|logs>, 📦 <$URL_ARTIFACTS_TOP|artifacts>, <@U08UP0REWG1>."
  fi

  if [[ "${ALERT_MODE}" == "dry-run" ]]; then
    echo "Dry run: not sending the alert. The message would be:"
    echo "==================================================="
    echo "${SLACK_ALERT_MESSAGE}"
    echo "==================================================="
    exit 0
  fi

  load_slack_webhook_url

  echo "Sending Slack notification with the following text:"
  echo "==================================================="
  echo "${SLACK_ALERT_MESSAGE}"
  echo "==================================================="
  if curl --fail -X POST -H 'Content-type: application/json' \
    --data "{\"text\":\"${SLACK_ALERT_MESSAGE}\"}" \
    "$SLACK_ALERTS_WEBHOOK_URL"; then
    echo "Alert message successfully sent to Slack."
  else
    echo "Failed to send alert message to Slack, error: $?"
    exit 1
  fi

  if [[ "${no_fine_grained_results}" == "true" ]]; then
    echo "No fine-grained results available."
    exit 1
  fi
  exit 0
}

main
