#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Sweep dedicated external-OIDC configs leaked by failed runs of the
# external-oidc row (ROSAENG-63355). rosa-e2e-hcp-external-oidc-provider-delete
# is best-effort: when its retries are exhausted the unmanaged OIDC config's
# S3 discovery bucket and OCM record remain in the CI account. This step
# finds them by bucket age — S3 exposes CreationDate, and any
# ext-*-oidc-* bucket older than the cutoff is a leftover, because a live
# run deletes its config within hours and never keeps it past the cutoff.
# RESOURCE_AGE_HOURS matches the rosa-aws-cleanup workflow's shared knob.

RESOURCE_AGE_HOURS="${RESOURCE_AGE_HOURS:-24}"
DRY_RUN="${DRY_RUN:-false}"

CLOUD_PROVIDER_REGION="${REGION:-${LEASED_RESOURCE}}"
AWSCRED="${CLUSTER_PROFILE_DIR}/.awscred"
if [[ -f "${AWSCRED}" ]]; then
  export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
  export AWS_DEFAULT_REGION="${CLOUD_PROVIDER_REGION}"
else
  echo "Did not find compatible cloud provider cluster_profile"
  exit 1
fi

read_profile_file() {
    local file="${1}"
    if [[ -f "${CLUSTER_PROFILE_DIR}/${file}" ]]; then
        cat "${CLUSTER_PROFILE_DIR}/${file}"
    fi
}

# Log in (best effort: the sweep can still clean S3 buckets without OCM)
SSO_CLIENT_ID=$(read_profile_file "sso-client-id")
SSO_CLIENT_SECRET=$(read_profile_file "sso-client-secret")
ROSA_TOKEN=$(read_profile_file "ocm-token")
# Bound the login: a degraded path to OCM must degrade the sweep to
# bucket-only cleanup, not grind the step for the job's whole timeout.
OCM_OK=false
if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  timeout 120 rosa login --env "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}" && OCM_OK=true
elif [[ -n "${ROSA_TOKEN}" ]]; then
  timeout 120 rosa login --env "${OCM_LOGIN_ENV}" --token "${ROSA_TOKEN}" && OCM_OK=true
fi
if [[ "${OCM_OK}" != "true" ]]; then
  echo "WARNING: OCM login failed; sweeping S3 buckets only, OCM records will remain"
fi

CUTOFF=$(date -u -d "-${RESOURCE_AGE_HOURS} hours" +%Y-%m-%dT%H:%S:%Z)
echo "Sweeping ext-* OIDC discovery buckets older than ${CUTOFF} (dry-run: ${DRY_RUN})"

# Candidate leaked buckets: the dedicated configs follow
# ext-<cluster-id-suffix>-oidc-<random> (see provider-create).
mapfile -t CANDIDATES < <(aws s3api list-buckets --output json \
  | jq -r --arg cutoff "${CUTOFF}" \
    '.Buckets[] | select(.Name | test("^ext-[0-9a-z]+-oidc-")) | select(.CreationDate < $cutoff) | .Name')

echo "Found ${#CANDIDATES[@]} candidate bucket(s) older than ${RESOURCE_AGE_HOURS}h"
SWEPT=0
for bucket in "${CANDIDATES[@]:-}"; do
  [[ -z "${bucket}" ]] && continue
  echo "--- Sweeping ${bucket}"

  # Delete the OCM record first: rosa delete oidc-config refuses while any
  # cluster references the config, which protects in-use configs even if the
  # age guard somehow matched one.
  if [[ "${OCM_OK}" == "true" ]]; then
    issuer_bucket="${bucket}"
    config_id=$(rosa list oidc-config -o json 2>/dev/null \
      | jq -r --arg b "${issuer_bucket}" '.[] | select((.issuer_url // "") | contains($b)) | .id' | head -1)
    if [[ -n "${config_id}" ]]; then
      echo "Deleting OCM OIDC config ${config_id} (issuer bucket ${bucket})"
      if [[ "${DRY_RUN}" == "true" ]]; then
        echo "dry-run: would run rosa delete oidc-config --oidc-config-id ${config_id}"
      else
        rosa delete oidc-config -y --mode auto --oidc-config-id "${config_id}" \
          || echo "WARNING: failed to delete OCM config ${config_id}; continuing with the bucket"
      fi
    else
      echo "No OCM OIDC config matches bucket ${bucket}; cleaning the bucket only"
    fi
  fi

  # Remove the bucket if it survived the config deletion.
  if aws s3api head-bucket --bucket "${bucket}" 2>/dev/null; then
    bucket_region=$(aws s3api get-bucket-location --bucket "${bucket}" --output text 2>/dev/null)
    [[ "${bucket_region}" == "None" ]] && bucket_region="${CLOUD_PROVIDER_REGION}"
    echo "Emptying bucket ${bucket} (region ${bucket_region})"
    if [[ "${DRY_RUN}" == "true" ]]; then
      echo "dry-run: would empty and delete bucket ${bucket}"
    else
      aws s3 rm "s3://${bucket}" --recursive --region "${bucket_region}" \
        || echo "WARNING: failed to empty bucket ${bucket}"
      aws s3api delete-bucket --bucket "${bucket}" --region "${bucket_region}" \
        && echo "Deleted bucket ${bucket}" \
        || echo "WARNING: failed to delete bucket ${bucket}"
    fi
  fi
  SWEPT=$((SWEPT + 1))
done

echo "Sweep complete: ${SWEPT} leaked config(s) processed"
