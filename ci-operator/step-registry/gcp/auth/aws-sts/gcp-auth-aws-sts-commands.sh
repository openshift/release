#!/bin/bash
set -euo pipefail

printf '%s\n' "${GCP_WIF_PROVIDER:-}" > "${SHARED_DIR}/gcp-wif-provider"
cat > "${SHARED_DIR}/gcp-aws-sts-login.sh" <<'LOGIN'
GOOGLE_PROJECT_ID=$(<"${CLUSTER_PROFILE_DIR}/openshift_gcp_project") || return 1
[[ -n "$GOOGLE_PROJECT_ID" ]] || { echo "Missing GCP project in cluster profile." >&2; return 1; }
export GOOGLE_PROJECT_ID CLOUDSDK_CORE_PROJECT="$GOOGLE_PROJECT_ID"
provider=$(<"${SHARED_DIR}/gcp-wif-provider") || return 1
key_file="${CLUSTER_PROFILE_DIR}/gce.json"
aws_config=/var/run/secrets/aws/config/config
aws_token=/var/run/secrets/aws/sts-token/token
if [[ -z "$provider" || ( ! -e "$aws_config" && ! -e "$aws_token" && ! -e "${CLUSTER_PROFILE_DIR}/hub_role_arn" && ! -e "${CLUSTER_PROFILE_DIR}/target_role_arn" ) ]]; then
  if [[ "${GCP_REQUIRE_WIF:-false}" == true ]]; then
    echo "This job requires an AWS-backed GCP profile and WIF provider." >&2
    return 1
  fi
  [[ -s "$key_file" ]] || { echo "Missing static GCP credentials." >&2; return 1; }
  export CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE="$key_file"
  return 0
fi
[[ -s "$aws_config" && -s "$aws_token" ]] || { echo "Incomplete AWS STS mounts." >&2; return 1; }
service_account=$(jq -er '.client_email | strings | select(length > 0)' "$key_file") || return 1
CLOUDSDK_CONFIG=$(mktemp -d) || return 1
export CLOUDSDK_CONFIG AWS_CONFIG_FILE="$aws_config"
export AWS_REGION="${AWS_REGION:-us-east-1}"
command gcloud iam workload-identity-pools create-cred-config "$provider" \
  --aws --service-account="$service_account" --output-file="$CLOUDSDK_CONFIG/generated.json" || return 1
jq -e 'select(.type == "external_account" and .credential_source.environment_id == "aws1")
  | del(.credential_source.url, .credential_source.region_url, .credential_source.imdsv2_session_token_url)' \
  "$CLOUDSDK_CONFIG/generated.json" > "$CLOUDSDK_CONFIG/wif.json" || return 1
export CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE="$CLOUDSDK_CONFIG/wif.json"

# Google reads AWS credentials from the environment. Get current hub credentials
# for each command so later commands can still run after the first session expires.
load_gcp_hub_session() {
  local credentials assignment
  credentials=$(aws configure export-credentials --profile hub --format env-no-export) || return 1
  while IFS= read -r assignment; do
    export "$assignment" || return 1
  done <<< "$credentials"
  [[ -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" && -n "${AWS_SESSION_TOKEN:-}" ]]
}

prepare_gcp_installer_credentials() {
  local traced=false status=0
  [[ $- == *x* ]] && traced=true
  set +x
  load_gcp_hub_session || status=$?
  if [[ "$traced" == true ]]; then set -x; fi
  (( status == 0 )) || return "$status"
  export GOOGLE_APPLICATION_CREDENTIALS="$CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE"
}

gcloud() (
  set +x
  load_gcp_hub_session || return 1
  command gcloud "$@"
)
LOGIN
