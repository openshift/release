#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

log() {
  printf '%s %s\n' "$(date --iso-8601=seconds)" "$*" >&2
}

read_profile_file() {
  local file="$1"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

is_supported_stream() {
  local candidate="$1" stream
  for stream in ${SUPPORTED_STREAMS}; do
    if [[ "${candidate}" == "${stream}" ]]; then
      return 0
    fi
  done
  return 1
}

set +x
sso_client_id="$(read_profile_file sso-client-id)"
sso_client_secret="$(read_profile_file sso-client-secret)"
rosa_token="$(read_profile_file ocm-token)"
if [[ -n "${sso_client_id}" && -n "${sso_client_secret}" ]]; then
  rosa login --env "${OCM_LOGIN_ENV}" --client-id "${sso_client_id}" --client-secret "${sso_client_secret}"
elif [[ -n "${rosa_token}" ]]; then
  rosa login --env "${OCM_LOGIN_ENV}" --token "${rosa_token}"
else
  log "ERROR: the cluster profile does not contain OCM credentials"
  exit 1
fi

if ! versions_json="$(rosa list versions --channel-group "${CHANNEL_GROUP}" --hosted-cp -o json)"; then
  log "ERROR: failed to fetch the ROSA HCP ${CHANNEL_GROUP} catalog"
  exit 1
fi

source_version=""
target_version=""
if [[ "${RELEASE_CONTROLLER_JOB}" == "true" ]]; then
  # Release-controller names verification runs <release tag>-<verify key>.
  # Both stable streams use this key and disable retries.
  if [[ ! "${PROW_JOB_ID:-}" =~ ^([0-9]+\.[0-9]+\.[0-9]+)-rosa-hcp-z-stream-upgrade$ ]]; then
    log "ERROR: expected a release-controller ProwJob ID in the form X.Y.Z-rosa-hcp-z-stream-upgrade"
    exit 1
  fi
  target_version="${BASH_REMATCH[1]}"
  target_stream="${target_version%.*}"
  if ! is_supported_stream "${target_stream}"; then
    log "ERROR: release-controller target ${target_version} is outside supported streams: ${SUPPORTED_STREAMS}"
    exit 1
  fi
  if ! jq -e --arg target "${target_version}" 'any(.[]; .enabled != false and .raw_id == $target)' <<<"${versions_json}" >/dev/null; then
    log "ERROR: target ${target_version} is not enabled in the ROSA HCP ${CHANNEL_GROUP} catalog"
    exit 1
  fi
  # Sort eligible sources alongside the target, then select the newest source
  # below it. Patches without an advertised edge are excluded before sorting.
  source_version="$(
    jq -r --arg prefix "${target_stream}." --arg target "${target_version}" '
      .[]
      | select(.enabled != false)
      | select((.available_upgrades // []) | index($target) != null)
      | .raw_id
      | strings
      | select(startswith($prefix) and test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
    ' <<<"${versions_json}" |
      { printf '%s\n' "${target_version}"; cat; } |
      sort -Vu |
      awk -v target="${target_version}" '$0 == target { print previous } { previous = $0 }'
  )"
  if [[ -z "${source_version}" ]]; then
    log "ERROR: no earlier enabled ROSA HCP patch in ${target_stream} advertises an upgrade to ${target_version}"
    exit 1
  fi
else
  # A rehearsal is not parameterized by release-controller. Select the newest
  # advertised supported edge so the same workflow remains directly testable.
  for stream in $(printf '%s\n' ${SUPPORTED_STREAMS} | sort -rV); do
    readarray -t candidates < <(
      jq -r --arg prefix "${stream}." '
        .[]
        | select(.enabled != false)
        | select(.raw_id | startswith($prefix))
        | select(.raw_id | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
        | .raw_id
      ' <<<"${versions_json}" | sort -rV
    )
    for candidate_source in "${candidates[@]}"; do
      candidate_target="$(
        jq -r --arg source "${candidate_source}" --arg prefix "${stream}." '
          .[]
          | select(.raw_id == $source)
          | (.available_upgrades // [])[]
          | select(startswith($prefix))
          | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
        ' <<<"${versions_json}" | sort -rV | head -1
      )"
      if [[ -n "${candidate_target}" ]]; then
        source_version="${candidate_source}"
        target_version="${candidate_target}"
        break 2
      fi
    done
  done
fi

if [[ ! "${source_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "${target_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  log "ERROR: no valid Z-stream upgrade pair was resolved"
  exit 1
fi
source_stream="$(cut -d'.' -f1,2 <<<"${source_version}")"
target_stream="$(cut -d'.' -f1,2 <<<"${target_version}")"
if [[ "${source_stream}" != "${target_stream}" ]]; then
  log "ERROR: release-controller supplied a cross-stream edge: ${source_version} -> ${target_version}"
  exit 1
fi
if ! is_supported_stream "${target_stream}"; then
  log "ERROR: release-controller target ${target_version} is outside supported streams: ${SUPPORTED_STREAMS}"
  exit 1
fi
if [[ "$(printf '%s\n%s\n' "${source_version}" "${target_version}" | sort -V | tail -n1)" != "${target_version}" || "${source_version}" == "${target_version}" ]]; then
  log "ERROR: target ${target_version} is not newer than source ${source_version}"
  exit 1
fi

catalog_has_source="$(jq -r --arg version "${source_version}" 'any(.[]; .enabled != false and .raw_id == $version)' <<<"${versions_json}")"
catalog_has_target="$(jq -r --arg version "${target_version}" 'any(.[]; .enabled != false and .raw_id == $version)' <<<"${versions_json}")"
upgrade_available="$(
  jq -r --arg source "${source_version}" --arg target "${target_version}" '
    any(.[];
      .enabled != false
      and .raw_id == $source
      and ((.available_upgrades // []) | index($target) != null)
    )
  ' <<<"${versions_json}"
)"
if [[ "${catalog_has_source}" != "true" || "${catalog_has_target}" != "true" || "${upgrade_available}" != "true" ]]; then
  log "ERROR: ROSA HCP does not advertise the enabled upgrade ${source_version} -> ${target_version}"
  exit 1
fi

printf '%s' "${source_version}" >"${SHARED_DIR}/z-stream-source-version"
printf '%s' "${target_version}" >"${SHARED_DIR}/z-stream-target-version"
jq -n \
  --arg source "${source_version}" \
  --arg target "${target_version}" \
  '{source: $source, target: $target}' \
  >"${ARTIFACT_DIR}/z-stream-upgrade-edge.json"
log "Resolved ROSA HCP Z-stream upgrade ${source_version} -> ${target_version}"
