#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Diagnostics for the htpasswd user POST failure path.
#
# The clusters management API rejects a second identity provider mutation while
# an earlier one is still reconciling, and the step then aborts part way through
# the user list. Retaining a small structured summary of that rejection makes
# the failure triageable from the Prow artifacts alone.
#
# The summary is deliberately minimal: it records only counters, timings, the
# original exit status and an allowlisted classification. The API response, the
# request bodies and the generated passwords are never copied into it.
FAILURE_ARTIFACT_NAME="osd-ccs-conf-idp-htpasswd-multi-users-failure.json"
# Only these exact values are ever copied into the artifact, so a malformed or
# hostile response cannot inject attacker-chosen text into a retained file.
KNOWN_ERROR_CODE="CLUSTERS-MGMT-409"
KNOWN_ERROR_REASON="Another IDP update in progress. Please try again later"
KNOWN_ERROR_CLASSIFICATION="idp_update_in_progress"
# Explicit marker for output that does not match the allowlist, so an unhandled
# failure mode is distinguishable from a missing field.
UNKNOWN_VALUE="unknown"
# Upper bound on how much of a response is parsed, so an oversized or hostile
# body cannot exhaust memory in the step container.
MAX_PARSED_RESPONSE_BYTES=65536
UUID_REGEX='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
readonly FAILURE_ARTIFACT_NAME KNOWN_ERROR_CODE KNOWN_ERROR_REASON
readonly KNOWN_ERROR_CLASSIFICATION UNKNOWN_VALUE MAX_PARSED_RESPONSE_BYTES UUID_REGEX

WORK_DIR="$(mktemp -d)"
readonly WORK_DIR
# Keep the cleanup from overriding the exit status the step means to report.
trap 'rm -rf "${WORK_DIR}" || true' EXIT

# Reduce a response to its allowlisted classification, printed as three
# tab-separated fields: error code, reason and operation id. Unrecognized
# output yields the explicit unknown classification and never an operation id.
classify_response() {
  local response_file="${1}"
  local parsed="" field_code="" field_reason="" field_operation_id=""
  local code="${UNKNOWN_VALUE}" reason="${UNKNOWN_VALUE}" operation_id=""

  # A single top-level JSON object is the only shape whose provenance is
  # unambiguous; a stream of several values is treated as unrecognized so an
  # appended object cannot supply the operation id for a different error.
  if ! parsed=$(head -c "${MAX_PARSED_RESPONSE_BYTES}" <"${response_file}" 2>/dev/null |
    jq -s -r '
      if length == 1 and (.[0] | type) == "object" then
        .[0] as $error
        | if $error.kind == "Error"
             and ($error.code | type) == "string"
             and ($error.reason | type) == "string"
          then
            [
              $error.code,
              $error.reason,
              (if ($error.operation_id | type) == "string" then $error.operation_id else "" end)
            ] | @tsv
          else empty
          end
      else empty
      end' 2>/dev/null); then
    parsed=""
  fi

  # @tsv escapes any tab, newline or backslash inside a field, so a hostile
  # reason cannot forge additional fields here.
  IFS=$'\t' read -r field_code field_reason field_operation_id <<<"${parsed}" || true
  if [[ "${field_code}" == "${KNOWN_ERROR_CODE}" && "${field_reason}" == "${KNOWN_ERROR_REASON}" ]]; then
    code="${KNOWN_ERROR_CODE}"
    reason="${KNOWN_ERROR_REASON}"
    # The operation id is only retained when it came from the matched error and
    # is a syntactically valid UUID; anything else is omitted rather than
    # guessed at.
    if [[ "${field_operation_id}" =~ ${UUID_REGEX} ]]; then
      operation_id="${field_operation_id}"
    fi
  fi

  printf '%s\t%s\t%s\n' "${code}" "${reason}" "${operation_id}"
}

# Persist the rendered summary. Diagnostics must never mask the failure they
# describe, so every error here is reported and swallowed.
write_failure_artifact() {
  local document="${1}"
  local target staged

  if [[ -z "${ARTIFACT_DIR:-}" ]]; then
    echo "Warning: ARTIFACT_DIR is unset; skipping the htpasswd failure diagnostics." >&2
    return 0
  fi

  target="${ARTIFACT_DIR}/${FAILURE_ARTIFACT_NAME}"
  staged="${WORK_DIR}/${FAILURE_ARTIFACT_NAME}"
  if ! printf '%s\n' "${document}" >"${staged}" 2>/dev/null; then
    echo "Warning: could not stage the htpasswd failure diagnostics." >&2
    return 0
  fi
  if ! mv -f "${staged}" "${target}" 2>/dev/null; then
    rm -f "${staged}" 2>/dev/null || true
    echo "Warning: could not write the htpasswd failure diagnostics to ARTIFACT_DIR." >&2
    return 0
  fi

  echo "Wrote the htpasswd failure diagnostics to ${target}"
  return 0
}

# Summarize a failed htpasswd user request without sending anything further.
record_post_failure() {
  local ordinal="${1}" status="${2}" duration="${3}" gap="${4}"
  local stdout_file="${5}" stderr_file="${6}"
  local code='' reason='' operation_id='' classification=''
  local requested_count='null' gap_value='null' document=''
  local restore_xtrace=false

  # Disable tracing: this path reads the API response, and a traced expansion
  # would copy it into the publicly retained Prow log.
  case "$-" in
    *x*)
      restore_xtrace=true
      set +x
      ;;
  esac

  # ocm prints the body of a >=400 response to stderr, so that is where the
  # structured error is. Older builds printed it to stdout; fall back to that
  # stream only when stderr carried nothing, which keeps a single stream as the
  # source of whatever gets classified.
  IFS=$'\t' read -r code reason operation_id < <(classify_response "${stderr_file}") || true
  if [[ "${code}" == "${UNKNOWN_VALUE}" && ! -s "${stderr_file}" ]]; then
    IFS=$'\t' read -r code reason operation_id < <(classify_response "${stdout_file}") || true
  fi
  classification="${UNKNOWN_VALUE}"
  if [[ "${code}" == "${KNOWN_ERROR_CODE}" ]]; then
    classification="${KNOWN_ERROR_CLASSIFICATION}"
  fi

  if [[ "${USER_COUNT}" =~ ^[0-9]+$ ]]; then
    requested_count="${USER_COUNT}"
  fi
  if [[ "${gap}" =~ ^[0-9]+$ ]]; then
    gap_value="${gap}"
  fi

  # Every interpolated value is either a counter computed here or an
  # allowlisted constant, so the rendered document is fully bounded.
  if ! document=$(jq -n \
    --arg step "osd-ccs-conf-idp-htpasswd-multi-users" \
    --arg classification "${classification}" \
    --arg code "${code}" \
    --arg reason "${reason}" \
    --arg operation_id "${operation_id}" \
    --argjson failed_ordinal "${ordinal}" \
    --argjson succeeded "$((ordinal - 1))" \
    --argjson requested "${requested_count}" \
    --argjson status "${status}" \
    --argjson duration "${duration}" \
    --argjson gap "${gap_value}" \
    '{
       schema_version: 1,
       step: $step,
       failed_request_ordinal: $failed_ordinal,
       succeeded_request_count: $succeeded,
       requested_user_count: $requested,
       exit_status: $status,
       failed_request_seconds: $duration,
       seconds_since_previous_success: $gap,
       classification: $classification,
       error_code: $code,
       error_reason: $reason
     }
     + (if $operation_id == "" then {} else {operation_id: $operation_id} end)' 2>/dev/null); then
    echo "Warning: could not render the htpasswd failure diagnostics." >&2
    document=""
  fi

  echo "Request ${ordinal} to add an htpasswd user failed with exit status ${status} (classification: ${classification})." >&2
  if [[ -n "${document}" ]]; then
    write_failure_artifact "${document}"
  fi

  if [[ "${restore_xtrace}" == true ]]; then
    set -x
  fi
  return 0
}

read_profile_file() {
  local file="${1}"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

# Log in
OCM_VERSION=$(ocm version)
SSO_CLIENT_ID=$(read_profile_file "sso-client-id")
SSO_CLIENT_SECRET=$(read_profile_file "sso-client-secret")
OCM_TOKEN=$(read_profile_file "ocm-token")
if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
  ocm login --url "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
elif [[ -n "${OCM_TOKEN}" ]]; then
  echo "Logging into ${OCM_LOGIN_ENV} with offline token using ocm cli ${OCM_VERSION}"
  ocm login --url "${OCM_LOGIN_ENV}" --token "${OCM_TOKEN}"
else
  echo "Cannot login! You need to securely supply SSO credentials or an ocm-token!"
  exit 1
fi

# Get the HTPasswd IDP ID
CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
IDP_ID=$(ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/identity_providers" --parameter search="type is 'HTPasswdIdentityProvider'" | jq -r '.items[].id' | head -n 1)
IDP_INFO=$(ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/identity_providers/${IDP_ID}")
# Generate mulitple users 
echo "Generate the mulitple users under ${IDP_INFO} the htpasswd idp ..."
users=""
STDOUT_FILE="${WORK_DIR}/response-stdout"
STDERR_FILE="${WORK_DIR}/response-stderr"
previous_success_seconds=""
# USER_COUNT is job configuration and is expanded unquoted into seq, so a value
# such as "2 3" makes seq step rather than count and the loop variable stops
# tracking how many requests were sent. Count the requests that were actually
# issued, and keep ${i} for the username it names.
request_count=0
for i in $(seq 1 ${USER_COUNT});
do
  username="testuser-${i}"
  password="HTPasswd_$(head /dev/urandom | tr -dc A-Za-z0-9 | head -c 6)"
  users+="${username}:${password},"
  payload=$(echo -e '{
    "username": "'${username}'",
    "password": "'${password}'"
  }')

  echo "Adding user ${username}"
  # Capture both streams so the failure path can classify the response: ocm
  # prints the body of a successful request to stdout and the body of a >=400
  # response to stderr. The request is still sent exactly once and its status
  # is still the status of the whole pipeline, as it was when the command ran
  # unredirected.
  post_status=0
  request_count=$((request_count + 1))
  request_started_seconds="${SECONDS}"
  echo "${payload}" | jq -c | ocm post "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}/identity_providers/${IDP_ID}/htpasswd_users" >"${STDOUT_FILE}" 2>"${STDERR_FILE}" || post_status=$?
  request_finished_seconds="${SECONDS}"
  # Both streams used to go straight to the step log; keep them there, on the
  # stream they came from. A failure to replay them must not hide the request
  # failure itself.
  cat "${STDOUT_FILE}" || true
  cat "${STDERR_FILE}" >&2 || true
  if [[ "${post_status}" -ne 0 ]]; then
    gap_seconds=""
    if [[ -n "${previous_success_seconds}" ]]; then
      gap_seconds=$((request_started_seconds - previous_success_seconds))
    fi
    record_post_failure "${request_count}" "${post_status}" \
      "$((request_finished_seconds - request_started_seconds))" "${gap_seconds}" \
      "${STDOUT_FILE}" "${STDERR_FILE}"
    exit "${post_status}"
  fi
  previous_success_seconds="${request_finished_seconds}"
done

# Store users in a shared file
echo "export USERS=${users}" > "${SHARED_DIR}/runtime_env"
