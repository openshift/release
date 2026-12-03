#!/bin/bash

set +x
set -euo pipefail

readonly RELEASE_CONTROLLER_API="${RELEASE_CONTROLLER_API:-https://amd64.ocp.releases.ci.openshift.org}"
readonly RELEASE_CONTROLLER_RETRIES="${RELEASE_CONTROLLER_RETRIES:-3}"
readonly RELEASE_CONTROLLER_RETRY_DELAY_SECONDS="${RELEASE_CONTROLLER_RETRY_DELAY_SECONDS:-2}"
readonly RELEASE_CONTROLLER_MAX_RETRY_DELAY_SECONDS="${RELEASE_CONTROLLER_MAX_RETRY_DELAY_SECONDS:-30}"
readonly RELEASE_CONTROLLER_MAX_RESPONSE_BYTES="${RELEASE_CONTROLLER_MAX_RESPONSE_BYTES:-10485760}"
readonly OCM_RESULT_SIZE=1
readonly OCM_LOGIN_TIMEOUT_SECONDS="${OCM_LOGIN_TIMEOUT_SECONDS:-30}"
readonly OCM_REQUEST_TIMEOUT_SECONDS="${OCM_REQUEST_TIMEOUT_SECONDS:-30}"
readonly OCM_RETRIES="${OCM_RETRIES:-3}"
readonly OCM_RETRY_DELAY_SECONDS="${OCM_RETRY_DELAY_SECONDS:-2}"
readonly OCM_LOGIN_ENV="${OCM_LOGIN_ENV:-production}"
readonly ROSA_CREDENTIALS_DIR="${ROSA_CREDENTIALS_DIR:-/etc/rosa-credentials}"
readonly SHARED_DIR="${SHARED_DIR:-/tmp}"

readonly STATE_FILE="${SHARED_DIR}/rosa-marketplace-release-state"
readonly OCP_VERSION_FILE="${SHARED_DIR}/rosa-marketplace-ocp-version"

WORK_DIR=""

cleanup() {
  if [[ -n "${WORK_DIR}" ]]; then
    rm -rf -- "${WORK_DIR}"
  fi
}

log() {
  printf '[rosa-marketplace-release-detect] %s\n' "$*"
}

fail() {
  log "ERROR: $*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

write_value() {
  local value="$1"
  local destination="$2"

  printf '%s\n' "${value}" > "${destination}"
}

set_wait_state() {
  local reason="$1"

  write_value "wait:${reason}" "${STATE_FILE}"
  log "No action: ${reason}"
}

validate_settings() {
  [[ "${RELEASE_CONTROLLER_API}" == https://* ]] || fail "RELEASE_CONTROLLER_API must use https://"
  [[ "${RELEASE_CONTROLLER_API}" != *'@'* ]] || fail "RELEASE_CONTROLLER_API must not contain userinfo"
  [[ "${RELEASE_CONTROLLER_API}" != *'?'* && "${RELEASE_CONTROLLER_API}" != *'#'* ]] \
    || fail "RELEASE_CONTROLLER_API must not contain a query or fragment"
  [[ "${RELEASE_CONTROLLER_RETRIES}" =~ ^[1-9][0-9]*$ ]] || fail "RELEASE_CONTROLLER_RETRIES must be a positive integer"
  [[ "${RELEASE_CONTROLLER_RETRY_DELAY_SECONDS}" =~ ^[0-9]+$ ]] || fail "RELEASE_CONTROLLER_RETRY_DELAY_SECONDS must be a non-negative integer"
  [[ "${RELEASE_CONTROLLER_MAX_RETRY_DELAY_SECONDS}" =~ ^[1-9][0-9]*$ ]] || fail "RELEASE_CONTROLLER_MAX_RETRY_DELAY_SECONDS must be a positive integer"
  [[ "${RELEASE_CONTROLLER_MAX_RESPONSE_BYTES}" =~ ^[1-9][0-9]*$ ]] || fail "RELEASE_CONTROLLER_MAX_RESPONSE_BYTES must be a positive integer"
  [[ "${OCM_REQUEST_TIMEOUT_SECONDS}" =~ ^[1-9][0-9]*$ ]] || fail "OCM_REQUEST_TIMEOUT_SECONDS must be a positive integer"
  [[ "${OCM_LOGIN_TIMEOUT_SECONDS}" =~ ^[1-9][0-9]*$ ]] || fail "OCM_LOGIN_TIMEOUT_SECONDS must be a positive integer"
  [[ "${OCM_RETRIES}" =~ ^[1-9][0-9]*$ ]] || fail "OCM_RETRIES must be a positive integer"
  [[ "${OCM_RETRY_DELAY_SECONDS}" =~ ^[0-9]+$ ]] || fail "OCM_RETRY_DELAY_SECONDS must be a non-negative integer"
  (( RELEASE_CONTROLLER_RETRY_DELAY_SECONDS <= RELEASE_CONTROLLER_MAX_RETRY_DELAY_SECONDS )) \
    || fail "RELEASE_CONTROLLER_RETRY_DELAY_SECONDS must not exceed RELEASE_CONTROLLER_MAX_RETRY_DELAY_SECONDS"
  case "${OCM_LOGIN_ENV}" in
    production|staging|integration)
      ;;
    *)
      fail "OCM_LOGIN_ENV must be production, staging, or integration"
      ;;
  esac

  mkdir -p "${SHARED_DIR}"
  require_command curl
  require_command mktemp
  require_command ocm
  require_command jq
  require_command timeout
  require_command sort
  require_command awk
  require_command rm
  require_command sleep
}

login_ocm() {
  local login_rc

  if [[ -s "${ROSA_CREDENTIALS_DIR}/sso-client-id" \
     && -s "${ROSA_CREDENTIALS_DIR}/sso-client-secret" ]]; then
    log "Logging into OCM ${OCM_LOGIN_ENV} with SSO credentials"
    timeout "${OCM_LOGIN_TIMEOUT_SECONDS}s" ocm login --url "${OCM_LOGIN_ENV}" \
      --client-id "$(<"${ROSA_CREDENTIALS_DIR}/sso-client-id")" \
      --client-secret "$(<"${ROSA_CREDENTIALS_DIR}/sso-client-secret")" \
      >/dev/null 2>&1 && { log "OCM login completed"; return 0; }
    login_rc=$?
  elif [[ -s "${ROSA_CREDENTIALS_DIR}/ocm-token" ]]; then
    log "Logging into OCM ${OCM_LOGIN_ENV} with an offline token"
    timeout "${OCM_LOGIN_TIMEOUT_SECONDS}s" ocm login --url "${OCM_LOGIN_ENV}" \
      --token "$(<"${ROSA_CREDENTIALS_DIR}/ocm-token")" \
      >/dev/null 2>&1 && { log "OCM login completed"; return 0; }
    login_rc=$?
  else
    fail "no OCM credentials found in ${ROSA_CREDENTIALS_DIR}"
  fi
  if (( login_rc == 124 )); then
    fail "OCM login timed out after ${OCM_LOGIN_TIMEOUT_SECONDS} seconds"
  fi
  fail "OCM login failed (exit code ${login_rc})"
}

http_get() {
  local url="$1"
  local destination="$2"
  local request_name="$3"
  local attempt=1
  local curl_rc=0
  local http_code=""
  local response_size=0
  local retry_delay="${RELEASE_CONTROLLER_RETRY_DELAY_SECONDS}"

  while (( attempt <= RELEASE_CONTROLLER_RETRIES )); do
    if http_code=$(curl \
      --silent \
      --show-error \
      --proto '=https' \
      --proto-redir '=https' \
      --location \
      --connect-timeout 10 \
      --max-time 30 \
      --max-filesize "${RELEASE_CONTROLLER_MAX_RESPONSE_BYTES}" \
      --output "${destination}" \
      --write-out '%{http_code}' \
      "${url}"); then
      curl_rc=0
    else
      curl_rc=$?
    fi

    if (( curl_rc == 0 )) && [[ -f "${destination}" ]]; then
      response_size=$(wc -c < "${destination}")
      if (( response_size > RELEASE_CONTROLLER_MAX_RESPONSE_BYTES )); then
        curl_rc=63
        http_code=""
        : > "${destination}"
      fi
    fi

    if (( curl_rc == 0 )) && [[ "${http_code}" == "200" ]]; then
      return 0
    fi

    if (( attempt == RELEASE_CONTROLLER_RETRIES )); then
      fail "${request_name} request failed after ${RELEASE_CONTROLLER_RETRIES} attempts (curl_rc=${curl_rc}, http_code=${http_code:-none})"
    fi

    log "${request_name} request failed (attempt ${attempt}/${RELEASE_CONTROLLER_RETRIES}); retrying"
    if (( retry_delay > 0 )); then
      sleep "${retry_delay}"
      retry_delay=$((retry_delay * 2))
      if (( retry_delay > RELEASE_CONTROLLER_MAX_RETRY_DELAY_SECONDS )); then
        retry_delay="${RELEASE_CONTROLLER_MAX_RETRY_DELAY_SECONDS}"
      fi
    fi
    attempt=$((attempt + 1))
  done
}

# List every X.Y with an accepted nightly payload, newest first.
discover_accepted_nightly_streams() {
  local accepted_file="$1"

  jq -r '
    if type != "object" then error("invalid accepted response") else
      to_entries[] | select(.key | test("^[0-9]+\\.[0-9]+\\.0-0\\.nightly$")) |
      if (.value | type) != "array" or any(.value[]; type != "string") then
        error("invalid accepted payloads")
      elif (.value | length) > 0 then
        .key | capture("^(?<major>[0-9]+)\\.(?<minor>[0-9]+)\\.") |
        "\(.major | tonumber)\t\(.minor | tonumber)"
      else empty end
    end
  ' "${accepted_file}" | sort -u | sort -k1,1nr -k2,2nr | awk '{print $1 "." $2}'
}

ocm_version_exists() {
  local response_file="$1"
  local ocp_version="$2"
  local result

  result=$(jq -er --arg ocp "${ocp_version}" '
    if type != "object" or (.items | type) != "array" or
       (.total | type) != "number" or (.total | floor) != .total or .total < 0 then
      error("invalid OCM response")
    elif .total == 0 then
      if (.items | length) == 0 then "missing" else error("items with zero total") end
    elif (.items | length) == 0 or (.items | length) > .total or
         any(.items[]; type != "object" or (.raw_id | type) != "string" or
             (.raw_id | startswith($ocp + ".") | not)) then
      error("invalid OCM version item")
    else "exists" end
  ' "${response_file}") || return 2
  [[ "${result}" == "exists" ]]
}

ocm_get_version() {
  local ocp_version="$1"
  local destination="$2"
  local attempt=1
  local retry_delay="${OCM_RETRY_DELAY_SECONDS}"
  local response_size

  while (( attempt <= OCM_RETRIES )); do
    if timeout "${OCM_REQUEST_TIMEOUT_SECONDS}s" ocm get \
      /api/clusters_mgmt/v1/versions \
      --parameter "search=rosa_enabled = 'true' AND raw_id like '${ocp_version}.%'" \
      --parameter "page=1" --parameter "size=${OCM_RESULT_SIZE}" \
      > "${destination}" 2>/dev/null
    then
      response_size=$(wc -c < "${destination}")
      (( response_size <= RELEASE_CONTROLLER_MAX_RESPONSE_BYTES )) \
        || fail "OCM version response for ${ocp_version} exceeds response limit"
      return 0
    fi
    if (( attempt == OCM_RETRIES )); then
      fail "failed to query ROSA-enabled OCM version ${ocp_version} after ${OCM_RETRIES} attempts"
    fi
    log "OCM version ${ocp_version} request failed (attempt ${attempt}/${OCM_RETRIES}); retrying"
    if (( retry_delay > 0 )); then
      sleep "${retry_delay}"
      retry_delay=$((retry_delay * 2))
    fi
    attempt=$((attempt + 1))
  done
}

main() {
  local accepted_file
  local accepted_versions
  local ocp_version=""
  local newest_missing=""
  local lookup_rc=0

  validate_settings
  rm -f -- "${STATE_FILE}" "${OCP_VERSION_FILE}"
  WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/rosa-marketplace-release-detect.XXXXXX") \
    || fail "failed to create temporary work directory"
  trap cleanup EXIT
  accepted_file="${WORK_DIR}/accepted-nightlies.json"
  mkdir -p "${WORK_DIR}/rosa"

  http_get "${RELEASE_CONTROLLER_API}/api/v1/releasestreams/accepted" \
    "${accepted_file}" "accepted-nightlies"
  accepted_versions=$(discover_accepted_nightly_streams "${accepted_file}") \
    || fail "invalid accepted OCP nightly response"
  if [[ -z "${accepted_versions}" ]]; then
    set_wait_state "ocp-release-unavailable"
    return 0
  fi

  login_ocm
  while IFS= read -r ocp_version; do
    log "Checking ROSA-enabled OCM version ${ocp_version}"
    ocm_get_version "${ocp_version}" "${WORK_DIR}/rosa/${ocp_version}.json"
    if ocm_version_exists "${WORK_DIR}/rosa/${ocp_version}.json" "${ocp_version}"; then
      continue
    else
      lookup_rc=$?
    fi
    (( lookup_rc == 1 )) || fail "invalid OCM version response for ${ocp_version}"
    newest_missing="${ocp_version}"
    break
  done <<< "${accepted_versions}"

  if [[ -n "${newest_missing}" ]]; then
    log "Accepted OCP nightly X.Y without a ROSA-enabled OCM version: ${newest_missing}"
    write_value "${newest_missing}" "${OCP_VERSION_FILE}"
    write_value "ready" "${STATE_FILE}"
    log "Detected newest missing OCP X.Y: ${newest_missing}"
    return 0
  fi
  set_wait_state "rosa-release-current"
}

main "$@"
