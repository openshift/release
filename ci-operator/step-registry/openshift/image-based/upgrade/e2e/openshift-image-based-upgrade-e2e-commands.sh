#!/bin/bash
set -o nounset
set -o errexit
set -o pipefail
export PS4='+ $(date "+%T.%N") \011'

SSHOPTS=(-o 'ConnectTimeout=5'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")

remote_workdir=$(cat ${SHARED_DIR}/remote_workdir)
instance_ip=$(cat ${SHARED_DIR}/public_address)
host=$(cat ${SHARED_DIR}/ssh_user)
ssh_host_ip="$host@$instance_ip"
PULL_SECRET_FILE=$(cat ${SHARED_DIR}/pull_secret_file)

if [[ "$TEST_CLUSTER" != "seed" && "$TEST_CLUSTER" != "target" ]]; then
  echo "TEST_CLUSTER is an invalid value: '${TEST_CLUSTER}'"
  exit 1
fi

TEST_VM_NAME="$(cat ${SHARED_DIR}/${TEST_CLUSTER}_vm_name)"

test_kubeconfig=${remote_workdir}/ib-orchestrate-vm/bip-orchestrate-vm/workdir-${TEST_VM_NAME}/auth/kubeconfig
remote_artifacts_dir=${remote_workdir}/artifacts

cat <<EOF > ${SHARED_DIR}/e2e_test.sh
#!/bin/bash
set -euo pipefail

export KUBECONFIG='${test_kubeconfig}'
export PULL_SECRET=\$(<${PULL_SECRET_FILE})
export TESTS_PULL_REF='${TESTS_PULL_REF}'
export REGISTRY_AUTH_FILE='${PULL_SECRET_FILE}'

mkdir tmp

podman run --quiet --rm -v ./tmp:/tmp:Z ${TESTS_PULL_REF} cp /usr/bin/openshift-tests /tmp/openshift-tests

sudo mv ./tmp/openshift-tests /usr/bin/openshift-tests
rm -rf tmp

mkdir ${remote_artifacts_dir}

if [[ -n "${TEST_SKIPS}" ]]; then
    # Without a platform, a dry run filters with an empty cluster config and leaves out tests the real run includes.
    # The name is ignored and the config is read from the cluster, but "none" would bring the empty config back.
    TESTS="\$(TEST_PROVIDER=baremetal openshift-tests run --dry-run --provider baremetal "${CONFORMANCE_SUITE}")" || exit 1
    echo "\${TESTS}" | grep -v "${TEST_SKIPS}" >/tmp/tests &&
    echo "Tests to be skipped:" &&
    echo "\${TESTS}" | grep "${TEST_SKIPS}" || { echo 'Error: no tests were found matching the TEST_SKIPS regex:'; echo "$TEST_SKIPS"; exit 1; } &&
    TEST_ARGS="${TEST_ARGS:-} --file /tmp/tests" &&

    # Warn about individual skip patterns that match nothing.
    # Assumes \\| is only used as a top-level OR (true for all known usages at the time of writing).
    echo "${TEST_SKIPS}" | sed 's/\\\\|/\\n/g' | while IFS= read -r pattern; do
        [[ -z "\${pattern}" ]] && continue
        echo "\${TESTS}" | grep "\${pattern}" > /dev/null 2>&1 ||
            echo "Warning: TEST_SKIPS pattern matched 0 tests (test renamed/removed or regex invalid): \${pattern}"
    done
fi &&

set -x &&
openshift-tests run "${CONFORMANCE_SUITE}" \${TEST_ARGS:-} \
    -o "${remote_artifacts_dir}/e2e.log" \
    --junit-dir "${remote_artifacts_dir}/junit" &
wait "\$!" &&
set +x
EOF

chmod +x ${SHARED_DIR}/e2e_test.sh

scp "${SSHOPTS[@]}" ${SHARED_DIR}/e2e_test.sh $ssh_host_ip:$remote_workdir

echo "Running the tests..."
ssh "${SSHOPTS[@]}" $ssh_host_ip "${remote_workdir}/e2e_test.sh"
