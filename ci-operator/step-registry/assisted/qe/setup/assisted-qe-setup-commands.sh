#!/bin/bash
set -euo pipefail
source "${SHARED_DIR}/qe-ssh.sh"
qe_check_pin
[[ "$QE_FLOW" == api || "$QE_FLOW" == ui-sno ]]
[[ "$ASSISTED_TEST_INFRA_REPO" =~ ^https://github\.com/[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+\.git$ ]]
if [[ "$QE_FLOW" == ui-sno || -n "$ASSISTED_TEST_INFRA_REF" ]]; then
    [[ "$ASSISTED_TEST_INFRA_REF" =~ ^[0-9a-f]{40}$ ]]
fi

[[ "$QE_OCP_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]
[[ "$ASSISTED_API_ENDPOINT" =~ ^https://[a-zA-Z0-9.-]+$ ]]
[[ "$BASE_DOMAIN" =~ ^[a-zA-Z0-9.-]+$ ]]
[[ "$ASSISTED_TEST_INFRA_MARKER" =~ ^[a-z0-9_]+$ ]]
for name in ASSISTED_TEST_INFRA_BRANCH KNI_ASSISTED_INSTALLER_AUTO_BRANCH; do
    [[ "${!name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]]
done
for name in MASTER_DISK_SIZE WORKER_DISK_SIZE \
    MASTER_MEMORY WORKER_MEMORY MASTER_VCPUS WORKER_VCPUS; do
    [[ "${!name}" =~ ^[1-9][0-9]*$ ]]
done

if [[ "$QE_FLOW" == api ]]; then
    for credential in ocm-offline-token second-ocm-offline-token; do
        qe_put_secret "$credential" "/var/run/assisted-qe-vault/$credential/$credential"
    done
fi

settings=("WORKSPACE=$work")
for name in QE_FLOW ASSISTED_TEST_INFRA_REPO ASSISTED_TEST_INFRA_REF QE_OCP_VERSION ASSISTED_API_ENDPOINT BASE_DOMAIN \
    ASSISTED_TEST_INFRA_BRANCH KNI_ASSISTED_INSTALLER_AUTO_BRANCH \
    ASSISTED_TEST_INFRA_MARKER MASTER_DISK_SIZE WORKER_DISK_SIZE MASTER_MEMORY WORKER_MEMORY MASTER_VCPUS WORKER_VCPUS; do
    settings+=("$name=${!name}")
done
printf -v env_args '%q ' "${settings[@]}"
if ! qe_ssh "umask 077; cd '$ci_dir' && mkdir -p '$work/logs' &&
    flock -n '$work/workload.lock' env ${env_args}ansible-playbook -i localhost, -c local ci/prepare/prepare.yaml \
    > '$work/logs/prepare.log' 2>&1"; then
    echo "Test-infra preparation failed. See the private host archive." >&2
    exit 1
fi
