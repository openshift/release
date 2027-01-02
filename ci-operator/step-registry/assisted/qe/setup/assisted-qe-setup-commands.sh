#!/bin/bash
set -euo pipefail
source "${SHARED_DIR}/qe-ssh.sh"
qe_check_pin
ASSISTED_TEST_INFRA_REF=${ASSISTED_TEST_INFRA_REF:-}
ASSISTED_TEST_INFRA_TEST_NAME=${ASSISTED_TEST_INFRA_TEST_NAME:-}
[[ "$QE_FLOW" == api || "$QE_FLOW" == ui-sno ]]
[[ "$ASSISTED_TEST_INFRA_REPO" =~ ^https://github\.com/[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+\.git$ ]]
if [[ "$QE_FLOW" == ui-sno || -n "$ASSISTED_TEST_INFRA_REF" ]]; then
    [[ "$ASSISTED_TEST_INFRA_REF" =~ ^[0-9a-f]{40}$ ]]
fi

[[ "$OCP_MAJOR_VERSION" =~ ^[1-9][0-9]*$ && "$OCP_MINOR_VERSION" =~ ^[0-9]+$ ]]
[[ "$ASSISTED_API_ENDPOINT" =~ ^https://[a-zA-Z0-9.-]+$ ]]
[[ "$BASE_DOMAIN" =~ ^[a-zA-Z0-9.-]+$ ]]
[[ "$ASSISTED_TEST_INFRA_MARKER" =~ ^[a-z0-9_]+$ ]]
[[ "$ASSISTED_TEST_INFRA_TEST_NAME" =~ ^[a-zA-Z0-9_]*$ ]]
for name in ASSISTED_TEST_INFRA_BRANCH KNI_ASSISTED_INSTALLER_AUTO_BRANCH; do
    [[ "${!name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]]
done
for name in MASTER_DISK_SIZE WORKER_DISK_SIZE \
    MASTER_MEMORY WORKER_MEMORY MASTER_VCPUS WORKER_VCPUS DEPLOY_MASTER_COUNT; do
    [[ "${!name}" =~ ^[1-9][0-9]*$ ]]
done
[[ "$DEPLOY_WORKER_COUNT" =~ ^[0-9]+$ ]]

profile_params=(OCP_MAJOR_VERSION OCP_MINOR_VERSION ASSISTED_API_ENDPOINT BASE_DOMAIN
    DEPLOY_MASTER_COUNT DEPLOY_WORKER_COUNT MASTER_DISK_SIZE MASTER_MEMORY MASTER_VCPUS)
if [[ "$QE_FLOW" == api ]]; then
    profile_params+=(ASSISTED_TEST_INFRA_MARKER ASSISTED_TEST_INFRA_TEST_NAME WORKER_DISK_SIZE WORKER_MEMORY WORKER_VCPUS)
    for credential in ocm-offline-token second-ocm-offline-token; do
        qe_put_secret "$credential" "/var/run/assisted-qe-vault/$credential/$credential"
    done
else
    [[ "$ASSISTED_MINIMAL_ISO" =~ ^(true|false)$ && "$ADVANCED_NETWORKING" =~ ^(true|false)$ ]]
    profile_params+=(SNO_DEPLOYMENT PROVISION_MASTER_COUNT PROVISION_WORKER_COUNT ASSISTED_TEST_BROWSER
        ASSISTED_INSTALLER_UI ASSISTED_MINIMAL_ISO ADVANCED_NETWORKING ASSISTED_CLUSTER_NETWORK_CIDR
        ASSISTED_CLUSTER_NETWORK_HOST_PREFIX ASSISTED_SERVICE_NETWORK_CIDR)
fi

settings=("WORKSPACE=$work" "QE_PROFILE_PARAMS=${profile_params[*]}")
for name in QE_FLOW ASSISTED_TEST_INFRA_REPO ASSISTED_TEST_INFRA_REF \
    ASSISTED_TEST_INFRA_BRANCH KNI_ASSISTED_INSTALLER_AUTO_BRANCH "${profile_params[@]}"; do
    settings+=("$name=${!name}")
done
printf -v env_args '%q ' "${settings[@]}"
if ! qe_ssh "umask 077; cd '$ci_dir' && mkdir -p '$work/logs' &&
    flock -n '$work/workload.lock' env ${env_args}ansible-playbook -i localhost, -c local ci/prepare/prepare.yaml \
    > '$work/logs/prepare.log' 2>&1"; then
    echo "Test-infra preparation failed. See the private host archive." >&2
    exit 1
fi
