#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# Sweep the S3 discovery buckets of dedicated external-OIDC configs leaked
# by failed runs of the external-oidc row (ROSAENG-63355).
# rosa-e2e-hcp-external-oidc-provider-delete is best-effort: when its
# retries are exhausted the unmanaged OIDC config's S3 bucket remains in
# the CI account. This step finds those buckets by age — S3 exposes
# CreationDate, and any ext-*-oidc-* bucket older than the cutoff is a
# leftover, because a live run deletes its config within hours. The age
# guard makes the sweep safe to run while other jobs are mid-run.
#
# Bucket-only by design: no rosa CLI or OCM access, so the step runs on the
# same image as rosa-aws-cleanup-resources. The matching OCM OIDC config
# records are left in place — they are inert (no cluster references a
# leaked config) and only surface in rosa list oidc-config output.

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
  bucket_region=$(aws s3api get-bucket-location --bucket "${bucket}" --output text 2>/dev/null)
  [[ "${bucket_region}" == "None" ]] && bucket_region="${CLOUD_PROVIDER_REGION}"
  if [[ "${DRY_RUN}" == "true" ]]; then
    echo "dry-run: would empty and delete bucket ${bucket} (region ${bucket_region})"
  else
    echo "Emptying bucket ${bucket} (region ${bucket_region})"
    aws s3 rm "s3://${bucket}" --recursive --region "${bucket_region}" \
      || echo "WARNING: failed to empty bucket ${bucket}"
    aws s3api delete-bucket --bucket "${bucket}" --region "${bucket_region}" \
      && echo "Deleted bucket ${bucket}" \
      || echo "WARNING: failed to delete bucket ${bucket}"
  fi
  SWEPT=$((SWEPT + 1))
done

echo "Sweep complete: ${SWEPT} leaked bucket(s) processed"
