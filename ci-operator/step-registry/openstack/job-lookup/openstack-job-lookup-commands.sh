#!/usr/bin/env bash
set -euo pipefail

fail() {
  echo "OpenStack job lookup: $1" >&2
  exit 1
}

# The installer-generated infraID is the value for the openshiftClusterID.
metadata="${SHARED_DIR:?}/metadata.json"
[[ -f "$metadata" ]] || fail 'installer metadata.json is missing'

cluster_id="$(jq -jer '.infraID | select(type == "string")' "$metadata" 2>/dev/null && printf '.')" ||
  fail 'installer infraID is missing or invalid'
cluster_id="${cluster_id%.}"

job_type="$(jq -er '.type | select(type == "string")' <<< "${JOB_SPEC:-}" 2>/dev/null)" ||
  fail 'invalid JOB_SPEC'
case "$job_type" in
  periodic|presubmit|postsubmit|batch) ;;
  *) fail 'unsupported JOB_SPEC.type' ;;
esac

username="$(<"$JOB_LOOKUP_CREDENTIAL_DIR/username")"
password="$(<"$JOB_LOOKUP_CREDENTIAL_DIR/password")"
url="$(<"$JOB_LOOKUP_CREDENTIAL_DIR/url")"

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
  status="$(curl --silent --proto '=https' --basic --user "$username:$password" \
    --connect-timeout 5 --max-time 15 \
    --output /dev/null --write-out '%{http_code}' \
    --header 'Content-Type: application/json' \
    --data-binary "$body" "$url" 2>/dev/null)" || status=000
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
