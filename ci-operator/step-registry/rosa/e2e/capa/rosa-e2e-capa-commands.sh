#!/bin/bash

set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"

# Ansible requires Python, so it must be present in this image — fail fast if not.
PYTHON=$(command -v python3 || command -v python || true)
if [[ -z "${PYTHON}" ]]; then
  echo "ERROR: no python3 or python found in PATH" >&2
  exit 1
fi

# Load sensitive credentials from mounted secrets — disable tracing to prevent log exposure
[[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
set +x

OCM_CLIENT_ID=$(cat /var/run/rosa-hcp-e2e-secrets/ocmClientID)
OCM_CLIENT_SECRET=$(cat /var/run/rosa-hcp-e2e-secrets/ocmClientSecret)
OCM_API_URL=$(cat /var/run/rosa-hcp-e2e-secrets/ocmApiUrl)
QUAY_USER=$(cat /var/run/rosa-hcp-e2e-secrets/quayUsername)
QUAY_PASS=$(cat /var/run/rosa-hcp-e2e-secrets/quayPassword)
AWS_ACCESS_KEY_ID=$(grep aws_access_key_id /var/run/rosa-e2e-aws-creds/awsEncodedCredentials | awk -F= '{print $2}' | tr -d ' ')
AWS_SECRET_ACCESS_KEY=$(grep aws_secret_access_key /var/run/rosa-e2e-aws-creds/awsEncodedCredentials | awk -F= '{print $2}' | tr -d ' ')
AWS_ACCOUNT_ID=$(cat /var/run/rosa-e2e-aws-creds/awsAccountId)
export OCM_CLIENT_ID OCM_CLIENT_SECRET OCM_API_URL AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ACCOUNT_ID
export QUAY_USER QUAY_PASS

$WAS_TRACING && set -x || true

# Diagnostics for the runtime clone below. That clone resolves a public host
# through the build cluster's DNS, and a resolution failure aborts this step
# before any test runs, leaving no record of what this container could resolve.
# On clone failure only, record the clone's own exit code together with a
# fixed-token summary of a short DNS probe from this same container.
# Only the tokens below are ever written: resolver file contents, addresses,
# search domains, environment values, probe output and Git traces are
# deliberately never captured, because this artifact is published publicly.
CLONE_DNS_PROBE_HOST="github.com"
CLONE_DNS_PROBE_TIMEOUT_SECONDS=5
CLONE_DIAGNOSTICS_FILE="clone-dns-diagnostics.txt"

# Print the host of the configured clone URL, lowercased and stripped of its
# scheme, userinfo, port and path. The result is only ever compared against the
# known public host, never logged, so an internal host name cannot leak.
clone_url_host() {
  local host="${ROSA_HCP_E2E_REPO}"
  host="${host#*://}"
  host="${host%%/*}"
  host="${host##*@}"
  host="${host%%:*}"
  printf '%s' "${host,,}"
}

# Print exactly one fixed token for a time-bounded lookup of the known public
# host in the given getent database: resolved, unresolved, timeout or
# unavailable. All probe output is discarded so nothing it prints can reach the
# artifact. A lookup that ignores SIGTERM is killed, so each call returns within
# roughly CLONE_DNS_PROBE_TIMEOUT_SECONDS.
probe_dns_token() {
  local database="$1" status=0

  if ! command -v timeout >/dev/null 2>&1 || ! command -v getent >/dev/null 2>&1; then
    printf '%s' 'unavailable'
    return 0
  fi

  timeout -k 2 "${CLONE_DNS_PROBE_TIMEOUT_SECONDS}" getent "${database}" "${CLONE_DNS_PROBE_HOST}" \
    >/dev/null 2>&1 || status=$?

  # getent exits 2 when the name is not found, but 1 and 3 mean its arguments or
  # the database itself were rejected, which says nothing about resolution.
  case "${status}" in
    0) printf '%s' 'resolved' ;;
    124 | 137) printf '%s' 'timeout' ;;
    1 | 3 | 125 | 126 | 127) printf '%s' 'unavailable' ;;
    *) printf '%s' 'unresolved' ;;
  esac
}

# Best effort: this must never fail the step or change the clone's exit code.
# Everything runs in a subshell that disables tracing before it touches the
# configured clone URL or the artifact path, so that under `set -x` the
# diagnostics add neither of those values to the publicly retained step log.
# Using a subshell also leaves the caller's shell options and variables
# untouched.
write_clone_diagnostics() {
  (
    set +x

    clone_status="$1"
    artifact_dir="${ARTIFACT_DIR:-}"
    target="not-applicable"
    lookup="skipped"
    lookup_ipv4="skipped"

    [[ -n "${artifact_dir}" && -d "${artifact_dir}" ]] || exit 0

    # Probe only the single known public host, so a different clone target is
    # neither probed nor named in a public artifact.
    if [[ "$(clone_url_host)" == "${CLONE_DNS_PROBE_HOST}" ]]; then
      target="${CLONE_DNS_PROBE_HOST}"
      lookup="$(probe_dns_token ahosts)"
      lookup_ipv4="$(probe_dns_token ahostsv4)"
    fi

    # stderr is redirected first so that a failure of the redirection that
    # follows cannot print the artifact path into the step log.
    {
      echo "# rosa-e2e-capa runtime clone diagnostics"
      echo "# The lookups below ran after the clone had already failed, so they"
      echo "# report resolution at that later moment and are not proof of the"
      echo "# cause. They go through NSS, so a hosts-file or cache hit also reads"
      echo "# as resolved."
      echo "schema_version=1"
      echo "clone_exit_code=${clone_status}"
      echo "dns_probe_target=${target}"
      echo "dns_probe_timeout_seconds=${CLONE_DNS_PROBE_TIMEOUT_SECONDS}"
      echo "dns_probe_lookup=${lookup}"
      echo "dns_probe_lookup_ipv4=${lookup_ipv4}"
    } 2>/dev/null > "${artifact_dir}/${CLONE_DIAGNOSTICS_FILE}" || exit 0

    echo "Wrote ${CLONE_DIAGNOSTICS_FILE} to the step artifacts."
  ) || return 0
}

# Clone rosa-hcp-e2e-test repository
WORK_DIR=$(mktemp -d)
echo "Cloning ${ROSA_HCP_E2E_REPO} (branch: ${ROSA_HCP_E2E_BRANCH})..."
CLONE_STATUS=0
git clone --depth=1 --branch "${ROSA_HCP_E2E_BRANCH}" "${ROSA_HCP_E2E_REPO}" "${WORK_DIR}/rosa-hcp-e2e-test" || CLONE_STATUS=$?
if [[ ${CLONE_STATUS} -ne 0 ]]; then
  # Diagnostics only: the clone is not retried and its exit code is unchanged.
  write_clone_diagnostics "${CLONE_STATUS}" || true
  exit "${CLONE_STATUS}"
fi
cd "${WORK_DIR}/rosa-hcp-e2e-test"

# Install Python dependencies
if [[ -f "requirements.txt" ]]; then
  echo "Installing Python requirements..."
  "${PYTHON}" -m pip install -r requirements.txt
fi

# Install Ansible collection/role dependencies
if [[ -f "requirements.yml" ]]; then
  echo "Installing Ansible requirements..."
  ansible-galaxy install -r requirements.yml
fi

# Install jq
if ! command -v jq &>/dev/null; then
  echo "Installing jq..."
  JQ_SHA256="5942c9b0934e510ee61eb3e30273f1b3fe2590df93933a93d7c58b81d19c8ff5"
  mkdir -p /tmp/bin
  curl -fsSL --connect-timeout 30 --max-time 60 --retry 3 \
    "https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64" -o /tmp/bin/jq
  echo "${JQ_SHA256}  /tmp/bin/jq" | sha256sum --check --status || {
    echo "ERROR: jq checksum verification failed" >&2
    exit 1
  }
  chmod +x /tmp/bin/jq
  export PATH="/tmp/bin:$PATH"
  echo "jq installed: $(jq --version)"
else
  echo "jq already installed: $(jq --version)"
fi

# Install helm
if ! command -v helm &>/dev/null; then
  echo "Installing helm..."
  HELM_VERSION="3.17.3"
  HELM_SHA256="ee88b3c851ae6466a3de507f7be73fe94d54cbf2987cbaa3d1a3832ea331f2cd"
  HELM_ARCHIVE="helm-v${HELM_VERSION}-linux-amd64.tar.gz"
  curl -fsSL --connect-timeout 30 --max-time 120 --retry 3 \
    "https://get.helm.sh/${HELM_ARCHIVE}" -o "/tmp/${HELM_ARCHIVE}"
  echo "${HELM_SHA256}  /tmp/${HELM_ARCHIVE}" | sha256sum --check --status || {
    echo "ERROR: helm checksum verification failed" >&2
    exit 1
  }
  tar -xzf "/tmp/${HELM_ARCHIVE}" -C /tmp
  mkdir -p /tmp/bin
  mv /tmp/linux-amd64/helm /tmp/bin/helm
  chmod +x /tmp/bin/helm
  export PATH="/tmp/bin:$PATH"
  rm -rf "/tmp/${HELM_ARCHIVE}" "/tmp/${HELM_ARCHIVE}.sha256sum" /tmp/linux-amd64
  echo "Helm installed: $(helm version --short)"
else
  echo "Helm already installed: $(helm version --short)"
fi

# Export test env variables.
export DEPLOYMENT_MODE

# Generate a unique 4-char prefix per run to avoid IAM role name collisions
NAME_PREFIX="ci$(head -c 2 /dev/urandom | od -An -tx1 | tr -d ' ')"

EXTRA_VARS=("-e" "name_prefix=${NAME_PREFIX}")
if [[ -n "${OPENSHIFT_VERSION}" ]]; then
  EXTRA_VARS+=("-e" "openshift_version=${OPENSHIFT_VERSION}")
fi
if [[ -n "${CHANNEL_GROUP}" ]]; then
  EXTRA_VARS+=("-e" "channel_group=${CHANNEL_GROUP}")
fi
if [[ "${RESERVE_UPGRADE_PATH:-}" == "true" ]]; then
  EXTRA_VARS+=("-e" "reserve_upgrade_path=true")
fi
if [[ -n "${CLUSTER_API_INSTALLER_REF:-}" ]]; then
  EXTRA_VARS+=("-e" "cluster_api_installer_ref=${CLUSTER_API_INSTALLER_REF}")
fi

echo "Running rosa-hcp-e2e tests (name_prefix=${NAME_PREFIX})..."
"${PYTHON}" run-test-suite.py ${TEST_SUITE} --ai-agent "${EXTRA_VARS[@]}" 2>&1 | tee "${ARTIFACT_DIR}/rosa-hcp-e2e-test.log"

echo "Tests complete. Results at ${ARTIFACT_DIR}/rosa-hcp-e2e-test.log"
