#!/bin/bash
set -euo pipefail

# Keep the SSH setup local to CRI-O. Each pod runs the shared sign-in helper.
cat > "${SHARED_DIR}/crio-wif-login.sh" <<'LOGIN'
# The build07 rehearsal image has gcloud and unzip but does not ship AWS CLI.
if ! command -v aws >/dev/null; then
  aws_dir=$(mktemp -d) || return 1
  curl -fsSL --retry 3 https://awscli.amazonaws.com/awscli-exe-linux-x86_64-2.32.0.zip -o "$aws_dir/cli.zip" || return 1
  echo "2e57ed5587de3789d39841c0f309134ccc13a215af597c7739f7102deca30dad  $aws_dir/cli.zip" | sha256sum -c - || return 1
  unzip -q "$aws_dir/cli.zip" -d "$aws_dir" || return 1
  export PATH="$aws_dir/aws/dist:$PATH"
fi

export GCP_REQUIRE_WIF=true
if [[ -n "${CLOUDSDK_AUTH_ACCESS_TOKEN:-}${CLOUDSDK_AUTH_ACCESS_TOKEN_FILE:-}" ]]; then
  echo "Unexpected Google access-token override in WIF rehearsal." >&2
  return 1
fi
source "${SHARED_DIR}/gcp-aws-sts-login.sh" || return 1
jq -e --arg audience "//iam.googleapis.com/$(<"${SHARED_DIR}/gcp-wif-provider")" '
  .type == "external_account" and .audience == $audience and
  .credential_source.environment_id == "aws1" and
  (.service_account_impersonation_url | endswith(":generateAccessToken"))
' "$CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE" >/dev/null || return 1

crio_wif_ssh_source() {
  local ip
  ip=$(curl -fsS --retry 3 https://checkip.amazonaws.com) || return 1
  python3 -c 'import ipaddress,sys; sys.exit(0 if ipaddress.IPv4Address(sys.argv[1]).is_global else 1)' "$ip" || return 1
  printf '%s/32\n' "$ip"
}
LOGIN

source "${SHARED_DIR}/crio-wif-login.sh"
gcloud auth print-access-token --quiet >/dev/null
echo "Verified AWS-backed WIF token exchange for ${GOOGLE_PROJECT_ID}."
prefix="${NAMESPACE}-${UNIQUE_HASH}"
[[ "$prefix" =~ ^ci-op-[a-z0-9-]+$ ]] || { echo "Rehearsal identity or configuration check failed" >&2; exit 1; }
# Arm cleanup only after confirming that the names are unused.
cat > "${SHARED_DIR}/crio-wif-resources.sh" <<'RESOURCES'
vm_zones() { gcloud compute instances list --filter="name=('${prefix}-buildhost')" --format='value(zone.basename())'; }
firewalls() { gcloud compute firewall-rules list --filter="name=('${prefix}-buildhost-ingress-allow')" --format='value(name)'; }
deployments() { gcloud deployment-manager deployments list --filter="name=('${prefix}-vpc')" --format='value(name)'; }
networks() { gcloud compute networks list --filter="name=('${prefix}-network')" --format='value(name)'; }
RESOURCES
source "${SHARED_DIR}/crio-wif-resources.sh"
for query in vm_zones firewalls deployments networks; do
  existing=$("$query")
  [[ -z "$existing" ]] || { echo "A resource already exists for $prefix"; exit 1; }
done
printf '%s\n' "$prefix" > "${SHARED_DIR}/crio-wif-prefix"
