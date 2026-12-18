#!/bin/bash
set -xuo pipefail

export KUBECONFIG="${SHARED_DIR}/management_cluster_kubeconfig"
export HYPERSHIFT_PLATFORM="azure"
export MANAGED_SERVICE="ARO-HCP"
export AZURE_CREDS="/etc/hypershift-ci-jobs-azurecreds/credentials.json"
export AZURE_SA_TOKEN_ISSUER_KEY_PATH="/etc/hypershift-ci-jobs-azurecreds/serviceaccount-signer.private"
export AZURE_WORKLOAD_IDENTITIES_FILE="/etc/hypershift-ci-jobs-azurecreds/managed-identities.json"

# Disable tracing while reading the OIDC issuer URL to avoid leaking it
{ set +x; } 2>/dev/null
AZURE_OIDC_ISSUER_URL="$(jq -r .oidcIssuerURL /etc/hypershift-ci-jobs-azurecreds/oidc-issuer-url.json)" || exit 1
export AZURE_OIDC_ISSUER_URL
set -x

if [[ -f "${SHARED_DIR}/test-plan.yaml" ]]; then
  export TEST_PLAN="${SHARED_DIR}/test-plan.yaml"
fi

/hypershift/bin/run-tests
