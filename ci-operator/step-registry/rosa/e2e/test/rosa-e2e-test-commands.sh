#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

log(){
    echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

# For private clusters the API server is not reachable directly; a preceding
# step (rosa-cluster-credentials-backplane) writes proxy-conf.sh so oc / e2e.test
# traffic is routed to the backplane endpoint through the corp proxy. This is a
# no-op for public clusters, which do not create the file.
if [[ -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
  log "Private cluster detected, sourcing proxy configuration"
  # shellcheck disable=SC1091
  source "${SHARED_DIR}/proxy-conf.sh"
fi

# When a kubeconfig has been provisioned in SHARED_DIR (e.g. via backplane for
# private clusters), hand it to the test binary directly.
if [[ -s "${SHARED_DIR}/kubeconfig" ]]; then
  export KUBECONFIG="${SHARED_DIR}/kubeconfig"
  log "Using provisioned kubeconfig at ${KUBECONFIG}"
fi

# Configure AWS
AWSCRED="${CLUSTER_PROFILE_DIR}/.awscred"
if [[ -f "${AWSCRED}" ]]; then
  export AWS_SHARED_CREDENTIALS_FILE="${AWSCRED}"
  export AWS_DEFAULT_REGION="${REGION:-${LEASED_RESOURCE}}"
else
  log "No AWS credentials found in cluster profile"
fi

# Pass OCM credentials to the test binary for its SDK connection.
SSO_CLIENT_ID=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-id" 2>/dev/null || true)
SSO_CLIENT_SECRET=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-secret" 2>/dev/null || true)
ROSA_TOKEN=$(cat "${CLUSTER_PROFILE_DIR}/ocm-token" 2>/dev/null || true)

if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  export OCM_CLIENT_ID="${SSO_CLIENT_ID}"
  export OCM_CLIENT_SECRET="${SSO_CLIENT_SECRET}"
elif [[ -n "${ROSA_TOKEN}" ]]; then
  export OCM_TOKEN="${ROSA_TOKEN}"
else
  log "No OCM credentials found in cluster profile"
  exit 1
fi

# Get cluster info from shared dir
CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
log "Testing cluster: ${CLUSTER_ID}"

export OCM_ENV="${OCM_LOGIN_ENV}"
export CLUSTER_ID
export AWS_REGION="${REGION:-${LEASED_RESOURCE}}"

# Prefer the Backplane MC kubeconfig over the direct credentials.
for mc_kubeconfig in "${SHARED_DIR}/mc-kubeconfig" "${SHARED_DIR}/hs-mc.kubeconfig"; do
  [[ -s "${mc_kubeconfig}" ]] || continue
  if ! KUBECONFIG="${mc_kubeconfig}" oc whoami --request-timeout=30s &>/dev/null; then
    log "WARNING: shared management cluster kubeconfig ${mc_kubeconfig##*/} failed validation"
    continue
  fi
  export MC_KUBECONFIG="${mc_kubeconfig}"
  if [[ -s "${SHARED_DIR}/mc-cluster-id" ]]; then
    MANAGEMENT_CLUSTER_ID=$(<"${SHARED_DIR}/mc-cluster-id")
    export MANAGEMENT_CLUSTER_ID
  fi
  log "Using shared management cluster kubeconfig ${mc_kubeconfig##*/}"
  break
done
if [[ -s "${SHARED_DIR}/sc-kubeconfig" ]]; then
  if KUBECONFIG="${SHARED_DIR}/sc-kubeconfig" oc whoami --request-timeout=30s &>/dev/null; then
    export SC_KUBECONFIG="${SHARED_DIR}/sc-kubeconfig"
    if [[ -s "${SHARED_DIR}/sc-cluster-id" ]]; then
      SERVICE_CLUSTER_ID=$(<"${SHARED_DIR}/sc-cluster-id")
      export SERVICE_CLUSTER_ID
    fi
    log "Using shared service cluster kubeconfig"
  else
    log "WARNING: shared service cluster kubeconfig failed validation, skipping SC access"
  fi
fi

# Run tests
GINKGO_ARGS=("--ginkgo.junit-report=${ARTIFACT_DIR}/junit-rosa-e2e.xml" "--ginkgo.v")
log "LABEL_FILTER='${LABEL_FILTER:-}'"
if [[ -n "${LABEL_FILTER:-}" ]]; then
  GINKGO_ARGS+=("--ginkgo.label-filter=${LABEL_FILTER}")
fi

if [[ -n "${CLUSTER_TOPOLOGY:-}" ]]; then
  export CLUSTER_TOPOLOGY
fi

if [[ -n "${EXCLUDE_CLUSTER_OPERATORS:-}" ]]; then
  export EXCLUDE_CLUSTER_OPERATORS
fi

log "Running rosa-e2e tests: /usr/local/bin/e2e.test ${GINKGO_ARGS[*]}"
/usr/local/bin/e2e.test "${GINKGO_ARGS[@]}"

log "Tests complete. Results at ${ARTIFACT_DIR}/junit-rosa-e2e.xml"
