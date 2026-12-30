#!/bin/bash
set -euo pipefail
source "${SHARED_DIR}/qe-ssh.sh"
qe_check_pin
# The UI test mounts stage credentials and prepares its browser and VM together.
[[ "$QE_FLOW" == api ]] || exit 0

[[ "$QE_OCP_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]
[[ "$ASSISTED_API_ENDPOINT" =~ ^https://[a-zA-Z0-9.-]+$ ]]
[[ "$BASE_DOMAIN" =~ ^[a-zA-Z0-9.-]+$ ]]
[[ "$ASSISTED_TEST_INFRA_MARKER" =~ ^[a-z0-9_]+$ ]]
[[ "$QE_PREPARE_TIMEOUT" =~ ^[1-9][0-9]*[smh]$ ]]
for name in ASSISTED_TEST_INFRA_BRANCH KNI_ASSISTED_INSTALLER_AUTO_BRANCH; do
    [[ "${!name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]]
done
for name in ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL MASTER_DISK_SIZE WORKER_DISK_SIZE     MASTER_MEMORY WORKER_MEMORY MASTER_VCPUS WORKER_VCPUS; do
    [[ "${!name}" =~ ^[1-9][0-9]*$ ]]
done

for credential in ocm-offline-token second-ocm-offline-token; do
    qe_put_secret "$credential" "/var/run/assisted-qe-vault/$credential/$credential"
done

settings=("WORKSPACE=$work")
for name in QE_OCP_VERSION QE_PREPARE_TIMEOUT ASSISTED_API_ENDPOINT BASE_DOMAIN \
    ASSISTED_TEST_INFRA_BRANCH KNI_ASSISTED_INSTALLER_AUTO_BRANCH ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL \
    ASSISTED_TEST_INFRA_MARKER MASTER_DISK_SIZE WORKER_DISK_SIZE MASTER_MEMORY WORKER_MEMORY MASTER_VCPUS WORKER_VCPUS; do
    settings+=("$name=${!name}")
done
printf -v env_args '%q ' "${settings[@]}"
if ! qe_ssh "umask 077; cd '$ci_dir' && mkdir -p '$work/logs' &&
    flock -n '$work/workload.lock' env ${env_args}ansible-playbook -i localhost, -c local ci/prepare/prepare.yaml \
    > '$work/logs/prepare.log' 2>&1"; then
    echo "API preparation failed. See the private host archive." >&2
    exit 1
fi
