#!/bin/bash
set -euo pipefail

if [[ -f "${SHARED_DIR}/skip-work-steps" ]]; then
  echo "Skipping work step: skip-work-steps marker is present."
  exit 0
fi

export PATH="/cli:${PATH}"

# A workflow can require an exact version handoff. Validate it before touching
# the hypervisor, independently of the workflow that supplied the request.
REQUESTED_DPF_OPENSHIFT_VERSION=""
if [[ -f "${SHARED_DIR}/dpf-openshift-version" ]]; then
  DPF_OPENSHIFT_VERSION="$(tr -d '[:space:]' < "${SHARED_DIR}/dpf-openshift-version")"
  if [[ -z "${DPF_OPENSHIFT_VERSION}" ]]; then
    echo "ERROR: ${SHARED_DIR}/dpf-openshift-version is empty"
    exit 1
  fi
  if [[ ! "${DPF_OPENSHIFT_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9._-]*)?$ ]]; then
    echo "ERROR: invalid OpenShift version '${DPF_OPENSHIFT_VERSION}'"
    exit 1
  fi
  export DPF_OPENSHIFT_VERSION
  REQUESTED_DPF_OPENSHIFT_VERSION="${DPF_OPENSHIFT_VERSION}"
  DPF_SKIP_CI_PAYLOAD=true
  echo "Using OpenShift version ${DPF_OPENSHIFT_VERSION} from shared dir"
elif [[ "${DPF_REQUIRE_SHARED_OPENSHIFT_VERSION:-false}" == "true" ]]; then
  echo "ERROR: workflow requires ${SHARED_DIR}/dpf-openshift-version"
  exit 1
fi

# Signed jobs can hand off a release selected from the driver's kernel.
# Check the pull spec and release metadata before connecting to the lab.
REQUESTED_DPF_RELEASE_PAYLOAD=""
if [[ -f "${SHARED_DIR}/dpf-release-payload" ]]; then
  if [[ "${DPF_ALLOW_SHARED_RELEASE_PAYLOAD:-false}" != "true" ]]; then
    echo "ERROR: workflow does not allow ${SHARED_DIR}/dpf-release-payload"
    exit 1
  fi
  if [[ -z "${REQUESTED_DPF_OPENSHIFT_VERSION}" ]]; then
    echo "ERROR: dpf-release-payload requires dpf-openshift-version"
    exit 1
  fi
  REQUESTED_DPF_RELEASE_PAYLOAD="$(<"${SHARED_DIR}/dpf-release-payload")"
  if [[ ! "${REQUESTED_DPF_RELEASE_PAYLOAD}" =~ ^quay\.io/openshift-release-dev/ocp-release@sha256:[0-9a-f]{64}$ ]]; then
    echo "ERROR: dpf-release-payload must be an OpenShift release image on quay.io/openshift-release-dev/ocp-release pinned by digest"
    exit 1
  fi
  if ! payload_metadata=$(oc adm release info "${REQUESTED_DPF_RELEASE_PAYLOAD}" \
    --registry-config="${CLUSTER_PROFILE_DIR}/openshift-pull-secret" \
    --filter-by-os=linux/amd64 -o 'jsonpath={.metadata.version}{" "}{.config.os}{"/"}{.config.architecture}'); then
    echo "ERROR: failed to read the OpenShift release payload"
    exit 1
  fi
  if [[ "${payload_metadata}" != "${REQUESTED_DPF_OPENSHIFT_VERSION} linux/amd64" ]]; then
    echo "ERROR: release payload must match OpenShift ${REQUESTED_DPF_OPENSHIFT_VERSION} on linux/amd64"
    exit 1
  fi
fi

echo "Checking access to SHARED_DIR ..."
echo "Testing SHARED_DIR" > ${SHARED_DIR}/testing.txt
ls -ltra ${SHARED_DIR}
cat ${SHARED_DIR}/testing.txt

CLUSTER_NAME=$(cat "${CLUSTER_PROFILE_DIR}/cluster-name")

# Configuration
REMOTE_HOST=$(cat ${CLUSTER_PROFILE_DIR}/remote-host)

echo "Setting up SSH access to DPF hypervisor"

# Prepare SSH key from Vault (add trailing newline if missing)
echo "Configuring SSH private key..."
cat ${CLUSTER_PROFILE_DIR}/private-key | base64 -d > /tmp/id_rsa
echo "" >> /tmp/id_rsa
chmod 600 /tmp/id_rsa

# Define SSH command with explicit options (don't rely on ~/.ssh/config)
SSH_OPTS="-i /tmp/id_rsa -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=30 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 -o BatchMode=yes"

# Test SSH connection
echo "Testing SSH connection to DPF hypervisor..."
if ssh ${SSH_OPTS} root@${REMOTE_HOST} echo 'SSH connection successful'; then
  echo "SSH setup complete and tested successfully"
else
  echo "ERROR: Failed to connect to DPF hypervisor"
  exit 1
fi

OPENSHIFT_DPF_GITHUB_REPO_URL="https://github.com/rh-ecosystem-edge/openshift-dpf.git"
REMOTE_MAIN_WORK_DIR="/root/${CLUSTER_NAME}/ci"

# Check if target bastion is in maintenance mode
if ssh ${SSH_OPTS} root@${REMOTE_HOST} "test -f /root/${CLUSTER_NAME}/pause"; then
  echo "The cluster is in maintenance mode. Remove the file /root/${CLUSTER_NAME}/pause in the bastion host when the maintenance is over"
  touch "${ARTIFACT_DIR}/pause"
  exit 1
fi

# store last openshift-dpf install dir on hypervisor
REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION="/root/${CLUSTER_NAME}/ci/last-openshift-dpf-dir.sh"

echo "Deploying OpenShift cluster with DPF on hypervisor"
echo "Remote Main Working directory on hypervisor: ${REMOTE_MAIN_WORK_DIR}"
echo "Cluster name: ${CLUSTER_NAME}"

# Verify remote work directory exists
echo "Verifying remote work directory exists..."
if ! ssh ${SSH_OPTS} root@${REMOTE_HOST} "test -d ${REMOTE_MAIN_WORK_DIR}"; then
  echo "ERROR: Remote work directory ${REMOTE_MAIN_WORK_DIR} does not exist on hypervisor"
  exit 1
fi
echo "Remote work directory verified: ${REMOTE_MAIN_WORK_DIR}"

# logs directory for artifacts on the remote host
REMOTE_LOGS_DIR="${REMOTE_MAIN_WORK_DIR}/deployment-logs"
echo "Remote logs directory on hypervisor: ${REMOTE_LOGS_DIR}"

datetime_string=$(date +"%Y-%m-%d_%H-%M-%S")

CLEAN_ALL_LOG="${REMOTE_LOGS_DIR}/make_clean-all_${datetime_string}.log"
echo "Remote make clean-all logs directory on hypervisor: ${CLEAN_ALL_LOG}"

DEPLOYMENT_LOG="${REMOTE_LOGS_DIR}/make_${DPF_DEPLOY_MAKE_TARGET}_${datetime_string}.log"
echo "Remote deployment logs directory on hypervisor: ${DEPLOYMENT_LOG}"
echo "Deploy make target: ${DPF_DEPLOY_MAKE_TARGET}"


# Git clone the dpf-openshift repo on hypervisor
if ssh ${SSH_OPTS} root@${REMOTE_HOST} "ls -ltr; \
  cd ${REMOTE_MAIN_WORK_DIR}; \
  mkdir -p openshift-dpf-${datetime_string}; \
  cd openshift-dpf-${datetime_string}; \
  git clone -b ${OPENSHIFT_DPF_BRANCH} ${OPENSHIFT_DPF_GITHUB_REPO_URL}"; then
  # need more checks to ensure repo was git cloned successfully
  echo "Git clone openshift-dpf repo was successful"
else
  echo "Git clone openshift-dpf repo failed"
  exit 1
fi

# If running in a PR job for openshift-dpf, checkout the PR branch
if [[ -n "${PULL_NUMBER:-}" ]] && [[ "${REPO_NAME:-}" == "openshift-dpf" ]]; then
  echo "PR job detected: checking out PR #${PULL_NUMBER} on the remote host"
  if ssh ${SSH_OPTS} root@${REMOTE_HOST} "cd ${REMOTE_MAIN_WORK_DIR}/openshift-dpf-${datetime_string}/openshift-dpf; \
    git fetch origin pull/${PULL_NUMBER}/head:pr-${PULL_NUMBER} && \
    git checkout pr-${PULL_NUMBER} && \
    git rebase origin/${OPENSHIFT_DPF_BRANCH}"; then
    echo "Successfully checked out PR #${PULL_NUMBER}"
  else
    echo "ERROR: Failed to checkout PR #${PULL_NUMBER}"
    exit 1
  fi
fi

REMOTE_WORK_DIR="${REMOTE_MAIN_WORK_DIR}/openshift-dpf-${datetime_string}"
echo "Remote Working directory on hypervisor: ${REMOTE_WORK_DIR}"

# Copy kubeconfig to SHARED_DIR on exit so must-gather can reach the
# cluster even when the deployment fails partway through.
copy_kubeconfig() {
  echo "Attempting to copy kubeconfig from hypervisor to SHARED_DIR..."
  if scp ${SSH_OPTS} root@${REMOTE_HOST}:${REMOTE_WORK_DIR}/openshift-dpf/kubeconfig.${CLUSTER_NAME} /tmp/kubeconfig.${CLUSTER_NAME} 2>/dev/null &&
     cp /tmp/kubeconfig.${CLUSTER_NAME} "${SHARED_DIR}/kubeconfig"; then
    echo "Kubeconfig copied to \${SHARED_DIR}/kubeconfig"
  else
    echo "WARNING: Could not copy kubeconfig to SHARED_DIR (file may not exist yet)"
  fi

  echo "Attempting to copy .env from hypervisor to SHARED_DIR..."
  if scp ${SSH_OPTS} root@${REMOTE_HOST}:${REMOTE_WORK_DIR}/openshift-dpf/.env "${SHARED_DIR}/.env" 2>/dev/null &&
     sed -i 's/^PAYLOAD_URL=.*$/PAYLOAD_URL=/' "${SHARED_DIR}/.env"; then
    echo ".env copied to \${SHARED_DIR}/.env"
  else
    echo "WARNING: Could not copy .env to SHARED_DIR (file may not exist yet)"
  fi
}
trap copy_kubeconfig EXIT

echo "Checking if github repo branch was cloned successfully"
if ssh ${SSH_OPTS} root@${REMOTE_HOST} "ls -ltr; \
  cd ${REMOTE_WORK_DIR}/openshift-dpf; \
  git status; \
  git log -1"; then
  echo "Git repository verified successfully"
else
  echo "ERROR: Failed to verify git repository at ${REMOTE_WORK_DIR}/openshift-dpf"
  exit 1
fi

echo "Verify last-openshift-dpf-dir.sh file exists..."
if ! ssh ${SSH_OPTS} root@${REMOTE_HOST} "test -f ${REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION}"; then
  echo "WARNING: File ${REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION} does not exist, creating it..."
  if ! ssh ${SSH_OPTS} root@${REMOTE_HOST} "echo 'LAST_OPENSHIFT_DPF=${REMOTE_WORK_DIR}/openshift-dpf' > ${REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION}"; then
    echo "ERROR: Failed to create ${REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION}"
    exit 1
  fi
  echo "File created successfully"
else
  echo "Update hypervisor file ${REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION} with path to latest openshift-dpf install dir"
  if ssh ${SSH_OPTS} root@${REMOTE_HOST} "cd ${REMOTE_MAIN_WORK_DIR}; \
    sed -i 's|LAST_OPENSHIFT_DPF=.*|LAST_OPENSHIFT_DPF=${REMOTE_WORK_DIR}/openshift-dpf|' last-openshift-dpf-dir.sh"; then
    echo "Updated variable LAST_OPENSHIFT_DPF with path '${REMOTE_WORK_DIR}/openshift-dpf' in hypervisor file '${REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION}'"
  else
    echo "ERROR: Failed to update variable LAST_OPENSHIFT_DPF in hypervisor file '${REMOTE_LAST_OPENSHIFT_DPF_DIR_LOCATION}'"
    exit 1
  fi
fi

# Generate the .env file using the env.user file on hypervisor
echo "Verify env.user_${CLUSTER_NAME} source file exists on hypervisor ..."
if ! ssh ${SSH_OPTS} root@${REMOTE_HOST} "test -f ${REMOTE_MAIN_WORK_DIR}/env/env.user_${CLUSTER_NAME}"; then
  echo "ERROR: File env.user_${CLUSTER_NAME} file does not exist: ${REMOTE_MAIN_WORK_DIR}/env/env.user_${CLUSTER_NAME}"
  exit 1
fi

echo "File ${REMOTE_MAIN_WORK_DIR}/env/env.user_${CLUSTER_NAME} was found on hypervisor"

echo "Copy the env.user file in ${REMOTE_MAIN_WORK_DIR}/env to ${REMOTE_WORK_DIR}/openshift-dpf, source the file, then generate .env file"
if [[ -n "${REQUESTED_DPF_RELEASE_PAYLOAD}" ]]; then
  PAYLOAD_URL="${REQUESTED_DPF_RELEASE_PAYLOAD}"
  echo "Using the selected release payload for on-prem Assisted Installer"
elif [[ "${DPF_SKIP_CI_PAYLOAD:-false}" == "true" ]]; then
  PAYLOAD_URL=""
  echo "DPF_SKIP_CI_PAYLOAD is set; skipping CI release payload injection"
else
  PAYLOAD_URL="${RELEASE_IMAGE_LATEST:-}"
fi
if [[ -n "${PAYLOAD_URL}" ]]; then
  echo "PAYLOAD_URL is set"
else
  echo "PAYLOAD_URL is unset"
fi

# Merge CI registry credentials into the pull secret so the cluster can
# access the Prow-internal registry (registry.buildXX.ci.openshift.org).
if [[ -n "${PAYLOAD_URL}" ]]; then
  echo "Merging CI registry credentials into pull secret on hypervisor..."
  PULL_SECRET_SRC="${CLUSTER_PROFILE_DIR}/openshift-pull-secret"
  if [[ ! -f "${PULL_SECRET_SRC}" ]]; then
    echo "ERROR: ${PULL_SECRET_SRC} not found"
    exit 1
  fi
  cp "${PULL_SECRET_SRC}" /tmp/pull-secret.json
  oc registry login --to=/tmp/pull-secret.json
  REMOTE_PULL_SECRET=$(ssh ${SSH_OPTS} root@${REMOTE_HOST} "set -ea; source ${REMOTE_MAIN_WORK_DIR}/env/env.user_${CLUSTER_NAME}; set +a; PS=\${OPENSHIFT_PULL_SECRET:-openshift_pull.json}; [[ \"\$PS\" = /* ]] && echo \"\$PS\" || echo \"${REMOTE_WORK_DIR}/openshift-dpf/\$PS\"")
  scp -q ${SSH_OPTS} /tmp/pull-secret.json root@${REMOTE_HOST}:"${REMOTE_PULL_SECRET}"
  echo "Pull secret with CI registry credentials copied to ${REMOTE_PULL_SECRET}"
  rm -f /tmp/pull-secret.json
fi

# Validate DPF_INSTALLER_ENABLED before it reaches the hypervisor
case "${DPF_INSTALLER_ENABLED:-}" in
  true|false|"") ;;
  *) echo "ERROR: DPF_INSTALLER_ENABLED must be true or false (got '${DPF_INSTALLER_ENABLED}')" >&2; exit 1 ;;
esac

generate_env_args=()
case "${ZT_DEPLOY_TENANT_CLUSTER:-}" in
  true|false) generate_env_args+=("ZT_DEPLOY_TENANT_CLUSTER=${ZT_DEPLOY_TENANT_CLUSTER}") ;;
  "") ;;
  *) echo "ERROR: ZT_DEPLOY_TENANT_CLUSTER must be true, false, or empty" >&2; exit 1 ;;
esac
if [[ ${VERIFY_MAX_RETRIES:-} =~ ^[1-9][0-9]*$ ]]; then
  generate_env_args+=("VERIFY_MAX_RETRIES=${VERIFY_MAX_RETRIES}")
elif [[ -n "${VERIFY_MAX_RETRIES:-}" ]]; then
  echo "ERROR: VERIFY_MAX_RETRIES must be a positive integer" >&2
  exit 1
fi
if ssh ${SSH_OPTS} root@${REMOTE_HOST} "export PAYLOAD_URL='${PAYLOAD_URL}'; \
  export DPF_OPENSHIFT_VERSION='${DPF_OPENSHIFT_VERSION:-}'; \
  export DPF_INSTALLER_ENABLED='${DPF_INSTALLER_ENABLED:-false}'; \
  cp ${REMOTE_MAIN_WORK_DIR}/env/env.user_${CLUSTER_NAME} ${REMOTE_WORK_DIR}/openshift-dpf; \
  cd ${REMOTE_WORK_DIR}/openshift-dpf; \
  pwd; \
  set -a; \
  source env.user_${CLUSTER_NAME}; \
  if [[ -n '${REQUESTED_DPF_OPENSHIFT_VERSION}' ]]; then \
    export DPF_OPENSHIFT_VERSION='${REQUESTED_DPF_OPENSHIFT_VERSION}'; \
    export PAYLOAD_URL='${REQUESTED_DPF_RELEASE_PAYLOAD}'; \
  fi; \
  if [[ -n \"\${DPF_OPENSHIFT_VERSION:-}\" ]]; then \
    export OPENSHIFT_VERSION=\"\${DPF_OPENSHIFT_VERSION}\"; \
  fi; \
  set +a; \
  make generate-env ${generate_env_args[*]} && \
  ls -ltra .env"; then
  echo ".env file from sourced env.user_${CLUSTER_NAME} was generated successfully"
else
  echo "ERROR: Failed to generate .env file from sourced env.user_${CLUSTER_NAME} file"
  exit 1
fi

echo "Create logs dir on the remote host"
if ssh ${SSH_OPTS} root@${REMOTE_HOST} "mkdir -p ${REMOTE_LOGS_DIR}; cd ${REMOTE_LOGS_DIR}; pwd"; then
  echo "Logs directory created successfully at ${REMOTE_LOGS_DIR}"
else
  echo "ERROR: Failed to create logs directory at ${REMOTE_LOGS_DIR}"
  exit 1
fi

echo "Updating variables to use correct file paths with timestamps in .env file"
# Using delimiter '|' since we have '/' in the patterns
if ssh ${SSH_OPTS} root@${REMOTE_HOST} "cd ${REMOTE_WORK_DIR}/openshift-dpf; sed -i 's|^KUBECONFIG=.*|KUBECONFIG=${REMOTE_WORK_DIR}/openshift-dpf/kubeconfig-mno|' ${REMOTE_WORK_DIR}/openshift-dpf/.env"; then
  echo "KUBECONFIG variable updated successfully in .env file"
else
  echo "ERROR: Failed to update KUBECONFIG variable in .env file"
  exit 1
fi

# Override dpf-hcp-provisioner-operator image if a CI-built override was provided
if [[ -f "${SHARED_DIR}/dpf-hcp-provisioner-operator-override" ]]; then
  OVERRIDE_IMAGE=$(cat "${SHARED_DIR}/dpf-hcp-provisioner-operator-override")
  if [[ -n "${OVERRIDE_IMAGE}" ]]; then
    OVERRIDE_REPO="${OVERRIDE_IMAGE%:*}"
    OVERRIDE_TAG="${OVERRIDE_IMAGE##*:}"
    echo "Overriding dpf-hcp-provisioner-operator image: repo=${OVERRIDE_REPO} tag=${OVERRIDE_TAG}"
    if ssh ${SSH_OPTS} root@${REMOTE_HOST} "cd ${REMOTE_WORK_DIR}/openshift-dpf; \
      sed -i 's|DPF_HCP_PROVISIONER_OPERATOR_IMAGE_REPO=.*|DPF_HCP_PROVISIONER_OPERATOR_IMAGE_REPO=${OVERRIDE_REPO}|' .env; \
      sed -i 's|DPF_HCP_PROVISIONER_OPERATOR_IMAGE_TAG=.*|DPF_HCP_PROVISIONER_OPERATOR_IMAGE_TAG=${OVERRIDE_TAG}|' .env"; then
      echo "dpf-hcp-provisioner-operator image override applied successfully"
    else
      echo "ERROR: Failed to apply dpf-hcp-provisioner-operator image override"
      exit 1
    fi
  fi
fi

echo "Copying .env from hypervisor to artifacts..."
if scp ${SSH_OPTS} root@${REMOTE_HOST}:${REMOTE_WORK_DIR}/openshift-dpf/.env /tmp/.env.full 2>/dev/null; then
  if grep -q '^DPF_DEPLOYMENT_MODE=zero-trust$' /tmp/.env.full; then
    sed -E '
      /^WORKER_[0-9]+_NAME=/! { /^WORKER_[0-9]+_/d; }
      /^ZT_/d
      /^DPU[0-9]+_SERIAL=/d
      /(^|_)(IP|IPS|VIP|PASSWORDS?|PASSWDS?|PASS)(_|=)/d
      /=[^=]*([0-9]{1,3}\.){3}[0-9]{1,3}([^0-9]|$)/d
    ' /tmp/.env.full > "${ARTIFACT_DIR}/.env"
  else
    sed -E '/^WORKER_[0-9]+_NAME=/!{ /^WORKER_[0-9]+_/d }' /tmp/.env.full > "${ARTIFACT_DIR}/.env"
  fi
  rm -f /tmp/.env.full
else
  echo "WARNING: Failed to copy .env to artifacts"
fi


# Deployment must survive a lost SSH session without starting make again.
run_remote_deployment() {
  local result_file="${DEPLOYMENT_LOG}.exit-status"
  local result chunk offset=1 deadline=$((SECONDS + 10800))
  chunk=$(mktemp) || return 1

  if ssh ${SSH_OPTS} root@${REMOTE_HOST} bash -s -- "${REMOTE_WORK_DIR}/openshift-dpf" "${DPF_DEPLOY_MAKE_TARGET}" "${DEPLOYMENT_LOG}" "${result_file}" <<'REMOTE'
nohup bash -c '
  set -o pipefail
  (cd "$1" && make "$2") > "$3" 2>&1
  rc=$?
  printf "%s\n" "$rc" > "$4.tmp"
  mv "$4.tmp" "$4"
' dpf-deploy "$1" "$2" "$3" "$4" </dev/null >/dev/null 2>&1 &
REMOTE
  then
    echo "Deployment started on hypervisor"
  else
    echo "WARNING: Deployment launch SSH exited with status $?; checking the remote result without relaunching"
  fi

  while (( SECONDS < deadline )); do
    if result=$(ssh ${SSH_OPTS} root@${REMOTE_HOST} "if test -f '${result_file}'; then cat '${result_file}'; else echo running; fi"); then
      if ssh ${SSH_OPTS} root@${REMOTE_HOST} "tail -c +${offset} '${DEPLOYMENT_LOG}'" > "${chunk}"; then
        cat "${chunk}"
        offset=$((offset + $(wc -c < "${chunk}")))
      else
        echo "WARNING: Reading deployment log over SSH failed with status $?; will retry"
      fi

      if [[ "${result}" == "0" ]]; then
        rm -f "${chunk}"
        return 0
      elif [[ "${result}" != "running" ]]; then
        echo "ERROR: Remote deployment returned exit status '${result}'"
        rm -f "${chunk}"
        return 1
      fi
    else
      echo "WARNING: Reading deployment status over SSH failed with status $?; will reconnect"
    fi
    sleep 30
  done

  echo "ERROR: No completed deployment result received within 3 hours; remote deployment may still be running"
  rm -f "${chunk}"
  return 1
}

# SSH session to hypervisor
echo "Starting DPF deployment with 'make ${DPF_DEPLOY_MAKE_TARGET}'..."
echo "Logs will be saved to: ${DEPLOYMENT_LOG}"


# Execute `make clean-all` on hypervisor with comprehensive logging
if ssh ${SSH_OPTS} root@${REMOTE_HOST} "set -euo pipefail; \
  ls -ltr; \
  cd ${REMOTE_WORK_DIR}/openshift-dpf ; \
  mkdir -p ${REMOTE_LOGS_DIR} ; \
  make clean-all 2>&1 | tee ${CLEAN_ALL_LOG}"; then

  CLEAN_ALL_SUCCESS=true
  echo "DPF pre-deployment clean-all completed successfully.  CLEAN_ALL_SUCCESS is set to: ${CLEAN_ALL_SUCCESS}"

  echo "Sleeping for 300 seconds ...."
  sleep 300

  # Execute the configured make target on hypervisor with comprehensive logging
  echo "Execute make ${DPF_DEPLOY_MAKE_TARGET} on hypervisor with comprehensive logging"

  if run_remote_deployment; then

    DEPLOYMENT_SUCCESS=true

    echo "DPF deployment completed successfully, DEPLOYMENT_SUCCESS is set to: ${DEPLOYMENT_SUCCESS}"
    printf '%s\n' "${REMOTE_WORK_DIR}/openshift-dpf" > "${SHARED_DIR}/dpf-deployment-dir"

  else
    DEPLOYMENT_SUCCESS=false
    echo "ERROR: DPF deployment failed, DEPLOYMENT_SUCCESS is set to: ${DEPLOYMENT_SUCCESS}"
    echo "Check deployment logs at: ${DEPLOYMENT_LOG}"
    exit 1
  fi

else
  CLEAN_ALL_SUCCESS=false
  echo "DPF pre-deployment clean-all failed, CLEAN_ALL_SUCCESS is set to: ${CLEAN_ALL_SUCCESS}"
  exit 1
fi

# To Do: add basic oc commands to verify the deploy make target passed

