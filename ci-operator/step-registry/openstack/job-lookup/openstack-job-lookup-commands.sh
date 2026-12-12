#!/usr/bin/env bash
set -euo pipefail

fail() {
  echo "OpenStack job lookup: $1" >&2
  exit 1
}

# TODO(danchild): simplify script where necessary
# The installer-generated infrastructure ID is also the OpenStack resource tag.
metadata="${SHARED_DIR:?}/metadata.json"
[[ -f "$metadata" ]] || fail 'installer metadata.json is missing'
# The sentinel prevents command substitution from stripping a newline in the ID.
cluster_id="$(jq -jer '.infraID | select(type == "string")' "$metadata" 2>/dev/null && printf '.')" ||
  fail 'installer infraID is missing or invalid'
cluster_id="${cluster_id%.}"

if [[ ${#cluster_id} -lt 1 || ${#cluster_id} -gt 27 || "$cluster_id" =~ [[:space:]] ]]; then
  fail 'installer infraID is invalid'
fi

[[ "${PROW_JOB_ID:-}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] ||
  fail 'invalid PROW_JOB_ID'
[[ ${#JOB_NAME} -ge 1 && ${#JOB_NAME} -le 255 ]] || fail 'invalid JOB_NAME'
[[ "${BUILD_ID:-}" =~ ^[0-9]{1,32}$ ]] || fail 'invalid BUILD_ID'

job_type="$(jq -er '.type | select(type == "string")' <<< "${JOB_SPEC:-}" 2>/dev/null)" ||
  fail 'invalid JOB_SPEC'
case "$job_type" in
  periodic|presubmit|postsubmit|batch) ;;
  *) fail 'unsupported JOB_SPEC.type' ;;
esac

[[ "${JOB_LOOKUP_URL:-}" =~ ^https://[^[:space:]]+/lookup$ ]] || fail 'invalid JOB_LOOKUP_URL'

# These files are mounted in this ref only. Never print them or enable shell tracing.
cred_dir="${JOB_LOOKUP_CREDENTIAL_DIR:-/var/run/openstack-job-lookup}"
[[ -s "$cred_dir/username" && -s "$cred_dir/password" ]] ||
  fail 'lookup credentials are missing'
username="$(<"$cred_dir/username")"
password="$(<"$cred_dir/password")"

if [[ -z "$username" || -z "$password" || "$username" == *:* ||
      "$username" =~ [[:cntrl:]] || "$password" =~ [[:cntrl:]] ]]; then
  fail 'lookup credentials are invalid'
fi

body="$(jq -n \
  --arg cluster "$cluster_id" \
  --arg prow "$PROW_JOB_ID" \
  --arg name "$JOB_NAME" \
  --arg build "$BUILD_ID" \
  --arg kind "$job_type" \
  '{openshift_cluster_id:$cluster,prow_job_id:$prow,job_name:$name,build_id:$build,job_type:$kind}')"

for attempt in 1 2 3 4; do
  # Suppress curl diagnostics: URLs and authentication details must not reach CI logs.
  status="$(curl --silent --basic --user "$username:$password" \
    --connect-timeout 5 --max-time 15 \
    --output /dev/null --write-out '%{http_code}' \
    --header 'Content-Type: application/json' \
    --data-binary "$body" "$JOB_LOOKUP_URL" 2>/dev/null)" || status=000
  [[ "$status" =~ ^[0-9]{3}$ ]] || status=000

  if [[ "$status" =~ ^2[0-9][0-9]$ ]]; then
    echo "OpenStack job lookup: registered (HTTP $status, attempt $attempt)"
    exit 0
  fi

  if [[ "$status" != 000 && "$status" != 429 && ! "$status" =~ ^5[0-9][0-9]$ ]]; then
    fail "registration rejected (HTTP $status, attempt $attempt)"
  fi

  echo "OpenStack job lookup: transient failure (HTTP $status, attempt $attempt/4)" >&2
  if (( attempt < 4 )); then
    sleep "$attempt"
  fi
done

fail 'registration failed after 4 attempts'
