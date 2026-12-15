#!/bin/bash

set -euo pipefail

log() {
  printf '%s %s\n' "$(date --iso-8601=seconds)" "$*" >&2
}

read_profile_file() {
  local file="$1"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

if [[ "${HOSTED_CP}" != "true" ]]; then
  log "ERROR: minimum-version discovery currently supports ROSA HCP only"
  exit 1
fi

# Keep tracing disabled while credentials are read and used.
set +x
sso_client_id="$(read_profile_file sso-client-id)"
sso_client_secret="$(read_profile_file sso-client-secret)"
rosa_token="$(read_profile_file ocm-token)"

if [[ -n "${sso_client_id}" && -n "${sso_client_secret}" ]]; then
  log "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
  rosa login --env "${OCM_LOGIN_ENV}" --client-id "${sso_client_id}" --client-secret "${sso_client_secret}"
elif [[ -n "${rosa_token}" ]]; then
  log "Logging into ${OCM_LOGIN_ENV} with an offline token"
  rosa login --env "${OCM_LOGIN_ENV}" --token "${rosa_token}"
else
  log "ERROR: the cluster profile does not contain OCM credentials"
  exit 1
fi

if [[ "${CHANNEL_GROUP}" != "stable" && "${CHANNEL_GROUP}" != "eus" ]]; then
  log "ERROR: unsupported minimum-version channel group '${CHANNEL_GROUP}'; expected stable or eus"
  exit 1
fi

if ! versions_json="$(rosa list versions --channel-group "${CHANNEL_GROUP}" --hosted-cp -o json)"; then
  log "ERROR: failed to fetch supported ROSA cluster versions from channel group ${CHANNEL_GROUP}"
  exit 1
fi

# CI service accounts may be allowed to see end-of-life versions. Filter them
# explicitly so the result represents the minimum version currently supported.
if ! minimum_version_record="$(
  jq -c '
    [
      .[]
      | select(
          (.end_of_life_timestamp == null)
          or ((.end_of_life_timestamp | fromdateiso8601) >= now)
        )
      | select(.raw_id | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
      | {version: .raw_id, channel_group: .channel_group}
    ]
    | sort_by(.version | split(".") | map(tonumber))
    | first // empty
  ' <<<"${versions_json}"
)"; then
  log "ERROR: failed to parse supported ROSA cluster versions from channel group ${CHANNEL_GROUP}"
  exit 1
fi

if [[ -z "${minimum_version_record}" ]]; then
  log "ERROR: failed to extract minimum supported ROSA cluster version from channel group ${CHANNEL_GROUP}"
  exit 1
fi

minimum_version="$(jq -r '.version' <<<"${minimum_version_record}")"
selected_channel_group="$(jq -r '.channel_group' <<<"${minimum_version_record}")"
if [[ "${selected_channel_group}" != "${CHANNEL_GROUP}" ]]; then
  log "ERROR: selected ROSA cluster version ${minimum_version} has unexpected channel group '${selected_channel_group}'"
  exit 1
fi

printf '%s\n' "${minimum_version}" >"${SHARED_DIR}/minimum-openshift-version"
printf '%s\n' "${minimum_version}" >"${ARTIFACT_DIR}/minimum-openshift-version.txt"
jq -n \
  --arg environment "${OCM_LOGIN_ENV}" \
  --arg channel_group "${CHANNEL_GROUP}" \
  --arg version "${minimum_version}" \
  '{environment: $environment, channel_group: $channel_group, minimum_version: $version}' \
  >"${ARTIFACT_DIR}/minimum-version-discovery.json"

log "Selected minimum supported ROSA HCP version ${minimum_version} from channel group ${CHANNEL_GROUP}"
