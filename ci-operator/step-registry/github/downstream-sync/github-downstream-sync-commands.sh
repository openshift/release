#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# This step handles private-key material and several short-lived credentials.
# Disable inherited xtrace before any of them are read or constructed.
WAS_TRACING=false
[[ $- == *x* ]] && WAS_TRACING=true
set +x

# helper to make things more readable below
b64url() {
  openssl base64 -e \
    | tr '/+' '_-' \
    | tr -d '=' \
    | tr -d '\n'
}

# The registry step timeout is 900 seconds. All network retries share one
# monotonic deadline 840 seconds from startup, leaving 60 seconds for orderly
# failure. Preflight work (token exchange, clone, fetch, and branch discovery)
# is capped at 600 seconds, reserving the final 240 seconds for local merge
# work, push, and final GitHub API operations.
STEP_TIMEOUT_SECONDS=${STEP_TIMEOUT_SECONDS:-900}
WORKFLOW_SHUTDOWN_RESERVE_SECONDS=${WORKFLOW_SHUTDOWN_RESERVE_SECONDS:-60}
WORKFLOW_FINALIZATION_RESERVE_SECONDS=${WORKFLOW_FINALIZATION_RESERVE_SECONDS:-240}
RETRY_MAX_ATTEMPTS=${RETRY_MAX_ATTEMPTS:-3}
RETRY_INITIAL_DELAY_SECONDS=${RETRY_INITIAL_DELAY_SECONDS:-2}
CURL_CONNECT_TIMEOUT_SECONDS=${CURL_CONNECT_TIMEOUT_SECONDS:-10}
CURL_MAX_TIME_SECONDS=${CURL_MAX_TIME_SECONDS:-30}
GIT_COMMAND_TIMEOUT_SECONDS=${GIT_COMMAND_TIMEOUT_SECONDS:-120}
GIT_KILL_AFTER_SECONDS=${GIT_KILL_AFTER_SECONDS:-5}
MAX_RETRY_DELAY_SECONDS=999999999999999999

monotonic_seconds() {
  local uptime
  IFS=' ' read -r uptime _ < /proc/uptime
  printf '%s\n' "${uptime%%.*}"
}

if (( WORKFLOW_SHUTDOWN_RESERVE_SECONDS + WORKFLOW_FINALIZATION_RESERVE_SECONDS >= STEP_TIMEOUT_SECONDS )); then
  echo "Invalid retry budgets: reserves must be smaller than the ${STEP_TIMEOUT_SECONDS}s step timeout" >&2
  exit 2
fi

WORKFLOW_START_SECONDS=$(monotonic_seconds)
WORKFLOW_DEADLINE_SECONDS=$((WORKFLOW_START_SECONDS + STEP_TIMEOUT_SECONDS - WORKFLOW_SHUTDOWN_RESERVE_SECONDS))
PREFLIGHT_DEADLINE_SECONDS=$((WORKFLOW_DEADLINE_SECONDS - WORKFLOW_FINALIZATION_RESERVE_SECONDS))

remaining_seconds() {
  local deadline="$1"
  local now
  now=$(monotonic_seconds)
  if (( now >= deadline )); then
    return 1
  fi
  printf '%s\n' "$((deadline - now))"
}

sleep_before_retry() {
  local operation="$1" delay="$2" deadline="$3"
  local remaining normalized_delay
  if ! normalized_delay=$(normalize_decimal_seconds "${delay}"); then
    echo "${operation} cannot retry: invalid retry delay '${delay}'" >&2
    return 124
  fi
  delay=${normalized_delay}
  if ! remaining=$(remaining_seconds "${deadline}"); then
    echo "${operation} cannot retry: shared workflow retry deadline is exhausted" >&2
    return 124
  fi
  if (( delay >= remaining )); then
    echo "${operation} cannot honor a ${delay}s retry delay with only ${remaining}s left before the shared deadline" >&2
    return 124
  fi
  sleep "${delay}"
}

normalize_decimal_seconds() {
  local value="$1" normalized max_length
  [[ "${value}" =~ ^[0-9]+$ ]] || return 1

  # Strip leading zeroes before arithmetic so values such as 08 are never
  # interpreted as octal. Clamp values that do not fit the supported range.
  normalized=${value#"${value%%[!0]*}"}
  [[ -n "${normalized}" ]] || normalized=0
  max_length=${#MAX_RETRY_DELAY_SECONDS}
  if (( ${#normalized} > max_length )); then
    normalized=${MAX_RETRY_DELAY_SECONDS}
  fi
  printf '%s\n' "$((10#${normalized}))"
}

http_header_value() {
  local header_file="$1" header_name="$2"
  awk -v header_name="${header_name}" '
    BEGIN { IGNORECASE = 1 }
    {
      line = $0
      sub(/\r$/, "", line)
      if (index(tolower(line), tolower(header_name) ":") == 1) {
        sub(/^[^:]*:[[:space:]]*/, "", line)
        value = line
      }
    }
    END { if (value != "") print value }
  ' "${header_file}"
}

is_rate_limited_response() {
  local status="$1" header_file="$2"
  local retry_after remaining
  [[ "${status}" == "429" ]] && return 0
  [[ "${status}" == "403" ]] || return 1
  retry_after=$(http_header_value "${header_file}" "Retry-After")
  remaining=$(http_header_value "${header_file}" "X-RateLimit-Remaining")
  [[ -n "${retry_after}" || "${remaining}" == "0" ]]
}

is_transient_http_status() {
  local status="$1" header_file="$2"
  case "${status}" in
    408|500|502|503|504) return 0 ;;
    403|429) is_rate_limited_response "${status}" "${header_file}" ;;
    *) return 1 ;;
  esac
}

is_transient_curl_error() {
  # DNS, connection, timeout, TLS handshake, truncated transfer, and HTTP/2
  # transport errors. Certificate validation and authentication errors are
  # intentionally not retryable.
  case "$1" in
    5|6|7|16|18|28|35|52|55|56|92) return 0 ;;
    *) return 1 ;;
  esac
}

redact_output() {
  local output
  output=$(head -c 2048)
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    output=${output//"${GITHUB_TOKEN}"/[REDACTED]}
  fi
  if [[ -n "${GIT_AUTH_HEADER:-}" ]]; then
    output=${output//"${GIT_AUTH_HEADER}"/[REDACTED]}
  fi
  if [[ -n "${JWT:-}" ]]; then
    output=${output//"${JWT}"/[REDACTED]}
  fi
  printf '%s\n' "${output}" | sed -E 's#https://[^/@[:space:]]+(:[^/@[:space:]]+)?@#https://[REDACTED]@#g'
}

print_api_failure_details() {
  local response_file="$1" error_file="$2" suppress_response_body="${3:-false}"
  if [[ -s "${error_file}" ]]; then
    echo "curl diagnostic:" >&2
    redact_output < "${error_file}" >&2
  fi
  if [[ -s "${response_file}" ]]; then
    if [[ "${suppress_response_body}" == "true" ]]; then
      # Token-exchange responses contain a credential on success, including
      # partial success bodies left behind by curl transport failures. Never
      # read one into a shell variable or diagnostic stream: the credential is
      # not yet available to redact when curl fails before assignment.
      echo "GitHub response body suppressed because it may contain credentials" >&2
    else
      echo "GitHub response:" >&2
      redact_output < "${response_file}" >&2
    fi
  fi
}

request_method() {
  local method=GET previous="" argument
  for argument in "$@"; do
    if [[ "${previous}" == "request" ]]; then
      method=${argument^^}
      previous=""
      continue
    fi
    case "${argument}" in
      -X|--request) previous=request ;;
      --request=*) method=${argument#*=}; method=${method^^} ;;
      -d|--data|--data-raw|--data-binary|--data-urlencode)
        [[ "${method}" != "GET" ]] || method=POST
        ;;
    esac
  done
  printf '%s\n' "${method}"
}

retry_delay_from_headers() {
  local header_file="$1" fallback="$2"
  local retry_after reset_at now_epoch parsed
  retry_after=$(http_header_value "${header_file}" "Retry-After")
  if parsed=$(normalize_decimal_seconds "${retry_after}"); then
    printf '%s\n' "${parsed}"
    return
  fi
  if [[ -n "${retry_after}" ]] && parsed=$(date -d "${retry_after}" +%s 2>/dev/null); then
    now_epoch=$(date +%s)
    if [[ "${parsed}" == -* ]]; then
      printf '0\n'
    elif parsed=$(normalize_decimal_seconds "${parsed}"); then
      (( parsed > now_epoch )) && printf '%s\n' "$((parsed - now_epoch))" || printf '0\n'
    else
      printf '%s\n' "${fallback}"
    fi
    return
  fi
  reset_at=$(http_header_value "${header_file}" "X-RateLimit-Reset")
  if reset_at=$(normalize_decimal_seconds "${reset_at}"); then
    now_epoch=$(date +%s)
    (( reset_at > now_epoch )) && printf '%s\n' "$((reset_at - now_epoch))" || printf '0\n'
    return
  fi
  printf '%s\n' "${fallback}"
}

# Make a GitHub API request. Successful response bodies are written to stdout.
# POST is deliberately attempted only once: a transport failure can occur after
# GitHub committed the mutation, and replaying it could create duplicate PRs or
# comments. Safe methods retry only within the shared monotonic deadline. The
# authentication scheme and credential are written to a protected header file
# that curl reads with @file syntax, keeping the Authorization value out of argv.
github_api_request() {
  local operation="$1"
  local deadline="$2"
  local auth_scheme="$3"
  local auth_credential="$4"
  shift 4

  local suppress_response_body=false
  if [[ "${1:-}" == "--sensitive-response" ]]; then
    suppress_response_body=true
    shift
  fi

  local attempt curl_rc http_code http_detail delay method max_attempts remaining max_time connect_timeout
  local response_file error_file header_file auth_header_file
  response_file=$(mktemp)
  error_file=$(mktemp)
  header_file=$(mktemp)
  auth_header_file=$(umask 077; mktemp)
  chmod 600 "${auth_header_file}"
  case "${auth_scheme}" in
    Bearer|token) ;;
    *)
      echo "GitHub API operation '${operation}' has unsupported authentication scheme '${auth_scheme}'" >&2
      rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
      return 2
      ;;
  esac
  if [[ "${auth_credential}" == *$'\n'* || "${auth_credential}" == *$'\r'* ]]; then
    echo "GitHub API operation '${operation}' received an invalid authentication credential" >&2
    rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
    return 2
  fi
  printf 'Authorization: %s %s\n' "${auth_scheme}" "${auth_credential}" > "${auth_header_file}"
  auth_credential=
  delay=${RETRY_INITIAL_DELAY_SECONDS}
  method=$(request_method "$@")
  max_attempts=${RETRY_MAX_ATTEMPTS}
  [[ "${method}" != "POST" ]] || max_attempts=1

  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    : > "${response_file}"
    : > "${error_file}"
    : > "${header_file}"
    if ! remaining=$(remaining_seconds "${deadline}"); then
      echo "GitHub API operation '${operation}' cannot start: shared workflow retry deadline is exhausted" >&2
      rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
      return 124
    fi
    max_time=${CURL_MAX_TIME_SECONDS}
    (( max_time <= remaining )) || max_time=${remaining}
    connect_timeout=${CURL_CONNECT_TIMEOUT_SECONDS}
    (( connect_timeout <= max_time )) || connect_timeout=${max_time}
    curl_rc=0
    http_code=$(
      curl --disable --silent --show-error \
        --connect-timeout "${connect_timeout}" \
        --max-time "${max_time}" \
        --dump-header "${header_file}" \
        --output "${response_file}" \
        --write-out '%{http_code}' \
        --header "@${auth_header_file}" \
        "$@" 2>"${error_file}"
    ) || curl_rc=$?
    http_detail=""
    if [[ "${http_code}" =~ ^[0-9][0-9][0-9]$ ]]; then
      http_detail=" (HTTP ${http_code})"
    fi

    if [[ ${curl_rc} -eq 0 && "${http_code}" =~ ^2[0-9][0-9]$ ]]; then
      cat "${response_file}"
      rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
      return 0
    fi

    if [[ "${method}" == "POST" ]]; then
      if [[ ${curl_rc} -eq 0 ]]; then
        echo "GitHub API operation '${operation}' failed with HTTP ${http_code}; POST requests are not retried" >&2
        curl_rc=22
      else
        echo "GitHub API operation '${operation}' failed with curl exit ${curl_rc}${http_detail}; POST requests are not retried because the result may be ambiguous" >&2
      fi
      print_api_failure_details "${response_file}" "${error_file}" "${suppress_response_body}"
      rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
      return "${curl_rc}"
    fi

    if [[ ${curl_rc} -eq 0 ]] && is_transient_http_status "${http_code}" "${header_file}"; then
      if (( attempt == max_attempts )); then
        echo "GitHub API operation '${operation}' failed after ${attempt} attempts (last HTTP ${http_code})" >&2
        print_api_failure_details "${response_file}" "${error_file}" "${suppress_response_body}"
        rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
        return 22
      fi
      if is_rate_limited_response "${http_code}" "${header_file}"; then
        delay=$(retry_delay_from_headers "${header_file}" "${delay}")
      fi
      echo "GitHub API operation '${operation}' returned transient HTTP ${http_code} (attempt ${attempt}/${max_attempts}); retrying in ${delay}s" >&2
    elif [[ ${curl_rc} -ne 0 ]] && is_transient_curl_error "${curl_rc}"; then
      if (( attempt == max_attempts )); then
        echo "GitHub API operation '${operation}' failed after ${attempt} attempts (last curl exit ${curl_rc})" >&2
        print_api_failure_details "${response_file}" "${error_file}" "${suppress_response_body}"
        rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
        return "${curl_rc}"
      fi
      echo "GitHub API operation '${operation}' had a transient transport failure (attempt ${attempt}/${max_attempts}, curl exit ${curl_rc}); retrying in ${delay}s" >&2
    else
      if [[ ${curl_rc} -eq 0 ]]; then
        echo "GitHub API operation '${operation}' failed with HTTP ${http_code}; not retrying" >&2
        curl_rc=22
      else
        echo "GitHub API operation '${operation}' failed with curl exit ${curl_rc}; not retrying" >&2
      fi
      print_api_failure_details "${response_file}" "${error_file}" "${suppress_response_body}"
      rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
      return "${curl_rc}"
    fi

    if ! sleep_before_retry "GitHub API operation '${operation}'" "${delay}" "${deadline}"; then
      print_api_failure_details "${response_file}" "${error_file}" "${suppress_response_body}"
      rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
      return 124
    fi
    delay=$((delay * 2))
  done

  rm -f "${response_file}" "${error_file}" "${header_file}" "${auth_header_file}"
  return 1
}

# When RELEASE is empty and the job syncs openshift/ovn-kubernetes main, the
# payload release is the ocp promotion target of that branch's regular
# ci-operator configuration: the release main is currently tied to. The
# configuration is read with one unauthenticated HTTPS request to a fixed
# raw.githubusercontent.com path, before any credential is read. Redirects are
# refused and the response is bounded in time and size. The YAML is parsed
# line by line in bash (the step image has no YAML tool); nothing fetched is
# evaluated.
RELEASE_LOOKUP_REPO="openshift/ovn-kubernetes"
RELEASE_LOOKUP_BRANCH="main"
RELEASE_LOOKUP_CONFIG_URL="https://raw.githubusercontent.com/openshift/release/refs/heads/main/ci-operator/config/openshift/ovn-kubernetes/openshift-ovn-kubernetes-main.yaml"
RELEASE_LOOKUP_BUDGET_SECONDS=${RELEASE_LOOKUP_BUDGET_SECONDS:-90}
RELEASE_LOOKUP_MAX_TIME_SECONDS=${RELEASE_LOOKUP_MAX_TIME_SECONDS:-30}
RELEASE_LOOKUP_MAX_BYTES=${RELEASE_LOOKUP_MAX_BYTES:-1048576}
OCP_RELEASE_PATTERN='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

# Download the OVN main ci-operator configuration into the given file.
# Transient HTTP and transport failures are retried within the deadline using
# the same classification as the GitHub requests.
fetch_release_lookup_config() {
  local output_file="$1" deadline="$2"
  local attempt curl_rc http_code delay remaining max_time connect_timeout error_file header_file size
  error_file=$(mktemp)
  header_file=$(mktemp)
  delay=${RETRY_INITIAL_DELAY_SECONDS}

  for ((attempt = 1; attempt <= RETRY_MAX_ATTEMPTS; attempt++)); do
    : > "${output_file}"
    : > "${error_file}"
    : > "${header_file}"
    if ! remaining=$(remaining_seconds "${deadline}"); then
      echo "Release lookup request cannot start: its time budget is exhausted" >&2
      rm -f "${error_file}" "${header_file}"
      return 124
    fi
    max_time=${RELEASE_LOOKUP_MAX_TIME_SECONDS}
    (( max_time <= remaining )) || max_time=${remaining}
    connect_timeout=${CURL_CONNECT_TIMEOUT_SECONDS}
    (( connect_timeout <= max_time )) || connect_timeout=${max_time}
    curl_rc=0
    http_code=$(
      curl --disable --silent --show-error \
        --proto '=https' --max-redirs 0 \
        --connect-timeout "${connect_timeout}" \
        --max-time "${max_time}" \
        --max-filesize "${RELEASE_LOOKUP_MAX_BYTES}" \
        --dump-header "${header_file}" \
        --output "${output_file}" \
        --write-out '%{http_code}' \
        "${RELEASE_LOOKUP_CONFIG_URL}" 2>"${error_file}"
    ) || curl_rc=$?

    if [[ ${curl_rc} -eq 0 && "${http_code}" =~ ^2[0-9][0-9]$ ]]; then
      size=$(wc -c < "${output_file}")
      rm -f "${error_file}" "${header_file}"
      if (( size == 0 || size > RELEASE_LOOKUP_MAX_BYTES )); then
        echo "Release lookup response has ${size} bytes; expected 1 to ${RELEASE_LOOKUP_MAX_BYTES}" >&2
        return 1
      fi
      return 0
    fi

    if { [[ ${curl_rc} -eq 0 ]] && is_transient_http_status "${http_code}" "${header_file}"; } || \
      { [[ ${curl_rc} -ne 0 ]] && is_transient_curl_error "${curl_rc}"; }; then
      if (( attempt == RETRY_MAX_ATTEMPTS )); then
        echo "Release lookup request failed after ${attempt} attempts (last curl exit ${curl_rc}, HTTP ${http_code:-none})" >&2
        redact_output < "${error_file}" >&2
        redact_output < "${output_file}" >&2
        rm -f "${error_file}" "${header_file}"
        [[ ${curl_rc} -ne 0 ]] || curl_rc=22
        return "${curl_rc}"
      fi
      if [[ ${curl_rc} -eq 0 ]] && is_rate_limited_response "${http_code}" "${header_file}"; then
        delay=$(retry_delay_from_headers "${header_file}" "${delay}")
      fi
      echo "Release lookup request had a transient failure (attempt ${attempt}/${RETRY_MAX_ATTEMPTS}, curl exit ${curl_rc}, HTTP ${http_code:-none}); retrying in ${delay}s" >&2
    else
      echo "Release lookup request failed (curl exit ${curl_rc}, HTTP ${http_code:-none}); not retrying" >&2
      redact_output < "${error_file}" >&2
      redact_output < "${output_file}" >&2
      rm -f "${error_file}" "${header_file}"
      [[ ${curl_rc} -ne 0 ]] || curl_rc=22
      return "${curl_rc}"
    fi

    if ! sleep_before_retry "Release lookup request" "${delay}" "${deadline}"; then
      redact_output < "${error_file}" >&2
      redact_output < "${output_file}" >&2
      rm -f "${error_file}" "${header_file}"
      return 124
    fi
    delay=$((delay * 2))
  done

  rm -f "${error_file}" "${header_file}"
  return 1
}

# Print a single-line YAML scalar: double- or single-quoted without escapes or
# control characters, or a plain word. Fail on any other form.
decode_config_scalar() {
  local raw="$1"
  if [[ "${raw}" =~ ^\"([^\"\\[:cntrl:]]*)\"$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  elif [[ "${raw}" =~ ^\'([^\'[:cntrl:]]*)\'$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  elif [[ "${raw}" =~ ^[A-Za-z0-9._/-]+$ ]]; then
    printf '%s\n' "${raw}"
  else
    return 1
  fi
}

# Print one "namespace<TAB>name<TAB>disabled" line per promotion.to entry of a
# ci-operator configuration. determinize-ci-operator writes these files with a
# fixed block layout: "promotion:" at column 0, "  to:", entries starting with
# "  - " and entry keys indented by four spaces. Only that layout is accepted
# in the promotion stanza, and only the name, namespace and disabled values are
# read. An empty "promotion: {}" has no entries. Unquoted names that YAML would
# read as numbers are replaced by a marker that fails release validation.
promotion_targets_from_config_file() {
  local file="$1"
  local line rest key raw value seen_keys
  local in_promotion=false in_to=false seen_promotion=false seen_to=false entry_open=false
  local nested_allowed=false
  local promotion_key_spelling="^(\"promotion\"|'promotion')[[:space:]]*:|^promotion[[:space:]]+:"
  local namespace="" name="" disabled=false

  # read would silently drop NUL bytes, so a name such as "5<NUL>.2" could pass.
  if [[ "$(tr -d '\000' < "${file}" | wc -c)" != "$(wc -c < "${file}")" ]]; then
    echo "unsupported promotion layout: the configuration contains NUL bytes" >&2
    return 1
  fi

  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -n "${line}" ]] || continue
    # determinize-ci-operator writes no comments. Inside the promotion stanza a
    # comment could end the to list early, so it is rejected there.
    if [[ "${in_promotion}" == "true" && "${line}" =~ ^\ *# ]]; then
      echo "unsupported promotion layout: comment in the promotion stanza" >&2
      return 1
    fi
    if [[ "${line}" != " "* ]]; then
      # A tab-indented line, document marker or other non-key line would end
      # the stanza here and could hide a later target.
      if [[ "${in_promotion}" == "true" && ! "${line}" =~ ^[a-z_]+: ]]; then
        echo "unsupported promotion layout: unexpected line after the promotion stanza" >&2
        return 1
      fi
      if [[ "${entry_open}" == "true" ]]; then
        printf '%s\t%s\t%s\n' "${namespace}" "${name}" "${disabled}"
        entry_open=false
      fi
      in_promotion=false
      in_to=false
      if [[ "${line}" == "promotion:" || "${line}" == "promotion: {}" ]]; then
        if [[ "${seen_promotion}" == "true" ]]; then
          echo "unsupported promotion layout: more than one promotion stanza" >&2
          return 1
        fi
        if [[ "${line}" == "promotion:" ]]; then
          in_promotion=true
        fi
        seen_promotion=true
      elif [[ "${line}" == promotion:* ]]; then
        echo "unsupported promotion layout: promotion is not a block mapping" >&2
        return 1
      elif [[ "${line}" =~ ${promotion_key_spelling} ]]; then
        # YAML reads these as the promotion key too; skipping them could hide
        # a duplicate stanza that replaces the canonical one.
        echo "unsupported promotion layout: unsupported promotion key spelling" >&2
        return 1
      fi
      continue
    fi
    [[ "${in_promotion}" == "true" ]] || continue

    if [[ "${line}" == "  - "* ]]; then
      if [[ "${in_to}" != "true" ]]; then
        echo "unsupported promotion layout: list item outside promotion.to" >&2
        return 1
      fi
      if [[ "${entry_open}" == "true" ]]; then
        printf '%s\t%s\t%s\n' "${namespace}" "${name}" "${disabled}"
      fi
      entry_open=true
      namespace=""
      name=""
      disabled=false
      seen_keys=" "
      rest=${line:4}
    elif [[ "${line}" =~ ^\ \ [^\ ] ]]; then
      if [[ ! "${line}" =~ ^\ \ [a-z_]+: ]]; then
        echo "unsupported promotion layout: unexpected promotion line" >&2
        return 1
      fi
      if [[ "${entry_open}" == "true" ]]; then
        printf '%s\t%s\t%s\n' "${namespace}" "${name}" "${disabled}"
        entry_open=false
      fi
      in_to=false
      if [[ "${line}" == "  to:" ]]; then
        if [[ "${seen_to}" == "true" ]]; then
          echo "unsupported promotion layout: more than one promotion.to" >&2
          return 1
        fi
        in_to=true
        seen_to=true
        nested_allowed=false
      elif [[ "${line}" == "  to:"* ]]; then
        echo "unsupported promotion layout: promotion.to is not a block sequence" >&2
        return 1
      fi
      continue
    elif [[ "${line}" =~ ^\ \ \ \ [^\ -] ]]; then
      [[ "${in_to}" == "true" ]] || continue
      if [[ "${entry_open}" != "true" ]]; then
        echo "unsupported promotion layout: promotion.to content before its first entry" >&2
        return 1
      fi
      rest=${line:4}
    elif [[ "${line}" =~ ^\ (\ \ )?[^\ ] ]]; then
      echo "unsupported promotion layout: unexpected indentation" >&2
      return 1
    else
      # Deeper lines are nested values of an entry key without an inline value,
      # such as additional_images or excluded_images. After an inline value
      # they would continue a plain scalar (namespace: ocp followed by an
      # indented "x" is the namespace "ocp x"), so they are rejected.
      if [[ "${in_to}" == "true" && "${nested_allowed}" != "true" ]]; then
        echo "unsupported promotion layout: unexpected continuation line in promotion.to" >&2
        return 1
      fi
      continue
    fi

    if [[ ! "${rest}" =~ ^([a-z_]+):(\ (.*))?$ ]]; then
      echo "unsupported promotion layout: unexpected promotion.to entry line" >&2
      return 1
    fi
    key=${BASH_REMATCH[1]}
    raw=${BASH_REMATCH[3]}
    if [[ -n "${raw}" ]]; then
      nested_allowed=false
    else
      nested_allowed=true
    fi
    case "${key}" in
      name|namespace|disabled) ;;
      *) continue ;;
    esac
    if [[ "${seen_keys}" == *" ${key} "* ]]; then
      echo "unsupported promotion layout: repeated ${key} in a promotion.to entry" >&2
      return 1
    fi
    seen_keys+="${key} "
    case "${key}" in
      disabled)
        if [[ "${raw}" != "true" && "${raw}" != "false" ]]; then
          echo "unsupported promotion layout: disabled must be true or false" >&2
          return 1
        fi
        disabled=${raw}
        ;;
      name)
        if [[ "${raw}" =~ ^[-+]?[0-9_]*(\.[0-9_]*)?([eE][-+]?[0-9]+)?$ && "${raw}" =~ [0-9] ]]; then
          name="<unquoted number ${raw}>"
        elif value=$(decode_config_scalar "${raw}"); then
          name=${value}
        else
          echo "unsupported promotion layout: unsupported name value" >&2
          return 1
        fi
        ;;
      namespace)
        if ! value=$(decode_config_scalar "${raw}"); then
          echo "unsupported promotion layout: unsupported namespace value" >&2
          return 1
        fi
        namespace=${value}
        ;;
    esac
  done < "${file}"

  if [[ "${entry_open}" == "true" ]]; then
    printf '%s\t%s\t%s\n' "${namespace}" "${name}" "${disabled}"
  fi
}

# Read promotion targets on stdin and print the single enabled ocp X.Y release.
# Missing, malformed and ambiguous targets are errors: the release is never
# guessed from another namespace, a disabled target or a partial match.
select_ocp_promotion_release() {
  local config_name="$1"
  local line rest namespace name disabled
  local -a releases=()
  # Split each line on its two tabs explicitly: read with IFS=$'\t' would merge
  # empty fields because tab is IFS whitespace.
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -n "${line}" ]] || continue
    if [[ "${line}" != *$'\t'*$'\t'* || "${line}" == *$'\t'*$'\t'*$'\t'* ]]; then
      echo "❌ ERROR: ${config_name} has a malformed promotion target entry" >&2
      return 1
    fi
    namespace=${line%%$'\t'*}
    rest=${line#*$'\t'}
    name=${rest%%$'\t'*}
    disabled=${rest#*$'\t'}
    [[ "${namespace}" == "ocp" && "${disabled}" != "true" ]] || continue
    if [[ ! "${name}" =~ ${OCP_RELEASE_PATTERN} ]]; then
      echo "❌ ERROR: ocp promotion target '${name}' in ${config_name} is not an X.Y release" >&2
      return 1
    fi
    [[ " ${releases[*]} " == *" ${name} "* ]] || releases+=("${name}")
  done

  case ${#releases[@]} in
    1)
      printf '%s\n' "${releases[0]}"
      ;;
    0)
      echo "❌ ERROR: ${config_name} has no enabled ocp promotion target" >&2
      return 1
      ;;
    *)
      echo "❌ ERROR: ${config_name} has ambiguous ocp promotion targets: ${releases[*]}" >&2
      return 1
      ;;
  esac
}

# Print the payload release for openshift/ovn-kubernetes main from its regular
# ci-operator configuration. Other repositories and branches must set RELEASE.
resolve_release_from_ovn_main_config() {
  local config_name config_file targets rc deadline
  config_name="the ${RELEASE_LOOKUP_REPO}@${RELEASE_LOOKUP_BRANCH} ci-operator configuration"
  if [[ "${DOWNSTREAM_REPO}" != "${RELEASE_LOOKUP_REPO}" || "${DEFAULT_BRANCH}" != "${RELEASE_LOOKUP_BRANCH}" ]]; then
    echo "❌ ERROR: RELEASE must be set for ${DOWNSTREAM_REPO}@${DEFAULT_BRANCH}; it is only derived for ${RELEASE_LOOKUP_REPO}@${RELEASE_LOOKUP_BRANCH}" >&2
    return 1
  fi
  echo "🔎 RELEASE not set; reading the ocp promotion target from ${RELEASE_LOOKUP_CONFIG_URL}…" >&2

  deadline=$(( $(monotonic_seconds) + RELEASE_LOOKUP_BUDGET_SECONDS ))
  (( deadline <= PREFLIGHT_DEADLINE_SECONDS )) || deadline=${PREFLIGHT_DEADLINE_SECONDS}
  config_file=$(mktemp)
  rc=0
  fetch_release_lookup_config "${config_file}" "${deadline}" || rc=$?
  if (( rc != 0 )); then
    rm -f "${config_file}"
    echo "❌ ERROR: could not read ${config_name} from ${RELEASE_LOOKUP_CONFIG_URL}" >&2
    return "${rc}"
  fi
  if ! targets=$(promotion_targets_from_config_file "${config_file}"); then
    rm -f "${config_file}"
    echo "❌ ERROR: ${config_name} could not be parsed" >&2
    return 1
  fi
  rm -f "${config_file}"
  select_ocp_promotion_release "${config_name}" <<< "${targets}"
}

is_transient_git_error() {
  local output_file="$1"
  grep -Eqi \
    'Could not resolve host|Failed to connect|Connection timed out|Connection reset by peer|TLS connection was non-properly terminated|remote end hung up unexpectedly|early EOF|HTTP[/ ][^ ]* (408|429|500|502|503|504)|requested URL returned error: (408|429|500|502|503|504)|HTTP/2 stream .* was not closed cleanly|remote: (Internal Server Error|Service Unavailable)' \
    "${output_file}"
}

# Retry only known transient git transport failures. The optional cleanup path
# is used by clone so a partial destination never turns a retry into a false
# permanent failure.
retry_git() {
  local operation="$1"
  local cleanup_path="$2"
  local deadline="$3"
  shift 3

  local attempt git_rc delay output_file remaining command_timeout
  output_file=$(mktemp)
  delay=${RETRY_INITIAL_DELAY_SECONDS}

  for ((attempt = 1; attempt <= RETRY_MAX_ATTEMPTS; attempt++)); do
    if [[ -n "${cleanup_path}" ]]; then
      rm -rf -- "${cleanup_path}"
    fi
    : > "${output_file}"
    if ! remaining=$(remaining_seconds "${deadline}"); then
      echo "Git operation '${operation}' cannot start: shared workflow retry deadline is exhausted" >&2
      rm -f "${output_file}"
      return 124
    fi
    if (( remaining <= GIT_KILL_AFTER_SECONDS )); then
      echo "Git operation '${operation}' cannot start with only ${remaining}s left before the shared deadline" >&2
      rm -f "${output_file}"
      return 124
    fi
    command_timeout=${GIT_COMMAND_TIMEOUT_SECONDS}
    (( command_timeout + GIT_KILL_AFTER_SECONDS <= remaining )) || command_timeout=$((remaining - GIT_KILL_AFTER_SECONDS))
    git_rc=0
    timeout --kill-after="${GIT_KILL_AFTER_SECONDS}s" \
      "${command_timeout}s" "$@" >"${output_file}" 2>&1 || git_rc=$?

    if [[ ${git_rc} -eq 0 ]]; then
      redact_output < "${output_file}" >&2
      rm -f "${output_file}"
      return 0
    fi

    if [[ ${git_rc} -eq 124 || ${git_rc} -eq 137 ]] || is_transient_git_error "${output_file}"; then
      if (( attempt == RETRY_MAX_ATTEMPTS )); then
        redact_output < "${output_file}" >&2
        echo "Git operation '${operation}' failed after ${attempt} attempts (last exit ${git_rc})" >&2
        rm -f "${output_file}"
        return "${git_rc}"
      fi
      echo "Git operation '${operation}' had a transient failure (attempt ${attempt}/${RETRY_MAX_ATTEMPTS}); retrying in ${delay}s" >&2
    else
      redact_output < "${output_file}" >&2
      echo "Git operation '${operation}' failed with exit ${git_rc}; not retrying" >&2
      rm -f "${output_file}"
      return "${git_rc}"
    fi

    if ! sleep_before_retry "Git operation '${operation}'" "${delay}" "${deadline}"; then
      redact_output < "${output_file}" >&2
      rm -f "${output_file}"
      return 124
    fi
    delay=$((delay * 2))
  done
}

# Delete all remote branches whose names start with "d/s-merge".
# Any branch names passed as arguments are skipped (e.g. heads of open PRs).
delete_ds_merge_branches() {
  local skip_branches=("$@")
  local refs branch keep skip

  echo "🧹 Cleaning up d/s-merge branches…"
  refs=$(
    github_api_request "list downstream merge branches" "${PREFLIGHT_DEADLINE_SECONDS}" token "${GITHUB_TOKEN}" \
      "https://api.github.com/repos/${DOWNSTREAM_REPO}/git/matching-refs/heads/d/s-merge" |
      jq -r '.[].ref // empty' | sed 's|^refs/heads/||'
  )

  if [[ -z "${refs}" ]]; then
    echo "ℹ️  No d/s-merge branches found."
    return 0
  fi

  while IFS= read -r branch; do
    [[ -z "${branch}" ]] && continue
    skip=false
    for keep in "${skip_branches[@]}"; do
      if [[ "${branch}" == "${keep}" ]]; then
        skip=true
        break
      fi
    done
    if [[ "${skip}" == "true" ]]; then
      echo "⏭️  Skipping branch ${branch} (associated with open PR)"
      continue
    fi
    echo "🗑️  Deleting branch ${branch}…"
    github_api_request "delete downstream merge branch" "${PREFLIGHT_DEADLINE_SECONDS}" token "${GITHUB_TOKEN}" -X DELETE \
      "https://api.github.com/repos/${DOWNSTREAM_REPO}/git/refs/heads/${branch}" || true
  done <<< "${refs}"
}

# Resolve the payload release before any credential is read or GitHub write is
# attempted, so a missing, malformed or ambiguous source fails cleanly.
if [[ -z "${RELEASE:-}" ]]; then
  RELEASE_RC=0
  RELEASE=$(resolve_release_from_ovn_main_config) || RELEASE_RC=$?
  if (( RELEASE_RC != 0 )); then
    echo "❌ ERROR: could not determine RELEASE; no GitHub changes were made" >&2
    exit "${RELEASE_RC}"
  fi
  echo "✅ Using RELEASE ${RELEASE} from the ${DOWNSTREAM_REPO}@${DEFAULT_BRANCH} ocp promotion target"
fi

echo "🔐 Generating JWT…"
# create the JWT needed to get an app install token needed for API requests
# the token is short-lived and will expire after EXP below
NOW=$(date +%s)
EXP=$((NOW + 600))
HEADER=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
PAYLOAD=$(printf '{"iat":%d,"exp":%d,"iss":%d}' "$NOW" "$EXP" "$GITHUB_APP_ID" | b64url)
SIG_INPUT="$HEADER.$PAYLOAD"

echo "🖋 Signing JWT…"
SIGNATURE=$(
  printf '%s' "$SIG_INPUT" \
    | openssl dgst -sha256 -sign "$GITHUB_APP_PRIVATE_KEY_FILE" \
    | b64url
)
JWT="$HEADER.$PAYLOAD.$SIGNATURE"

echo "🔗 Exchanging JWT for installation token…"
INSTALLATION_ID=$(github_api_request "get app installation" "${PREFLIGHT_DEADLINE_SECONDS}" Bearer "${JWT}" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${DOWNSTREAM_REPO}/installation" | jq -r .id)
GITHUB_TOKEN=$(github_api_request "create installation token" "${PREFLIGHT_DEADLINE_SECONDS}" Bearer "${JWT}" --sensitive-response -H "Accept: application/vnd.github+json" -X POST \
    "https://api.github.com/app/installations/${INSTALLATION_ID}/access_tokens" | jq -r .token)
echo "✅ Received install token (ID: ${INSTALLATION_ID})"

# For backward compatibility, use DEFAULT_BRANCH for upstream if UPSTREAM_BRANCH not set
if [[ -z "${UPSTREAM_BRANCH:-}" ]]; then
  UPSTREAM_BRANCH="${DEFAULT_BRANCH}"
  echo "ℹ️  UPSTREAM_BRANCH not set, using DEFAULT_BRANCH (${DEFAULT_BRANCH}) for upstream"
fi

echo "📥 Cloning repo and setting up remotes…"
# get the repo
WORKDIR="$(mktemp -d)"
cd "$WORKDIR"
retry_git "clone downstream repository" repo "${PREFLIGHT_DEADLINE_SECONDS}" git clone --single-branch --branch "${DEFAULT_BRANCH}" "https://github.com/${DOWNSTREAM_REPO}" repo
cd repo
git remote add upstream "https://github.com/${UPSTREAM_REPO}"
retry_git "fetch upstream branch" "" "${PREFLIGHT_DEADLINE_SECONDS}" git fetch upstream "${UPSTREAM_BRANCH}"
retry_git "fetch downstream branch" "" "${PREFLIGHT_DEADLINE_SECONDS}" git fetch origin "${DEFAULT_BRANCH}"

echo "🔍 Checking for open downstream-merge PR…"
# check if a d/s merge PR is already open. This requires the PR titles to have the
# below format. As long as this automation is the one creating the PRs it will stay
# in this format. If something/someone else had created a d/s merge PR without this
# format, then we will still get a new one created with this script. Another person
# or process that uses this format is still ok and this automation will recognize it
# and exit early if there’s already an *open* d/s merge PR
OPEN_PR_INFO=$(
  github_api_request "list open downstream merge pull requests" "${PREFLIGHT_DEADLINE_SECONDS}" token "${GITHUB_TOKEN}" \
    "https://api.github.com/repos/${DOWNSTREAM_REPO}/pulls?state=open&base=${DEFAULT_BRANCH}&per_page=100&sort=created&direction=desc" |
    jq -r '.[] | select(.title|test("DownStream Merge \\[[0-9]{2}-[0-9]{2}-[0-9]{4}\\]")) | "\(.number)\t\(.head.ref)"'
)
OPEN_PR_NUMS=()
OPEN_PR_BRANCHES=()
while IFS=$'\t' read -r pr_num pr_branch; do
  [[ -z "${pr_num}" ]] && continue
  OPEN_PR_NUMS+=("${pr_num}")
  OPEN_PR_BRANCHES+=("${pr_branch}")
done <<< "${OPEN_PR_INFO}"

if [[ ${#OPEN_PR_NUMS[@]} -gt 0 ]]; then
  echo "ℹ️  Found open downstream-merge PR(s): ${OPEN_PR_NUMS[*]} (branches: ${OPEN_PR_BRANCHES[*]})"
  delete_ds_merge_branches "${OPEN_PR_BRANCHES[@]}"
  echo "ℹ️  Exiting without creating a new merge PR."
  exit 0
fi

# no open PRs: remove every leftover d/s-merge branch before creating a new one
delete_ds_merge_branches

echo "📊 Counting new commits upstream…"
# to save on overhead we don't need to open a new d/s merge PR until we have enough commits to bring in
NEW_COMMITS=$(git rev-list origin/"${DEFAULT_BRANCH}"..upstream/"${UPSTREAM_BRANCH}" --count)
echo "Found $NEW_COMMITS new commits upstream."
(( NEW_COMMITS < MIN_COMMITS )) && { echo "⚠️  Not enough commits (min=${MIN_COMMITS}); exiting."; exit 0; }

BRANCH="d/s-merge-$(date +%m-%d-%Y)"

echo "🌿 Creating merge branch ${BRANCH} and merging…"
# if we made it this far, we can create the merge and push the PR
git checkout -b "$BRANCH" origin/"${DEFAULT_BRANCH}"
# if there happens to be a merge conflict we can still push it and create a PR...
if ! git merge "upstream/${UPSTREAM_BRANCH}"; then
  echo "⚠️  Merge conflict detected"

  CONFLICTED_FILES=$(git diff --name-only --diff-filter=U)
  echo "Conflicted files:"
  echo "$CONFLICTED_FILES"

  # Capture conflict snippets before git add stages them away
  CONFLICT_SNIPPETS=""
  while IFS= read -r cfile; do
    snippet=$(grep -A5 -B2 '<<<<<<<\|=======\|>>>>>>>' "$cfile" | head -40)
    CONFLICT_SNIPPETS+=$'\n'"**\`${cfile}\`:**"$'\n'"\`\`\`diff"$'\n'"${snippet}"$'\n'"\`\`\`"$'\n'
  done <<< "$CONFLICTED_FILES"

  # Capture upstream commits that touched the conflicted files
  UPSTREAM_FILE_CONTEXT=""
  while IFS= read -r cfile; do
    file_log=$(git log --oneline origin/"${DEFAULT_BRANCH}"..upstream/"${UPSTREAM_BRANCH}" -- "$cfile")
    if [[ -n "$file_log" ]]; then
      UPSTREAM_FILE_CONTEXT+=$'\n'"**\`${cfile}\`:**"$'\n'"\`\`\`"$'\n'"${file_log}"$'\n'"\`\`\`"$'\n'
    fi
  done <<< "$CONFLICTED_FILES"

  MERGE_BASE=$(git merge-base origin/"${DEFAULT_BRANCH}" upstream/"${UPSTREAM_BRANCH}")
  COMPARE_URL="https://github.com/${UPSTREAM_REPO}/compare/${MERGE_BASE}...${UPSTREAM_BRANCH}"

  git add -A
  CONFLICT_MSG="Merge upstream/${UPSTREAM_BRANCH} into ${DEFAULT_BRANCH} with conflicts ($(date +%m-%d-%Y))

Conflicted files:
$CONFLICTED_FILES"
  git commit -m "$CONFLICT_MSG"
  CONFLICT=true
fi

# Post-merge module sync runs only on a clean merge.
# Repos with openshift/go.mod (OVN-Kubernetes) refresh that module and test annotations.
# Repos that set VENDOR_AFTER_MERGE (whereabouts) re-vendor the root module instead.
# A missing openshift/ module is a skip, not a failure.
if [[ "${CONFLICT:-false}" == "true" ]]; then
  echo "⚠️  Skipping post-merge module and test sync due to merge conflicts"
  echo "   These should be run manually after resolving conflicts"
elif [[ -f openshift/go.mod ]]; then
  echo "🔧 Syncing openshift/go.mod with upstream dependencies…"
  pushd openshift > /dev/null
  if go mod tidy; then
    popd > /dev/null
    # Check if there are any changes to commit
    if ! git diff --quiet openshift/go.mod openshift/go.sum; then
      echo "   📝 Changes detected in openshift/go.mod, committing…"
      git add openshift/go.mod openshift/go.sum
      git commit -m "sync openshift/go.mod with upstream dependencies

- go mod tidy

Automated sync after downstream merge to keep openshift/go.mod
in sync with transitive dependencies from go-controller and test/e2e."
      echo "   ✅ openshift/go.mod synced successfully"
      GO_MOD_SYNCED=true
    else
      echo "   ℹ️  No changes needed in openshift/go.mod"
    fi
  else
    popd > /dev/null
    echo "   ⚠️  go mod tidy failed in openshift/"
    GO_MOD_FAILED=true
  fi

  if [[ "${GO_MOD_FAILED:-false}" != "true" ]]; then
    echo "🧪 Syncing test annotations with upstream changes…"
    pushd openshift > /dev/null
    if go mod vendor; then
      popd > /dev/null
      if ./openshift/hack/update-tests-annotation.sh; then
        if ! git diff --quiet openshift/test/generated/zz_generated.annotations.go; then
          echo "   📝 Changes detected in test annotations, committing…"
          git add openshift/test/generated/zz_generated.annotations.go
          git commit -m "sync test annotations with upstream changes

- go mod vendor
- ./openshift/hack/update-tests-annotation.sh

Automated sync after downstream merge to keep test annotations
in sync with upstream test modifications and rules.go changes."
          echo "   ✅ Test annotations synced successfully"
          TEST_ANNOTATIONS_SYNCED=true
        else
          echo "   ℹ️  No changes needed in test annotations"
        fi

        # Validate test lists after successful annotation sync
        echo "🔍 Validating test lists…"
        set +e
        VALIDATION_OUTPUT=$(./openshift/hack/validate-test-lists.sh 2>&1)
        VALIDATION_EXIT=$?
        set -e
        if [[ $VALIDATION_EXIT -eq 1 ]]; then
          echo "   ⚠️  Test list validation failed"
          TEST_LIST_MISMATCH=true

          ORPHANED_TESTS=$(echo "$VALIDATION_OUTPUT" | sed -n '/ORPHANED_TESTS_START/,/ORPHANED_TESTS_END/p' | sed '1d;$d') || true
          NEW_TESTS=$(echo "$VALIDATION_OUTPUT" | sed -n '/NEW_TESTS_START/,/NEW_TESTS_END/p' | sed '1d;$d') || true
        elif [[ $VALIDATION_EXIT -ne 0 ]]; then
          printf '%s\n' "$VALIDATION_OUTPUT" >&2
          echo "   ⚠️  Test validation script failed unexpectedly (exit $VALIDATION_EXIT)"
          TEST_VALIDATION_FAILED=true
        fi
      else
        echo "   ⚠️  Test annotation sync failed"
        TEST_ANNOTATIONS_FAILED=true
      fi
    else
      popd > /dev/null
      echo "   ⚠️  Test annotation sync failed"
      TEST_ANNOTATIONS_FAILED=true
    fi
  fi
else
  echo "ℹ️  No openshift/go.mod; skipping OpenShift test-extension sync"
fi

if [[ "${CONFLICT:-false}" != "true" && "${VENDOR_AFTER_MERGE:-false}" == "true" ]]; then
  echo "📦 Vendoring module dependencies…"
  # Downstream commits vendor/ after upstream dropped it. If the merge
  # restores an ignore rule, git add would silently drop the tree.
  if git check-ignore -q -- vendor; then
    echo "   ⚠️  vendor/ is gitignored; refusing to open a PR without it"
    VENDOR_IGNORED=true
  elif go mod tidy && go mod vendor; then
    git add -A -- go.mod go.sum vendor
    if ! git diff --cached --quiet; then
      echo "   📝 Changes detected in go.mod, go.sum, or vendor/, committing…"
      git commit -m "sync vendor with upstream dependencies

- go mod tidy
- go mod vendor

Automated sync after downstream merge. Downstream image builds use -mod vendor."
      echo "   ✅ vendor synced successfully"
      VENDOR_SYNCED=true
    else
      echo "   ℹ️  No changes needed in go.mod, go.sum, or vendor/"
    fi
  else
    echo "   ⚠️  go mod tidy or go mod vendor failed"
    VENDOR_FAILED=true
  fi

  echo "🔎 Comparing go.mod Go version with OpenShift builder tags…"
  GO_VERSION=$(awk '/^go / { print $2; exit }' go.mod)
  GO_MM=$(printf '%s' "${GO_VERSION}" | cut -d. -f1,2)
  BUILDER_FILES=(.ci-operator.yaml Dockerfile.openshift)
  if [[ -f Dockerfile.test.openshift ]]; then
    BUILDER_FILES+=(Dockerfile.test.openshift)
  fi
  MISMATCHED_BUILDER_FILES=""
  if [[ -z "${GO_MM}" || "${GO_MM}" != *.* ]]; then
    echo "   ⚠️  Could not parse a Go version from go.mod"
    GO_BUILDER_MISMATCH=true
    MISMATCHED_BUILDER_FILES=$(printf '%s\n' "${BUILDER_FILES[@]}")
  else
    for bfile in "${BUILDER_FILES[@]}"; do
      if [[ ! -f "${bfile}" ]] || ! grep -Eq "golang-${GO_MM}([^0-9]|$)" "${bfile}"; then
        echo "   ⚠️  ${bfile} does not reference golang-${GO_MM} (go.mod has go ${GO_VERSION})"
        MISMATCHED_BUILDER_FILES+="${bfile}"$'\n'
        GO_BUILDER_MISMATCH=true
      fi
    done
  fi
  MISMATCHED_BUILDER_FILES="${MISMATCHED_BUILDER_FILES%$'\n'}"
  if [[ "${GO_BUILDER_MISMATCH:-false}" != "true" ]]; then
    echo "   ✅ Builder tags match go ${GO_VERSION}"
  fi
fi

manual_resolution_required() {
  [[ "${CONFLICT:-false}" == "true" || \
     "${GO_MOD_FAILED:-false}" == "true" || \
     "${TEST_ANNOTATIONS_FAILED:-false}" == "true" || \
     "${TEST_LIST_MISMATCH:-false}" == "true" || \
     "${TEST_VALIDATION_FAILED:-false}" == "true" || \
     "${VENDOR_FAILED:-false}" == "true" || \
     "${VENDOR_IGNORED:-false}" == "true" || \
     "${GO_BUILDER_MISMATCH:-false}" == "true" ]]
}

echo "📤 Pushing branch to origin…"
GIT_AUTH_HEADER=$(printf 'x-access-token:%s' "${GITHUB_TOKEN}" | openssl base64 -A)
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0=http.extraHeader \
GIT_CONFIG_VALUE_0="Authorization: Basic ${GIT_AUTH_HEADER}" \
  retry_git "push downstream merge branch" "" "${WORKFLOW_DEADLINE_SECONDS}" git push origin "$BRANCH"

echo "✏️  Opening Pull Request…"
PR_TITLE="NO-JIRA: DownStream Merge [$(date +%m-%d-%Y)]"
PR_BODY="Automated merge of upstream/${UPSTREAM_BRANCH} → ${DEFAULT_BRANCH}."
if [[ "${GO_MOD_SYNCED:-false}" == "true" ]]; then
  PR_BODY="${PR_BODY}"$'\n\n'"**Note:** This PR includes an automated sync of \`openshift/go.mod\` with upstream dependencies (\`go mod tidy\`)."
fi
if [[ "${TEST_ANNOTATIONS_SYNCED:-false}" == "true" ]]; then
  PR_BODY="${PR_BODY}"$'\n\n'"**Note:** This PR includes an automated sync of test annotations with upstream test changes (\`go mod vendor\` + \`update-tests-annotation.sh\`)."
fi
if [[ "${VENDOR_SYNCED:-false}" == "true" ]]; then
  PR_BODY="${PR_BODY}"$'\n\n'"**Note:** This PR includes an automated sync of \`vendor/\` (\`go mod tidy\` and \`go mod vendor\`)."
fi
if [[ "${CONFLICT:-false}" == "true" ]]; then
  PR_BODY="${PR_BODY}"$'\n\n'"**⚠️  Merge Conflicts Detected**"$'\n\n'"The following files have conflicts:"$'\n\n'"<details><summary>Click to expand conflicted files</summary>"$'\n\n'"<pre>${CONFLICTED_FILES}</pre></details>"
  if [[ -n "${CONFLICT_SNIPPETS:-}" ]]; then
    PR_BODY="${PR_BODY}"$'\n\n'"**Conflict details:**"$'\n\n'"<details><summary>Click to expand conflict markers</summary>"$'\n'"${CONFLICT_SNIPPETS}"$'\n'"</details>"
  fi
  if [[ -n "${UPSTREAM_FILE_CONTEXT:-}" ]]; then
    PR_BODY="${PR_BODY}"$'\n\n'"**Upstream commits that touched conflicted files:**"$'\n\n'"<details><summary>Click to expand</summary>"$'\n'"${UPSTREAM_FILE_CONTEXT}"$'\n'"</details>"
  fi
  PR_BODY="${PR_BODY}"$'\n\n'"[View full upstream diff](${COMPARE_URL})"
  PR_BODY="${PR_BODY}"$'\n\n'"**Automated steps skipped due to conflicts:**"
  if [[ -f openshift/go.mod ]]; then
    PR_BODY="${PR_BODY}"$'\n'"- \`cd openshift && go mod tidy\`"
    PR_BODY="${PR_BODY}"$'\n'"- \`go mod vendor && ./openshift/hack/update-tests-annotation.sh\`"
    PR_BODY="${PR_BODY}"$'\n'"- \`./openshift/hack/validate-test-lists.sh\`"
  elif [[ "${VENDOR_AFTER_MERGE:-false}" == "true" ]]; then
    PR_BODY="${PR_BODY}"$'\n'"- \`go mod tidy && go mod vendor\`"
    PR_BODY="${PR_BODY}"$'\n'"- Go builder tag check against \`.ci-operator.yaml\`, \`Dockerfile.openshift\`, and \`Dockerfile.test.openshift\`"
  fi
  PR_BODY="${PR_BODY}"$'\n\n'"**Resolution steps:**"
  PR_BODY="${PR_BODY}"$'\n'"\`\`\`bash"
  PR_BODY="${PR_BODY}"$'\n'"git clone https://github.com/${DOWNSTREAM_REPO} && cd \$(basename ${DOWNSTREAM_REPO})"
  PR_BODY="${PR_BODY}"$'\n'"git checkout ${BRANCH}"
  PR_BODY="${PR_BODY}"$'\n'"# resolve conflicts in the files listed above, then:"
  PR_BODY="${PR_BODY}"$'\n'"git add <resolved-files> && git commit"
  if [[ -f openshift/go.mod ]]; then
    PR_BODY="${PR_BODY}"$'\n'"cd openshift && go mod tidy && cd .."
    PR_BODY="${PR_BODY}"$'\n'"go mod vendor && ./openshift/hack/update-tests-annotation.sh"
    PR_BODY="${PR_BODY}"$'\n'"./openshift/hack/validate-test-lists.sh"
  elif [[ "${VENDOR_AFTER_MERGE:-false}" == "true" ]]; then
    PR_BODY="${PR_BODY}"$'\n'"# Keep vendor/ tracked if upstream gitignores it."
    PR_BODY="${PR_BODY}"$'\n'"go mod tidy && go mod vendor"
    PR_BODY="${PR_BODY}"$'\n'"git add go.mod go.sum vendor && git commit -m 'sync vendor'"
    PR_BODY="${PR_BODY}"$'\n'"# If go.mod's go version does not match the builder tags, bump these"
    PR_BODY="${PR_BODY}"$'\n'"# files to an existing OpenShift builder tag. Do not invent a tag:"
    PR_BODY="${PR_BODY}"$'\n'"#   .ci-operator.yaml  Dockerfile.openshift  Dockerfile.test.openshift"
  fi
  PR_BODY="${PR_BODY}"$'\n'"git push origin ${BRANCH}"
  PR_BODY="${PR_BODY}"$'\n'"\`\`\`"
fi
if [[ "${VENDOR_IGNORED:-false}" == "true" ]]; then
  PR_BODY="${PR_BODY}"$'\n\n'"**⚠️  vendor/ is gitignored**"$'\n\n'"Downstream image builds use \`-mod vendor\`. Restore the carry that stops ignoring \`vendor/\` in \`.gitignore\`, then run \`go mod tidy && go mod vendor\` and commit \`vendor/\`."
fi
if [[ "${VENDOR_FAILED:-false}" == "true" ]]; then
  PR_BODY="${PR_BODY}"$'\n\n'"**⚠️  Vendoring failed**"$'\n\n'"Run \`go mod tidy && go mod vendor\` and commit \`go.mod\`, \`go.sum\`, and \`vendor/\`."
fi
if [[ "${GO_BUILDER_MISMATCH:-false}" == "true" ]]; then
  PR_BODY="${PR_BODY}"$'\n\n'"**⚠️  Go builder image tags do not match go.mod**"$'\n\n'"\`go.mod\` requests Go \`${GO_VERSION:-unknown}\`. Update these files to an existing OpenShift builder tag for that Go release. This job does not choose the tag:"$'\n\n'"<pre>${MISMATCHED_BUILDER_FILES}</pre>"
fi
if [[ "${TEST_LIST_MISMATCH:-false}" == "true" ]]; then
  PR_BODY="${PR_BODY}"$'\n\n'"**⚠️  Test List Validation Failed**"
  if [[ -n "${ORPHANED_TESTS:-}" ]]; then
    PR_BODY="${PR_BODY}"$'\n\n'"Orphaned tests (in tests.go but don't exist anymore):"$'\n\n'"<details><summary>Click to expand</summary>"$'\n\n'"<pre>${ORPHANED_TESTS}</pre></details>"
  fi
  if [[ -n "${NEW_TESTS:-}" ]]; then
    PR_BODY="${PR_BODY}"$'\n\n'"New tests (exist but not in tests.go):"$'\n\n'"<details><summary>Click to expand</summary>"$'\n\n'"<pre>${NEW_TESTS}</pre></details>"
  fi
fi
# Make it a draft if we detected conflicts or post-merge failures (keeps Prow from auto-running presubmits).
DRAFT=$( manual_resolution_required && echo true || echo false )
# Build the PR JSON $PAYLOAD
PAYLOAD=$(
  jq -nc \
    --arg title     "$PR_TITLE" \
    --arg head      "$BRANCH" \
    --arg base      "$DEFAULT_BRANCH" \
    --arg body      "$PR_BODY" \
    --argjson draft "$DRAFT" \
    '{title: $title, head: $head, base: $base, body: $body, draft: $draft}'
)

PR_NUM=$(
  github_api_request "create downstream merge pull request" "${WORKFLOW_DEADLINE_SECONDS}" \
    token "${GITHUB_TOKEN}" \
    -H "Content-Type: application/json" \
    -X POST \
    -d "$PAYLOAD" \
    "https://api.github.com/repos/${DOWNSTREAM_REPO}/pulls" \
  | jq -r .number
)
if [[ -z "$PR_NUM" || "$PR_NUM" == "null" ]]; then
  echo "❌ ERROR: failed to create PR" >&2
  exit 1
fi
echo "🔖 Opened PR #${PR_NUM}"

if manual_resolution_required; then
  FAILURES=()

  [[ "${CONFLICT:-false}" == "true" ]] && FAILURES+=("CONFLICT")
  [[ "${GO_MOD_FAILED:-false}" == "true" ]] && FAILURES+=("GO MOD FAILED")
  [[ "${TEST_ANNOTATIONS_FAILED:-false}" == "true" ]] && FAILURES+=("TEST ANNOTATIONS FAILED")
  [[ "${TEST_LIST_MISMATCH:-false}" == "true" ]] && FAILURES+=("TEST LIST MISMATCH")
  [[ "${TEST_VALIDATION_FAILED:-false}" == "true" ]] && FAILURES+=("TEST VALIDATION FAILED")
  [[ "${VENDOR_FAILED:-false}" == "true" ]] && FAILURES+=("VENDOR FAILED")
  [[ "${VENDOR_IGNORED:-false}" == "true" ]] && FAILURES+=("VENDOR IGNORED")
  [[ "${GO_BUILDER_MISMATCH:-false}" == "true" ]] && FAILURES+=("GO BUILDER MISMATCH")

  TITLE_PREFIX="${FAILURES[0]}"
  for failure in "${FAILURES[@]:1}"; do
    TITLE_PREFIX+=" + ${failure}"
  done

  HOLD_BODY="/hold"$'\n'"**Resolution required — see PR description for full details.**"$'\n'
  HOLD_BODY+=$'\n'"**Steps:**"
  [[ "${CONFLICT:-false}" == "true" ]] && HOLD_BODY+=$'\n'"1. Resolve merge conflicts in: ${CONFLICTED_FILES//$'\n'/, }"
  [[ "${GO_MOD_FAILED:-false}" == "true" ]] && HOLD_BODY+=$'\n'"1. Run: \`cd openshift && go mod tidy\`"
  [[ "${TEST_ANNOTATIONS_FAILED:-false}" == "true" ]] && HOLD_BODY+=$'\n'"1. Run: \`go mod vendor && ./openshift/hack/update-tests-annotation.sh\`"
  [[ "${TEST_LIST_MISMATCH:-false}" == "true" ]] && HOLD_BODY+=$'\n'"1. Update \`openshift/test/tests.go\` with orphaned/new tests"
  [[ "${TEST_VALIDATION_FAILED:-false}" == "true" ]] && HOLD_BODY+=$'\n'"1. Check validation script output for errors"
  [[ "${VENDOR_FAILED:-false}" == "true" ]] && HOLD_BODY+=$'\n'"1. Run: \`go mod tidy && go mod vendor\` and commit \`go.mod\`, \`go.sum\`, and \`vendor/\`"
  [[ "${VENDOR_IGNORED:-false}" == "true" ]] && HOLD_BODY+=$'\n'"1. Stop ignoring \`vendor/\` in \`.gitignore\`, then run \`go mod tidy && go mod vendor\`"
  [[ "${GO_BUILDER_MISMATCH:-false}" == "true" ]] && HOLD_BODY+=$'\n'"1. Bump the OpenShift builder golang tags in: ${MISMATCHED_BUILDER_FILES//$'\n'/, }"
  HOLD_BODY+=$'\n'"1. Mark PR as ready for review"
  HOLD_BODY+=$'\n'"1. \`/unhold\`"

  echo "🚨 ${TITLE_PREFIX}, holding PR #${PR_NUM}"
  NEW_TITLE="${TITLE_PREFIX}! ${PR_TITLE}"
  TITLE_PAYLOAD=$(jq -nc --arg title "$NEW_TITLE" '{title: $title}')
  github_api_request "mark downstream merge pull request" "${WORKFLOW_DEADLINE_SECONDS}" token "${GITHUB_TOKEN}" -X PATCH -d "$TITLE_PAYLOAD" \
    "https://api.github.com/repos/${DOWNSTREAM_REPO}/pulls/${PR_NUM}"
  COMMENT_PAYLOAD=$(jq -nc --arg body "$HOLD_BODY" '{body: $body}')
  github_api_request "hold downstream merge pull request" "${WORKFLOW_DEADLINE_SECONDS}" token "${GITHUB_TOKEN}" -X POST -d "$COMMENT_PAYLOAD" \
    "https://api.github.com/repos/${DOWNSTREAM_REPO}/issues/${PR_NUM}/comments"
  echo "⚠️  PR #${PR_NUM} held for manual resolution"
  exit 1
else
  echo "💬 Posting payload commands and pipeline required…"
  COMMENT_BODY="/payload ${RELEASE} ci blocking
/payload ${RELEASE} nightly blocking
/pipeline required"
  COMMENT_PAYLOAD=$(jq -nc --arg body "$COMMENT_BODY" '{body: $body}')
  github_api_request "trigger downstream merge pull request tests" "${WORKFLOW_DEADLINE_SECONDS}" token "${GITHUB_TOKEN}" -X POST \
       -d "$COMMENT_PAYLOAD" \
       "https://api.github.com/repos/${DOWNSTREAM_REPO}/issues/${PR_NUM}/comments"
fi

# Credentials are no longer needed. Clear them before restoring inherited
# tracing so no later command can accidentally expand them into the log.
JWT=
GITHUB_TOKEN=
GIT_AUTH_HEADER=
if [[ "${WAS_TRACING}" == "true" ]]; then
  set -x
fi
echo "✅ Merge succeeded; PR #${PR_NUM} created."
