#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

log() {
  printf '%s %s\n' "$(date --iso-8601=seconds)" "$*" >&2
}

# Offline tests for the startup-failure reporting below:
#   bash hack/tests/rosa-cluster-upgrade-z-stream-controller-commands_test.sh
#
# Prow publishes this step's build log as well as its artifacts, so a value the
# step did not choose belongs in neither. The context is read from the mounted
# kubeconfig and the namespace is a step parameter, so both are reduced to the
# values this step is known to be configured with before they are logged or
# recorded: core-ci, which core-services/ci-secret-bootstrap/gsm-config.yaml
# names as the credential bundle's cluster, app.ci, which it named before the
# controller moved, and the "ci" namespace the ref defaults to. Anything else
# becomes "unknown", which is the safe default rather than a failure.
safe_context() {
  case "$1" in
  core-ci | app.ci) printf '%s\n' "$1" ;;
  *) printf 'unknown\n' ;;
  esac
}

safe_namespace() {
  case "$1" in
  ci) printf '%s\n' "$1" ;;
  *) printf 'unknown\n' ;;
  esac
}

# Coarse, static classification of a failed ProwJob lookup. The server message
# is matched against and then discarded, never logged or copied: it can carry
# the service account identity, the API server address and request detail.
# Only the label chosen here is ever reported.
#
# An absent or expired token is rejected either as Unauthorized or as a
# Forbidden for system:anonymous, and both mean the credential needs attention
# rather than the RBAC, so the authentication branch is matched first. Only the
# apiserver's own "prowjobs... <name> not found" shape counts as a missing
# ProwJob; a NotFound for some other resource, or a tooling error that happens
# to say "not found", stays "other" rather than being guessed at.
classify_lookup_failure() {
  local message_file="$1"
  if grep -qiE 'error from server \(unauthorized\)|must be logged in to the server|asked for the client to provide credentials|system:(anonymous|unauthenticated)' "${message_file}"; then
    printf 'authentication-failed\n'
  elif grep -qiE 'error from server \(forbidden\)|is forbidden:|cannot [a-z]+ resource' "${message_file}"; then
    printf 'authorization-denied\n'
  elif grep -qE 'prowjobs(\.[a-z0-9.-]+)? "[^"]*" not found' "${message_file}"; then
    printf 'prowjob-not-found\n'
  else
    printf 'other\n'
  fi
}

# A failure before the first stream is evaluated produces no per-stream result,
# so it is reported in its own artifact. The per-stream results file keeps the
# schema record_result writes, and this record stays bounded: every field is a
# fixed label, a known name or a number. The record is built before the file is
# opened, so a failure here leaves no half-written artifact behind, and the
# caller keeps the lookup's own exit status either way.
record_startup_failure() {
  local stage="$1" outcome="$2" oc_exit_code="$3" context="$4" namespace="$5" record
  record="$(jq -cn \
    --arg stage "${stage}" \
    --arg outcome "${outcome}" \
    --arg prow_context "$(safe_context "${context}")" \
    --arg prow_namespace "$(safe_namespace "${namespace}")" \
    --argjson oc_exit_code "${oc_exit_code}" \
    --arg recorded "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{stage: $stage, outcome: $outcome, prow_context: $prow_context, prow_namespace: $prow_namespace, oc_exit_code: $oc_exit_code, recorded: $recorded}')" || return 1
  printf '%s\n' "${record}" >"${ARTIFACT_DIR}/z-stream-upgrade-controller-startup-failure.json"
}

read_profile_file() {
  local file="$1"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

record_result() {
  local stream="$1" decision="$2" reason="$3" source="${4:-}" target="${5:-}" created="${6:-}" age="${7:-0}" prowjob="${8:-}"
  jq -cn \
    --arg stream "${stream}" \
    --arg decision "${decision}" \
    --arg reason "${reason}" \
    --arg source "${source}" \
    --arg target "${target}" \
    --arg created "${created}" \
    --argjson age_seconds "${age}" \
    --arg prowjob "${prowjob}" \
    '{stream: $stream, decision: $decision, reason: $reason, source: $source, target: $target, created: $created, age_seconds: $age_seconds, prowjob: $prowjob}' \
    >>"${results_file}"
}

worker_name_for_target() {
  local target="$1"
  printf 'rosa-hcp-z-stream-upgrade-%s\n' "${target//./-}"
}

trigger_worker() {
  local stream="$1" source="$2" target="$3"
  local worker_name start_time manifest
  worker_name="$(worker_name_for_target "${target}")"

  if oc --kubeconfig="${PROW_KUBECONFIG}" -n "${PROW_NAMESPACE}" get prowjob "${worker_name}" >/dev/null 2>&1; then
    log "Worker ProwJob ${worker_name} already exists for ${source} -> ${target}"
    printf '%s\n' "${worker_name}"
    return 2
  fi

  start_time="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  manifest="$(
    jq \
      --arg name "${worker_name}" \
      --arg namespace "${PROW_NAMESPACE}" \
      --arg worker_target "${WORKER_TARGET}" \
      --arg stream "${stream}" \
      --arg source "${source}" \
      --arg target "${target}" \
      --arg start_time "${start_time}" '
        del(
          .metadata.creationTimestamp,
          .metadata.generation,
          .metadata.managedFields,
          .metadata.resourceVersion,
          .metadata.uid,
          .metadata.ownerReferences,
          .metadata.finalizers
        )
        | (.metadata.labels //= {})
        | (.metadata.annotations //= {})
        | .metadata.name = $name
        | .metadata.namespace = $namespace
        | .metadata.labels["created-by-prow"] = "true"
        | .metadata.labels["prow.k8s.io/job"] = $name
        | .metadata.labels["prow.k8s.io/type"] = "periodic"
        | .metadata.labels["rosa.openshift.io/z-stream"] = $stream
        | .metadata.labels["rosa.openshift.io/z-stream-source"] = $source
        | .metadata.labels["rosa.openshift.io/z-stream-target"] = $target
        | .metadata.annotations["prow.k8s.io/job"] = $name
        | .spec.job = $name
        | .spec.type = "periodic"
        | .spec.decoration_config.timeout = "8h0m0s"
        | .spec.pod_spec.containers[0].args = (
            [
              .spec.pod_spec.containers[0].args[]
              | select(startswith("--multi-stage-param=OPENSHIFT_VERSION=") | not)
              | select(startswith("--multi-stage-param=Z_STREAM_SOURCE_VERSION=") | not)
              | select(startswith("--multi-stage-param=Z_STREAM_TARGET_VERSION=") | not)
              | if startswith("--target=") then "--target=" + $worker_target else . end
            ]
            + [
                "--multi-stage-param=OPENSHIFT_VERSION=" + $stream,
                "--multi-stage-param=Z_STREAM_SOURCE_VERSION=" + $source,
                "--multi-stage-param=Z_STREAM_TARGET_VERSION=" + $target
              ]
          )
        | .status = {state: "triggered", startTime: $start_time}
      ' <<<"${controller_prowjob}"
  )"

  if printf '%s\n' "${manifest}" | oc --kubeconfig="${PROW_KUBECONFIG}" create -f - >/dev/null; then
    log "Triggered worker ProwJob ${worker_name} for ${source} -> ${target}"
    printf '%s\n' "${worker_name}"
    return 0
  fi

  # Treat a create race as idempotent success, but surface every other error.
  if oc --kubeconfig="${PROW_KUBECONFIG}" -n "${PROW_NAMESPACE}" get prowjob "${worker_name}" >/dev/null 2>&1; then
    log "Worker ProwJob ${worker_name} was created by another reconciliation"
    printf '%s\n' "${worker_name}"
    return 2
  fi
  log "ERROR: failed to create worker ProwJob ${worker_name}"
  return 1
}

if [[ ! "${Z_STREAM_RELEASE_MAX_AGE_SECONDS}" =~ ^[1-9][0-9]*$ ]]; then
  log "ERROR: Z_STREAM_RELEASE_MAX_AGE_SECONDS must be a positive integer"
  exit 1
fi
if [[ ! "${MAX_TRIGGERS_PER_RUN}" =~ ^[1-9][0-9]*$ ]]; then
  log "ERROR: MAX_TRIGGERS_PER_RUN must be a positive integer"
  exit 1
fi
if [[ ! -f "${PROW_KUBECONFIG}" ]]; then
  log "ERROR: Prow kubeconfig not found at ${PROW_KUBECONFIG}"
  exit 1
fi
if [[ -z "${PROW_JOB_ID:-}" ]]; then
  log "ERROR: PROW_JOB_ID is not set"
  exit 1
fi

results_file="${ARTIFACT_DIR}/z-stream-upgrade-controller-results.jsonl"
: >"${results_file}"

if ! prow_context="$(oc --kubeconfig="${PROW_KUBECONFIG}" config current-context 2>/dev/null)"; then
  prow_context=unknown
fi
# Both are reduced to known values here for the log, and again in
# record_startup_failure for the artifact, so neither published surface can
# carry a name that was not checked on its own way out.
log "Looking up controller ProwJob ${PROW_JOB_ID} in namespace $(safe_namespace "${PROW_NAMESPACE}") using Prow context $(safe_context "${prow_context}")"

# The current controller ProwJob is the trusted template for worker instances.
# Cloning it preserves the generated ci-operator arguments, cluster placement,
# decoration, secrets and profile mounts without maintaining a second raw job spec.
#
# The lookup is the first thing that can fail against the Prow cluster, and it
# aborts the run while the per-stream results file is still empty, so describe
# the failure in a startup-failure artifact. It stays fatal with oc's own exit
# status, is not retried, and the worker dispatch below is untouched.
#
# oc's message is captured away from stderr because Prow publishes the build
# log: it is classified into one static label and then deleted, never replayed.
# /tmp is explicit so TMPDIR cannot steer the capture into ARTIFACT_DIR, and
# the trap covers the paths that do not reach the deletions below, such as the
# step timing out on a hung lookup.
lookup_message="$(mktemp -p /tmp)"
trap 'rm -f "${lookup_message}"' EXIT
set +e
controller_prowjob="$(oc --kubeconfig="${PROW_KUBECONFIG}" -n "${PROW_NAMESPACE}" get prowjob "${PROW_JOB_ID}" -o json 2>"${lookup_message}")"
lookup_rc=$?
set -e
if (( lookup_rc != 0 )); then
  lookup_outcome="$(classify_lookup_failure "${lookup_message}")"
  rm -f "${lookup_message}"
  log "ERROR: controller ProwJob lookup failed with outcome ${lookup_outcome} (oc exit ${lookup_rc})"
  # A diagnostic that cannot be written must not mask the lookup's own failure.
  record_startup_failure controller-prowjob-lookup "${lookup_outcome}" "${lookup_rc}" \
    "${prow_context}" "${PROW_NAMESPACE}" ||
    log "ERROR: failed to write the startup-failure artifact"
  exit "${lookup_rc}"
fi
rm -f "${lookup_message}"
target_arg_count="$(jq '[.spec.pod_spec.containers[0].args[] | select(startswith("--target="))] | length' <<<"${controller_prowjob}")"
if [[ "${target_arg_count}" != "1" ]]; then
  log "ERROR: controller ProwJob must contain exactly one ci-operator --target argument"
  exit 1
fi

# Keep tracing disabled while credentials are read and used.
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
  log "ERROR: failed to fetch ROSA HCP versions from ${CHANNEL_GROUP}"
  exit 1
fi

now_epoch="$(date -u +%s)"
triggered=0
errors=0
for stream in ${SUPPORTED_STREAMS}; do
  if [[ ! "${stream}" =~ ^[0-9]+\.[0-9]+$ ]]; then
    log "ERROR: invalid stream '${stream}' in SUPPORTED_STREAMS"
    exit 1
  fi

  major="${stream%%.*}"
  release_stream="${major}-stable"
  release_prefix="${stream}."
  latest_url="${RELEASE_CONTROLLER_BASE_URL}/api/v1/releasestream/${release_stream}/latest?prefix=${release_prefix}"
  if ! latest_release="$(curl -fsSL --connect-timeout 10 --max-time 30 --retry 2 --retry-delay 5 "${latest_url}")"; then
    log "ERROR: failed to query latest ${stream} release"
    record_result "${stream}" error "release-controller latest query failed"
    errors=$((errors + 1))
    continue
  fi

  target_version="$(jq -r '.name // empty' <<<"${latest_release}")"
  release_phase="$(jq -r '.phase // empty' <<<"${latest_release}")"
  if [[ ! "${target_version}" =~ ^${stream//./\.}\.[0-9]+$ ]]; then
    log "ERROR: release controller returned invalid target '${target_version}' for ${stream}"
    record_result "${stream}" error "invalid target returned by release controller" "" "${target_version}"
    errors=$((errors + 1))
    continue
  fi
  if [[ "${release_phase}" != "Accepted" ]]; then
    record_result "${stream}" wait "latest release is not Accepted" "" "${target_version}"
    continue
  fi

  readarray -t stream_versions < <(
    jq -r --arg prefix "${stream}." '
      .[]
      | select(.enabled != false)
      | select(.raw_id | startswith($prefix))
      | select(.raw_id | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
      | .raw_id
    ' <<<"${versions_json}" | sort -Vu
  )
  target_index=-1
  for i in "${!stream_versions[@]}"; do
    if [[ "${stream_versions[$i]}" == "${target_version}" ]]; then
      target_index="${i}"
      break
    fi
  done
  if (( target_index < 0 )); then
    record_result "${stream}" wait "target is not in the ROSA HCP catalog" "" "${target_version}"
    continue
  fi
  if (( target_index == 0 )); then
    record_result "${stream}" wait "target has no preceding ROSA HCP patch" "" "${target_version}"
    continue
  fi
  source_version="${stream_versions[$((target_index - 1))]}"

  upgrade_available="$(
    jq -r --arg source "${source_version}" --arg target "${target_version}" '
      any(.[];
        .raw_id == $source
        and ((.available_upgrades // []) | index($target) != null)
      )
    ' <<<"${versions_json}"
  )"
  if [[ "${upgrade_available}" != "true" ]]; then
    record_result "${stream}" wait "ROSA does not advertise the exact upgrade" "${source_version}" "${target_version}"
    continue
  fi

  worker_prowjob="$(worker_name_for_target "${target_version}")"
  if oc --kubeconfig="${PROW_KUBECONFIG}" -n "${PROW_NAMESPACE}" get prowjob "${worker_prowjob}" >/dev/null 2>&1; then
    record_result "${stream}" already-triggered "worker ProwJob already exists" "${source_version}" "${target_version}" "" "0" "${worker_prowjob}"
    continue
  fi

  # The release detail endpoint generates a changelog, so query it only after
  # the catalog, upgrade path, and idempotency checks have passed. The lighter
  # latest and tags endpoints do not expose the release creation time.
  detail_url="${RELEASE_CONTROLLER_BASE_URL}/api/v1/releasestream/${release_stream}/release/${target_version}"
  if ! release_detail="$(curl -fsSL --connect-timeout 10 --max-time 60 --retry 2 --retry-delay 5 "${detail_url}")"; then
    log "Waiting: failed to query release details for ${target_version}"
    record_result "${stream}" wait "release detail query unavailable" "${source_version}" "${target_version}"
    continue
  fi
  if ! created="$(jq -er '.changeLogJson.to.created | strings | select(. != "0001-01-01T00:00:00Z")' <<<"${release_detail}" 2>/dev/null)" ||
    ! created_epoch="$(date -u -d "${created}" +%s 2>/dev/null)"; then
    log "Waiting: release ${target_version} has no valid creation time"
    record_result "${stream}" wait "release creation time unavailable" "${source_version}" "${target_version}" "${created}"
    continue
  fi
  age_seconds=$((now_epoch - created_epoch))
  if (( age_seconds < 0 )); then
    record_result "${stream}" error "release creation time is in the future" "${source_version}" "${target_version}" "${created}" "${age_seconds}"
    errors=$((errors + 1))
    continue
  fi
  if (( age_seconds >= Z_STREAM_RELEASE_MAX_AGE_SECONDS )); then
    record_result "${stream}" ignore "release is outside the new-release window" "${source_version}" "${target_version}" "${created}" "${age_seconds}"
    continue
  fi

  set +e
  worker_prowjob="$(trigger_worker "${stream}" "${source_version}" "${target_version}")"
  trigger_rc=$?
  set -e
  case "${trigger_rc}" in
    0)
      record_result "${stream}" triggered "created worker ProwJob" "${source_version}" "${target_version}" "${created}" "${age_seconds}" "${worker_prowjob}"
      triggered=$((triggered + 1))
      ;;
    2)
      record_result "${stream}" already-triggered "worker ProwJob already exists" "${source_version}" "${target_version}" "${created}" "${age_seconds}" "${worker_prowjob}"
      ;;
    *)
      record_result "${stream}" error "failed to create worker ProwJob" "${source_version}" "${target_version}" "${created}" "${age_seconds}"
      errors=$((errors + 1))
      ;;
  esac

  if (( triggered >= MAX_TRIGGERS_PER_RUN )); then
    log "Reached MAX_TRIGGERS_PER_RUN=${MAX_TRIGGERS_PER_RUN}; remaining streams will be reconciled next run"
    break
  fi
done

jq -s '.' "${results_file}" >"${ARTIFACT_DIR}/z-stream-upgrade-controller-results.json"
log "Z-stream reconciliation complete; triggered ${triggered} worker job(s)"
if (( errors > 0 )); then
  log "ERROR: reconciliation completed with ${errors} error(s)"
  exit 1
fi
