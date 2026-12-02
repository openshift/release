#!/bin/bash
set -euo pipefail

# Each consuming pod exchanges its own projected token. The shared script
# contains configuration only and can be sourced by multiple workflow steps.
cat > "${SHARED_DIR}/gcp-aws-sts-login.sh" <<'LOGIN'
case "${CLUSTER_PROFILE_NAME:?}" in
  gcp)
    GOOGLE_PROJECT_ID=openshift-gce-devel-ci
    service_account=do-not-delete-ci-provisioner
    ;;
  gcp-openshift-gce-devel-ci-2)
    GOOGLE_PROJECT_ID=openshift-gce-devel-ci-2
    service_account=ci-provisioner-2
    ;;
  gcp-3)
    GOOGLE_PROJECT_ID=openshift-gce-devel-ci-3
    service_account=ci-provisioner
    ;;
  *)
    echo "AWS-backed GCP sign-in is unavailable for this cluster profile" >&2
    return 1
    ;;
esac
if [[ "$GOOGLE_PROJECT_ID" != "$(<"${CLUSTER_PROFILE_DIR:?}/openshift_gcp_project")" ]]; then
  echo "Leased GCP profile and project do not match." >&2
  return 1
fi
export GOOGLE_PROJECT_ID
export CLOUDSDK_CORE_PROJECT="$GOOGLE_PROJECT_ID"
CLOUDSDK_CONFIG=$(mktemp -d) || return 1
export CLOUDSDK_CONFIG
export AWS_CONFIG_FILE=/var/run/secrets/aws/config/config
export AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true
export AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""
[[ -s "$AWS_CONFIG_FILE" && -s /var/run/secrets/aws/sts-token/token ]] || { echo "AWS STS mounts are missing" >&2; return 1; }
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_SECURITY_TOKEN
unset AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE GOOGLE_APPLICATION_CREDENTIALS
unset CLOUDSDK_AUTH_ACCESS_TOKEN CLOUDSDK_AUTH_ACCESS_TOKEN_FILE CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE
gcp_auth_dir=$(mktemp -d) || return 1
aws_cli=$(command -v aws || true)
if [[ -z "$aws_cli" ]] || ! "$aws_cli" configure export-credentials help >/dev/null 2>&1; then
  [[ "$(uname -m)" == x86_64 ]] || { echo "Install AWS CLI v2 in this step image" >&2; return 1; }
  curl -fsSL --retry 3 https://awscli.amazonaws.com/awscli-exe-linux-x86_64-2.32.0.zip -o "$gcp_auth_dir/cli.zip" || return 1
  echo "2e57ed5587de3789d39841c0f309134ccc13a215af597c7739f7102deca30dad  $gcp_auth_dir/cli.zip" | sha256sum -c - || return 1
  python3 -m zipfile -e "$gcp_auth_dir/cli.zip" "$gcp_auth_dir" || return 1
  aws_cli="$gcp_auth_dir/aws/dist/aws"
  chmod +x "$aws_cli" || return 1
fi
export GCP_AWS_STS_AWS="$aws_cli"
caller=$("$GCP_AWS_STS_AWS" sts get-caller-identity --profile hub --query Arn --output text) || return 1
[[ "$caller" == arn:aws:sts::320297955214:assumed-role/ci-step-runner-hub/* ]] || { echo "AWS STS profile did not resolve to the CI hub role" >&2; return 1; }
gcloud iam workload-identity-pools create-cred-config \
  projects/263120870185/locations/global/workloadIdentityPools/ci-aws-pilot/providers/aws-ci-hub \
  --aws --service-account="${service_account}@${GOOGLE_PROJECT_ID}.iam.gserviceaccount.com" \
  --output-file="$CLOUDSDK_CONFIG/gcp-wif.json" || return 1
export CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE="$CLOUDSDK_CONFIG/gcp-wif.json"
# Obtain fresh hub credentials per gcloud invocation without putting secrets
# in shell traces, process arguments, or the shared step directory.
GCP_AWS_STS_GCLOUD=$(command -v gcloud) || return 1
export GCP_AWS_STS_GCLOUD
mkdir "$gcp_auth_dir/bin" || return 1
cat > "$gcp_auth_dir/bin/gcloud" <<'PY' || return 1
#!/usr/bin/env python3
import json
import os
import subprocess
import sys

creds = json.loads(subprocess.check_output([
    os.environ["GCP_AWS_STS_AWS"], "configure", "export-credentials", "--profile", "hub",
]))
os.environ.update(AWS_ACCESS_KEY_ID=creds["AccessKeyId"],
                  AWS_SECRET_ACCESS_KEY=creds["SecretAccessKey"],
                  AWS_SESSION_TOKEN=creds["SessionToken"])
os.execv(os.environ["GCP_AWS_STS_GCLOUD"], ["gcloud", *sys.argv[1:]])
PY
chmod +x "$gcp_auth_dir/bin/gcloud" || return 1
export PATH="$gcp_auth_dir/bin:$PATH"
LOGIN
