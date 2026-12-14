#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Cleans up after rosa-conf-log-forwarding: deletes the control-plane log
# forwarder (while the cluster still exists — the step runs before
# rosa-cluster-deprovision), the CustomerLogDistribution IAM role and the
# CloudWatch log group. The names are derived from ${SHARED_DIR}/cluster-id
# exactly like rosa-conf-log-forwarding derives them, so no state is needed.
# Already-absent resources are success; other failures abort the step (the
# workflow runs it best-effort).

log() {
  echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

read_profile_file() {
  local file="${1}"
  if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
    cat "${CLUSTER_PROFILE_DIR}/${file}"
  fi
}

# AWS credentials from the cluster profile; without them the aws/rosa calls
# below would fail unauthenticated.
AWSCRED="${CLUSTER_PROFILE_DIR}/.awscred"
if [[ -f "${AWSCRED}" ]]; then
  export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
else
  log "ERROR: no ${AWSCRED} in the cluster profile; cannot configure the AWS CLI"
  exit 1
fi

# The region the destination was created in, from the contract the provision
# steps published, falling back to the REGION env.
REGION_FALLBACK="${REGION:-}"
REGION=$(jq -r '.region // empty' "${SHARED_DIR}/cluster-metadata.json" 2>/dev/null || true)
REGION="${REGION:-${REGION_FALLBACK}}"
if [[ -z "${REGION}" ]]; then
  log "ERROR: no AWS region available (cluster-metadata.json or REGION env)"
  exit 1
fi
export AWS_DEFAULT_REGION="${REGION}"

CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id" 2>/dev/null || true)
if [[ -z "${CLUSTER_ID}" ]]; then
  log "ERROR: ${SHARED_DIR}/cluster-id is missing; nothing to clean up"
  exit 1
fi

SUFFIX="${CLUSTER_ID: -10}"
LOG_GROUP="rosa-e2e-cplogs-${SUFFIX}"
ROLE_NAME="CustomerLogDistribution-${SUFFIX}"

# ---- Delete the log forwarder (cluster must still exist) ----
# A rosa login failure must not abort the AWS cleanup below: the log group and
# IAM role would leak (the standard deprovision chain knows about neither).
# Record the failure, skip the ROSA operations, still run the AWS deletions,
# and exit nonzero at the end.
CLEANUP_FAILED=false

# Do not trace credential reads / rosa login.
[[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
set +x
SSO_CLIENT_ID=$(read_profile_file "sso-client-id")
SSO_CLIENT_SECRET=$(read_profile_file "sso-client-secret")
ROSA_TOKEN=$(read_profile_file "ocm-token")
if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  if ! rosa login --env "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"; then
    log "WARNING: rosa login failed; skipping log forwarder deletion (AWS cleanup continues)"
    CLEANUP_FAILED=true
  fi
elif [[ -n "${ROSA_TOKEN}" ]]; then
  if ! rosa login --env "${OCM_LOGIN_ENV}" --token "${ROSA_TOKEN}"; then
    log "WARNING: rosa login failed; skipping log forwarder deletion (AWS cleanup continues)"
    CLEANUP_FAILED=true
  fi
else
  $WAS_TRACING && set -x
  log "WARNING: no rosa/OCM credentials in cluster profile (sso-client-id/secret or ocm-token); skipping log forwarder deletion (AWS cleanup continues)"
  CLEANUP_FAILED=true
fi
$WAS_TRACING && set -x

if [[ "${CLEANUP_FAILED}" == "false" ]]; then
  if ! FORWARDERS=$(rosa list log-forwarders -c "${CLUSTER_ID}" -o json 2>&1); then
    # Reaching here after the cluster is gone is expected on a best-effort rerun.
    log "WARNING: could not list log forwarders (is the cluster already deleted?): ${FORWARDERS}"
  else
    for FWD_ID in $(jq -r --arg group "${LOG_GROUP}" \
      '.[] | select((.cloudwatch.log_group_name // "") == $group) | .id' <<<"${FORWARDERS}"); do
      log "Deleting log forwarder ${FWD_ID}"
      if ! rosa delete log-forwarder -c "${CLUSTER_ID}" "${FWD_ID}" --yes; then
        log "WARNING: failed to delete log forwarder ${FWD_ID}"
        CLEANUP_FAILED=true
      fi
    done
  fi
fi

# ---- Delete the IAM role ----
if ! OUT=$(aws iam delete-role-policy --role-name "${ROLE_NAME}" \
  --policy-name Allow-CloudWatch-Writes 2>&1); then
  if ! grep -qE "NoSuchEntity" <<<"${OUT}"; then
    log "WARNING: failed to detach policy from IAM role ${ROLE_NAME}: ${OUT}"
    CLEANUP_FAILED=true
  fi
fi
if ! OUT=$(aws iam delete-role --role-name "${ROLE_NAME}" 2>&1); then
  if ! grep -qE "NoSuchEntity" <<<"${OUT}"; then
    log "WARNING: failed to delete IAM role ${ROLE_NAME}: ${OUT}"
    CLEANUP_FAILED=true
  fi
fi

# ---- Delete the CloudWatch log group ----
# rosa delete log-forwarder stops forwarding but does not delete stored logs.
if ! OUT=$(aws logs delete-log-group --log-group-name "${LOG_GROUP}" 2>&1); then
  if ! grep -qE "ResourceNotFoundException" <<<"${OUT}"; then
    log "WARNING: failed to delete log group ${LOG_GROUP}: ${OUT}"
    CLEANUP_FAILED=true
  fi
fi

log "Log forwarding cleanup complete"
# Preserve a nonzero final status for a failed cleanup operation: the workflow
# runs this step best-effort, but the job should still surface the failure.
if [[ "${CLEANUP_FAILED}" == "true" ]]; then
  exit 1
fi
