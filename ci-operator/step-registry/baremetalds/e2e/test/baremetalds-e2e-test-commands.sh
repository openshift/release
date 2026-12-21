#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "Debug artifact generation" > ${ARTIFACT_DIR}/dummy.log

# In order for openshift-tests to pull external binary images from the
# payload, we need access enabled to the images on the build farm. In
# order to do that, we need to unset the KUBECONFIG so we talk to the
# build farm, not the cluster under test.
echo "Granting access for image pulling from the build farm..."
KUBECONFIG_BAK=$KUBECONFIG
unset KUBECONFIG
oc adm policy add-role-to-group system:image-puller system:unauthenticated --namespace "${NAMESPACE}"
export KUBECONFIG=$KUBECONFIG_BAK

# Starting in 4.21, we will aggressively retry test failures only in
# presubmits to determine if a failure is a flake or legitimate. This is
# to reduce the number of retests on PR's.
if [[ "$JOB_TYPE" == "presubmit" && ( "$PULL_BASE_REF" == "main" || "$PULL_BASE_REF" == "master" ) ]]; then
    if openshift-tests run --help | grep -q 'retry-strategy'; then
        TEST_ARGS+=" --retry-strategy=aggressive"
    fi
fi

function run_mirror_test_images_ssh_commands() {
        # shellcheck disable=SC2087
        ssh "${SSHOPTS[@]}" "root@${IP}" bash -ux << EOF
set -o pipefail

MAX_RETRIES=3
CURRENT_RETRY=1
SUCCESS=false

# Array of pairs (from to)
declare -a MIRRORED_IMAGES=(
  # "registry.k8s.io/pause:3.8" is excluded from the output of the "openshift-tests images" command as some of the layers arn't compressed and this isn't supported by quay.io
  # So we need to mirror it from source bypassing quay.io
  # TODO: remove when registry.k8s.io/pause:3.8 is contained in /tmp/mirror
  # https://issues.redhat.com/browse/OCPBUGS-3016
  "registry.k8s.io/pause:3.8  $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-28-registry-k8s-io-pause-3-8-aP7uYsw5XCmoDy5W"
  # until we land k8s 1.28 we need to mirror both the 3.8 (current image) and 3.9 (coming in k8s 1.28)
  "registry.k8s.io/pause:3.9  $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-27-registry-k8s-io-pause-3-9-p9APyPDU5GsW02Rk"
  # after recent updates to images, we need to also mirror the new location of the image as well
  "registry.k8s.io/pause:3.9  $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-28-registry-k8s-io-pause-3-9-p9APyPDU5GsW02Rk"
  # new image coming in k8s 1.31
  "registry.k8s.io/pause:3.10 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-27-registry-k8s-io-pause-3-10-b3MYAwZ_MelO9baY"
  # new image coming in k8s 1.31.12
  "registry.k8s.io/pause:3.10 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-26-registry-k8s-io-pause-3-10-b3MYAwZ_MelO9baY"
  # new image coming in k8s 1.32
  "registry.k8s.io/pause:3.10 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-25-registry-k8s-io-pause-3-10-b3MYAwZ_MelO9baY"
  # new image coming in k8s 1.33.4
  "registry.k8s.io/pause:3.10 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-24-registry-k8s-io-pause-3-10-b3MYAwZ_MelO9baY"
  # new image coming in k8s 1.34.0
  "registry.k8s.io/pause:3.10.1 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-25-registry-k8s-io-pause-3-10-1-a6__nK-VRxiifU0Z"
  # new image coming in k8s 1.35
  "registry.k8s.io/pause:3.10.1 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-22-registry-k8s-io-pause-3-10-1-a6__nK-VRxiifU0Z"
  # new image coming in k8s 1.36
  "registry.k8s.io/pause:3.10.2 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-22-registry-k8s-io-pause-3-10-2-Xnr_kb1i4Z5Tu7vt"
  # new image coming in k8s 1.38
  "registry.k8s.io/pause:3.10.2 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-21-registry-k8s-io-pause-3-10-2-Xnr_kb1i4Z5Tu7vt"
  # new image coming in k8s 1.29.11. This should be removed once k8s is bumped in openshift/origin too (or https://issues.redhat.com/browse/TRT-1942 is fixed)
  "registry.k8s.io/etcd:3.5.16-0 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-11-registry-k8s-io-etcd-3-5-16-0-ExW1ETJqOZa6gx2F"
  # new image coming in k8s 1.30.5. This should be removed once k8s is bumped in openshift/origin too (or https://issues.redhat.com/browse/TRT-1942 is fixed)
  "registry.k8s.io/etcd:3.5.15-0 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-11-registry-k8s-io-etcd-3-5-15-0-W7c5qq4cz4EE20EQ"
  # new image coming in k8s 1.35.1
  "registry.k8s.io/e2e-test-images/sample-device-plugin:1.7 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-registry-k8s-io-e2e-test-images-sample-device-plugin-1-7-ULwza-sZKxhdAQs1"
  # nginx is switching indices in 1.35 - remove after origin 1.35 bump
  "registry.k8s.io/e2e-test-images/nginx:1.14-4 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-18-registry-k8s-io-e2e-test-images-nginx-1-14-4-20h7A1tgJp0m0c1_"
  # agnhost:2.59 is not available in "openshift-tests images" command output, so we need to mirror it from source to avoid test failures
  # remove after image is available in "openshift-tests images" command output
  "quay.io/openshift/community-e2e-images:e2e-2-registry-k8s-io-e2e-test-images-agnhost-2-59-l6lMl0FrhVtCSA-8 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-2-registry-k8s-io-e2e-test-images-agnhost-2-59-l6lMl0FrhVtCSA-8"
  # agnhost:2.63 is not available in "openshift-tests images" command output, so we need to mirror it from source to avoid test failures
  # remove after image is available in "openshift-tests images" command output
  "quay.io/openshift/community-e2e-images:e2e-2-registry-k8s-io-e2e-test-images-agnhost-2-63-0-t_yPbigw-dJBrfQ9 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-2-registry-k8s-io-e2e-test-images-agnhost-2-63-0-t_yPbigw-dJBrfQ9"
  # new image coming in k8s 1.37
  "registry.k8s.io/e2e-test-images/sample-device-plugin:1.8 $DEVSCRIPTS_TEST_IMAGE_REPO:e2e-registry-k8s-io-e2e-test-images-sample-device-plugin-1-8-0-qeUHEuHnL6hGHUCw"
)

function run-oc-image-mirror() {
  if ! oc image mirror -f /tmp/mirror --filter-by-os="linux/${ARCHITECTURE}.*" --registry-config ${DS_WORKING_DIR}/pull_secret.json; then
    echo "oc image mirror failed. Contents of /tmp/mirror:"
    cat /tmp/mirror || true
    return 1
  fi
  for image_pair in "\${MIRRORED_IMAGES[@]}"; do
    oc image mirror --registry-config ${DS_WORKING_DIR}/pull_secret.json --filter-by-os="linux/${ARCHITECTURE}.*" \$image_pair || return 1
  done
}

while [ \$SUCCESS = false ] && [ \$CURRENT_RETRY -le \$MAX_RETRIES ]; do
  echo "Mirroring test images tentative \$CURRENT_RETRY"
  run-oc-image-mirror
  if [ \$? -eq 0 ]; then
      SUCCESS=true
    else
      echo "Mirroring test images tentative \$CURRENT_RETRY failed. Trying again..."
      CURRENT_RETRY=\$(( CURRENT_RETRY + 1 ))
      sleep 5
    fi
  done
  if [ \$SUCCESS = true ]; then
    echo "Mirroring test images was successful after \$CURRENT_RETRY attempts."
  else
    echo "Mirroring test images failed after \$MAX_RETRIES attempts."
    exit 1
  fi
EOF
}

function mirror_test_images() {
        echo "### Mirroring test images"

        DEVSCRIPTS_TEST_IMAGE_REPO=${DS_REGISTRY}/localimages/local-test-image

        openshift-tests images --to-repository ${DEVSCRIPTS_TEST_IMAGE_REPO} | grep ${DEVSCRIPTS_TEST_IMAGE_REPO}  > /tmp/mirror
        scp "${SSHOPTS[@]}" /tmp/mirror "root@${IP}:/tmp/mirror"

        JUNIT_IMAGE_FILE="$ARTIFACT_DIR/junit_image-mirroring.xml"

        if ! run_mirror_test_images_ssh_commands; then
            cat > "$JUNIT_IMAGE_FILE" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="Image Mirroring" tests="1" failures="1">
    <testcase name="[sig-metal] release payload images should be mirrored successfully">
        <failure message="Image mirroring failed"></failure>
    </testcase>
</testsuite>
EOF
            echo "JUnit failing result written to ${JUNIT_IMAGE_FILE}"
            exit 1
        else
            cat > "$JUNIT_IMAGE_FILE" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="Image Mirroring" tests="1" failures="0">
    <testcase name="[sig-metal] release payload images should be mirrored successfully">
    </testcase>
</testsuite>
EOF
            echo "JUnit result written to ${JUNIT_IMAGE_FILE}"
        fi

        TEST_ARGS="${TEST_ARGS:-} --from-repository ${DEVSCRIPTS_TEST_IMAGE_REPO}"
}

function use_minimal_test_list() {
        echo "### Skipping test images mirroring, fall back to minimal tests list"

        TEST_ARGS="${TEST_ARGS:-} --file /tmp/tests"
        TEST_SKIPS=""
        # The minimal list is already the filter; do not apply any other skips.
        LEGACY_TEST_SKIPS=""
        echo "${TEST_MINIMAL_LIST}" > /tmp/tests
}

function set_test_provider() {
    # Currently all v6 deployments are disconnected, so we have to tell
    # openshift-tests to exclude those tests that require internet
    # access.
    if [[ "${DS_IP_STACK}" != "v6" && "${DS_IP_STACK}" != "v6v4" ]];
    then
        export TEST_PROVIDER='{"type":"baremetal"}'
    else
        export TEST_PROVIDER='{"type":"baremetal","disconnected":true}'
    fi
}

function run_mirror_release_image_for_disconnected_upgrade_ssh_commands() {
  # shellcheck disable=SC2087
      ssh "${SSHOPTS[@]}" "root@${IP}" bash -ux - << EOF
set -o pipefail

MIRRORED_RELEASE_IMAGE=${DS_REGISTRY}/localimages/local-upgrade-image
DIGEST=\$(oc adm release info --registry-config ${DS_WORKING_DIR}/pull_secret.json ${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE} --output=jsonpath="{.digest}")
RELEASE_TAG=\$(sed -e "s/^sha256://" <<< \${DIGEST})
MIRROR_RESULT_LOG=/tmp/image_mirror-\${RELEASE_TAG}.log

MIRRORCOMMAND="oc adm release mirror --registry-config ${DS_WORKING_DIR}/pull_secret.json \
  --keep-manifest-list \
  --from=${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE} \
  --to=\${MIRRORED_RELEASE_IMAGE} \
  --to-release-image=\${MIRRORED_RELEASE_IMAGE}:\${RELEASE_TAG}"

# We run this first in dry-mode to get the ImageContentSourcePolicy and apply it early
# So we don't have to wait as long for the machine-config to be applied after we do the mirroring
\$MIRRORCOMMAND --dry-run 2>&1 | tee \${MIRROR_RESULT_LOG}

echo "Create ImageContentSourcePolicy to use mirrored registry in upgrade"
UPGRADE_ICS=\$(cat \${MIRROR_RESULT_LOG} | sed -n '/repositoryDigestMirrors/,//p')

cat <<EOF1 | oc apply -f -
apiVersion: operator.openshift.io/v1alpha1
kind: ImageContentSourcePolicy
metadata:
  name: disconnected-upgrade-ics
spec:
\${UPGRADE_ICS}
EOF1

#Retry logic for the real release mirror command
MAX_RETRIES=3
CURRENT_RETRY=1
SUCCESS=false
while [ \$SUCCESS = false ] && [ \$CURRENT_RETRY -le \$MAX_RETRIES ]; do
  echo "Mirroring release images for disconnected environment tentative \$CURRENT_RETRY"
  \$MIRRORCOMMAND
  if [ \$? -eq 0 ]; then
    SUCCESS=true
  else
    echo "Mirroring release images for disconnected environment tentative \$CURRENT_RETRY failed. Trying again..."
    CURRENT_RETRY=\$(( CURRENT_RETRY + 1 ))
    sleep 5
  fi
done

if [ \$SUCCESS = true ]; then
  echo "Mirroring release images for disconnected environment was successful after \$CURRENT_RETRY attempts."
else
  echo "Mirroring release images for disconnected environment failed after \$MAX_RETRIES attempts."
  exit 1
fi

EOF
}

function mirror_release_image_for_disconnected_upgrade() {
    # All IPv6 clusters are disconnected and
    # release image should be mirrored for upgrades.
    if [[ "${DS_IP_STACK}" == "v6" || "${DS_IP_STACK}" == "v6v4" ]]; then
      echo "### Mirroring release images for disconnected upgrade ###"

      JUNIT_IMAGE_FILE="$ARTIFACT_DIR/junit_image-mirroring-disconnected-upgrade.xml"

        if ! run_mirror_release_image_for_disconnected_upgrade_ssh_commands; then
            cat > "$JUNIT_IMAGE_FILE" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="Image Mirroring for Disconnected Upgrade" tests="1" failures="1">
    <testcase name="[sig-metal] release payload images should be mirrored successfully for disconnected upgrade">
        <failure message="Image mirroring for Disconnected Upgrade failed"></failure>
    </testcase>
</testsuite>
EOF
            echo "JUnit failing result written to ${JUNIT_IMAGE_FILE}"
            exit 1
        else
            cat > "$JUNIT_IMAGE_FILE" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="Image Mirroring for Disconnected Upgrade" tests="1" failures="0">
    <testcase name="[sig-metal] release payload images should be mirrored successfully for disconnected upgrade">
    </testcase>
</testsuite>
EOF
            echo "JUnit result written to $JUNIT_IMAGE_FILE"
        fi

        echo "Waiting for the new ImageContentSourcePolicy to be updated on machines"
        oc wait clusteroperators/machine-config --for=condition=Upgradeable=true --timeout=15m

        TEST_UPGRADE_ARGS="--from-repository ${DS_REGISTRY}/localimages/local-test-image"
    fi
}

function setup_proxy() {
    # For disconnected or otherwise unreachable environments, we want to
    # have steps use an HTTP(S) proxy to reach the API server. This proxy
    # configuration file should export HTTP_PROXY, HTTPS_PROXY, and NO_PROXY
    # environment variables, as well as their lowercase equivalents (note
    # that libcurl doesn't recognize the uppercase variables).
    if test -f "${SHARED_DIR}/proxy-conf.sh"
    then
        # shellcheck source=/dev/null
        source "${SHARED_DIR}/proxy-conf.sh"
    fi
}

function is_openshift_version_gte() {
    printf '%s\n%s' "$1" "${DS_OPENSHIFT_VERSION}" | sort -C -V
}

function build_hypervisor_config() {
    # Build hypervisor SSH configuration for tests that need to interact with the hypervisor
    if [[ "${ENABLE_HYPERVISOR_SSH_CONFIG:-false}" != "true" ]]; then
        return
    fi

    if [[ ! -f "${SHARED_DIR}/server-ip" ]]; then
        echo "Warning: ENABLE_HYPERVISOR_SSH_CONFIG is true but ${SHARED_DIR}/server-ip not found"
        return
    fi

    HYPERVISOR_IP=$(cat "${SHARED_DIR}/server-ip")
    export HYPERVISOR_IP
    export HYPERVISOR_SSH_USER="root"

    # Determine the correct SSH key path
    # Using equinix-ssh-key for ARM64 hosts or packet-ssh-key for others
    if [[ -f "${CLUSTER_PROFILE_DIR}/equinix-ssh-key" ]]; then
        export HYPERVISOR_SSH_KEY="${CLUSTER_PROFILE_DIR}/equinix-ssh-key"
    else
        export HYPERVISOR_SSH_KEY="${CLUSTER_PROFILE_DIR}/packet-ssh-key"
    fi

    if [[ ! -f "${HYPERVISOR_SSH_KEY}" ]]; then
        echo "Warning: SSH key not found at ${HYPERVISOR_SSH_KEY}"
        unset HYPERVISOR_IP HYPERVISOR_SSH_USER HYPERVISOR_SSH_KEY
        return
    fi

    echo "Hypervisor SSH configuration: IP=${HYPERVISOR_IP}, User=${HYPERVISOR_SSH_USER}, Key=${HYPERVISOR_SSH_KEY}"
}

function upgrade() {
    mirror_release_image_for_disconnected_upgrade
    set -x
    openshift-tests run-upgrade all \
        --to-image "${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE}" \
        --provider "${TEST_PROVIDER:-}" \
        ${TEST_UPGRADE_ARGS:-} \
        -o "${ARTIFACT_DIR}/e2e.log" \
        --junit-dir "${ARTIFACT_DIR}/junit"
    set +x
    refresh_openshift_version
}

# DS_OPENSHIFT_VERSION is recorded at install time; after an upgrade, read the
# cluster's version so suite() selects skips for the payload now under test.
# On failure the install-time version is kept, which is never newer.
function refresh_openshift_version() {
    local version
    if version="$(oc get clusterversion version -o jsonpath='{.status.desired.version}')" &&
        [[ "${version}" =~ ^([0-9]+\.[0-9]+) ]]; then
        echo "### OpenShift version after upgrade: ${DS_OPENSHIFT_VERSION:-unknown} -> ${BASH_REMATCH[1]}"
        DS_OPENSHIFT_VERSION="${BASH_REMATCH[1]}"
    else
        echo "Warning: could not read the cluster version after upgrade, keeping DS_OPENSHIFT_VERSION=${DS_OPENSHIFT_VERSION:-unknown}"
    fi
}

function suite() {
    HYPERVISOR_ARGS=()
    if [[ -n "${HYPERVISOR_IP:-}" ]]; then
        HYPERVISOR_ARGS=("--with-hypervisor-json={\"hypervisorIP\":\"${HYPERVISOR_IP}\", \"sshUser\":\"${HYPERVISOR_SSH_USER}\", \"privateKeyPath\":\"${HYPERVISOR_SSH_KEY}\"}")
    fi

    # LEGACY_TEST_SKIPS carries the baremetal-wide exclusions that predate 5.1.
    # They are only added to the effective list for older payloads; from 5.1 on
    # those tests are expected to pass and only TEST_SKIPS applies.
    local skips="${TEST_SKIPS:-}"
    if [[ -n "${LEGACY_TEST_SKIPS:-}" ]] && { [[ -z "${DS_OPENSHIFT_VERSION:-}" ]] || ! is_openshift_version_gte "5.1"; }; then
        # A YAML | block override keeps a trailing newline; without stripping
        # it, the conversion below would append an empty regex alternative
        # that matches every test, so grep -v would drop the whole suite.
        local legacy="${LEGACY_TEST_SKIPS%$'\n'}"
        skips="${skips:+${skips}\\|}${legacy//$'\n'/\\|}"
    fi

    if [[ -n "${skips}" && ("${TEST_SUITE}" == "openshift/conformance/parallel" || "${TEST_SUITE}" == "openshift/conformance/serial" || "${TEST_SUITE}" == "openshift/auth/external-oidc" || "${TEST_SUITE}" ==  "openshift/two-node") ]]; then
        TESTS="$(openshift-tests run "${TEST_SUITE}" --dry-run --provider "${TEST_PROVIDER}" "${HYPERVISOR_ARGS[@]}")" || return $?
        echo "${TESTS}" | grep -v "${skips}" >/tmp/tests || return $?
        echo "Tests to be skipped:"
        if echo "${TESTS}" | grep "${skips}"; then
            :
        else
            exit_code=$?
            if [[ ${exit_code} -eq 1 ]]; then
                echo 'Warning: no tests were found matching the TEST_SKIPS regex:'
                echo "${skips}"
            else
                return ${exit_code}
            fi
        fi
        TEST_ARGS="${TEST_ARGS:-} --file /tmp/tests"
        scp "${SSHOPTS[@]}" /tmp/tests "root@${IP}:/tmp/tests"

        # Warn about individual skip patterns that match nothing.
        # Assumes \| is only used as a top-level OR (true for all known usages at the time of writing).
        echo "${skips}" | sed 's/\\|/\n/g' | while IFS= read -r pattern; do
            [[ -z "${pattern}" ]] && continue
            echo "${TESTS}" | grep "${pattern}" > /dev/null 2>&1 ||
                echo "Warning: TEST_SKIPS pattern matched 0 tests (test renamed/removed or regex invalid): ${pattern}"
        done
    fi

    set -x
    openshift-tests run "${TEST_SUITE}" ${TEST_ARGS:-} \
        --provider "${TEST_PROVIDER:-}" \
        "${HYPERVISOR_ARGS[@]}" \
        -o "${ARTIFACT_DIR}/e2e.log" \
        --junit-dir "${ARTIFACT_DIR}/junit"
    set +x
}

# wait for all clusteroperators to reach progressing=false to ensure that we achieved the configuration specified at installation
# time before we run our e2e tests.
function check_clusteroperators_status() {
    echo "$(date) - waiting for clusteroperators to finish progressing..."
    oc wait clusteroperators --all --for=condition=Progressing=false --timeout=15m
    echo "$(date) - all clusteroperators are done progressing."
}

TEST_ARGS="${TEST_ARGS:-} ${SHARD_ARGS:-}"

case "${CLUSTER_TYPE}" in
packet|equinix*)
    # shellcheck source=/dev/null
    source "${SHARED_DIR}/packet-conf.sh"
    # shellcheck source=/dev/null
    source "${SHARED_DIR}/ds-vars.conf"

    setup_proxy
    export KUBECONFIG=${SHARED_DIR}/kubeconfig

    echo "### Checking release version"
    if is_openshift_version_gte "4.8"; then
        # Set test provider for only versions greater than or equal to 4.8
        set_test_provider

        # Mirroring test images is supported only for versions greater than or equal to 4.8
        mirror_test_images

        # On disconnected clusters, create an IDMS for core networking test
        # images (e.g. hello-sdn) so that pods referencing quay.io images by
        # digest are transparently redirected to the local mirror registry.
        # IDMS is GA from OCP 4.13; skip on older clusters.
        echo "### IDMS check: DS_IP_STACK=${DS_IP_STACK} DS_OPENSHIFT_VERSION=${DS_OPENSHIFT_VERSION}"
        if [[ "${DS_IP_STACK}" == "v6" || "${DS_IP_STACK}" == "v6v4" ]] && is_openshift_version_gte "4.13"; then
            if [[ "${DEGRADED_NODE:-false}" == "true" ]]; then
                # The master pool cannot finish a rollout once a master is offline.
                # Require the degradation step to have applied this configuration
                # while both masters were healthy, without changing it here.
                if [[ ! -f "${SHARED_DIR}/test-image-idms-prepared" ]] ||
                    [[ "$(cat "${SHARED_DIR}/test-image-idms-prepared")" != "${DEVSCRIPTS_TEST_IMAGE_REPO}" ]]; then
                    echo "ERROR: The node-degradation step must prepare the test image mirror before node degradation." >&2
                    exit 1
                fi
                echo "### Using test image IDMS prepared before node degradation"
            else
                echo "### Creating ImageDigestMirrorSet for test images on disconnected cluster"
                ssh "${SSHOPTS[@]}" "root@${IP}" bash -s -- "${DEVSCRIPTS_TEST_IMAGE_REPO}" << 'IDMS_EOF'
                set -euo pipefail
                LOCAL_REPO="$1"
                oc apply -f - <<EOF
apiVersion: config.openshift.io/v1
kind: ImageDigestMirrorSet
metadata:
  name: test-image-idms
spec:
  imageDigestMirrors:
  - source: quay.io/openshifttest/hello-sdn
    mirrors:
    - ${LOCAL_REPO}
EOF
                echo "Waiting for machine-config operator to reconcile IDMS..."
                oc wait mcp --all --for=condition=Updating=True --timeout=5m || true
                oc wait mcp --all --for=condition=Updated=true --timeout=10m
IDMS_EOF
            fi
        fi
    else
        export TEST_PROVIDER='{"type":"skeleton"}'
        use_minimal_test_list
    fi
    ;;
*) echo >&2 "Unsupported cluster type '${CLUSTER_TYPE}'"; exit 1;;
esac

echo "$(date +%s)" > "${SHARED_DIR}/TEST_TIME_TEST_START"
trap 'echo "$(date +%s)" > "${SHARED_DIR}/TEST_TIME_TEST_END"' EXIT

oc -n openshift-config patch cm admin-acks --patch '{"data":{"ack-4.8-kube-1.22-api-removals-in-4.9":"true"}}' --type=merge || echo 'failed to ack the 4.9 Kube v1beta1 removals; possibly API-server issue, or a pre-4.8 release image'

# wait for ClusterVersion to level, until https://bugzilla.redhat.com/show_bug.cgi?id=2009845 makes it back to all 4.9 releases being installed in CI
oc wait --for=condition=Progressing=False --timeout=2m clusterversion/version

# Skip readiness checks intentionally when the cluster is expected
# to be in an unhealthy state (e.g., TNF in degraded mode)
if [[ "${SKIP_READINESS_CHECKS:-false}" == "true" ]]; then
    echo "$(date) - skipping clusteroperators status check"
else
    check_clusteroperators_status
fi

# wait up to 10m for the number of nodes to match the number of machines
i=0
while true
do
  MACHINECOUNT="$(kubectl get machines -A --no-headers | wc -l)"
  NODECOUNT="$(kubectl get nodes --no-headers | wc -l)"
  if [ "${MACHINECOUNT}" -le "${NODECOUNT}" ]
  then
    cat >"${ARTIFACT_DIR}/junit_nodes.xml" <<EOF
    <testsuite name="cluster nodes" tests="1" failures="0">
      <testcase name="node count should match or exceed machine count"/>
    </testsuite>
EOF
    echo "$(date) - node count ($NODECOUNT) now matches or exceeds machine count ($MACHINECOUNT)"
    break
  fi
  echo "$(date) - $MACHINECOUNT Machines - $NODECOUNT Nodes"
  sleep 30
  i=$((i+1))
  if [ $i -gt 20 ]; then
    MACHINELIST="$(kubectl get machines -A)"
    NODELIST="$(kubectl get nodes)"
    cat >"${ARTIFACT_DIR}/junit_nodes.xml" <<EOF
    <testsuite name="cluster nodes" tests="1" failures="1">
      <testcase name="node count should match or exceed machine count">
        <failure message="">
          Timed out waiting for node count ($NODECOUNT) to equal or exceed machine count ($MACHINECOUNT).
          $MACHINELIST
          $NODELIST
        </failure>
      </testcase>
    </testsuite>
EOF
    echo "Timed out waiting for node count ($NODECOUNT) to equal or exceed machine count ($MACHINECOUNT)."
    exit 1
  fi
done

# wait for all nodes to reach Ready=true to ensure that all machines and nodes came up, before we run
# any e2e tests that might require specific workload capacity.
if [[ "${SKIP_READINESS_CHECKS:-false}" == "true" ]]; then
  echo "$(date) - skipping node readiness check because SKIP_READINESS_CHECKS is set to true"
else
  echo "$(date) - waiting for nodes to be ready..."
  oc wait nodes --all --for=condition=Ready=true --timeout=10m
  echo "$(date) - all nodes are ready"
fi


# Check for image registry availability
for _ in {1..11}; do
  count=$(oc get configs.imageregistry.operator.openshift.io/cluster --no-headers | wc -l)
  echo "Image registry count: ${count}"
  if [[ ${count} -gt 0 ]]; then
    break
  fi
  sleep 30
done

# Check for imagestreams availability
for _ in {1..11}; do
  if ! oc get imagestreams --all-namespaces; then
    sleep 30
  else
    echo "$(date) - Imagestreams are available"
    break
  fi
done

# this works around a problem where tests fail because imagestreams aren't imported.  We see this happen for exec session.
# On disconnected clusters without a mirror registry (ISO no-registry mode), imagestreams cannot import so skip the wait.
if [[ "${DS_AGENT_E2E_TEST_BOOT_MODE:-}" == "ISO_NO_REGISTRY" ]]; then
  echo "$(date) - skipping imagestream import wait (ISO no-registry mode: no mirror registry available)"
else
  echo "$(date) - waiting for non-samples imagesteams to import..."
  count=0
  while :
  do

    # The local image registry isn't working in 4.6 and isn't needed for the
    # subset of tests we use for this version
    if ! is_openshift_version_gte "4.7" ; then
      echo "Skipping imagesteams wait"
      break
    fi

    non_imported_imagestreams=$(oc -n openshift get imagestreams -o go-template='{{range .items}}{{$namespace := .metadata.namespace}}{{$name := .metadata.name}}{{range .status.tags}}{{if not .items}}{{$namespace}}/{{$name}}:{{.tag}}{{"\n"}}{{end}}{{end}}{{end}}')
    if [ -z "${non_imported_imagestreams}" ]
    then
      break
    fi
    echo "The following image streams are yet to be imported (attempt #${count}):"
    echo "${non_imported_imagestreams}"

    count=$((count+1))
    if (( count > 30 )); then
      echo "Failed while waiting on imagestream import"
      exit 1
    fi

    sleep 60
  done
  echo "$(date) - all imagestreams are imported."
fi

# In some cases the cluster events are processed slowly by the kube-apiservers,
# producing a late revision updates that could be missed by the previous co check.
if [[ "${SKIP_READINESS_CHECKS}" == "true" ]]; then
    echo "$(date) - skipping secondary clusteroperators status check"
else
  echo "$(date) - Waiting 10 minutes before checking again clusteroperators"
  sleep 10m

  check_clusteroperators_status
fi

# Build hypervisor SSH configuration if enabled
build_hypervisor_config

case "${TEST_TYPE}" in
upgrade-conformance)
    upgrade
    TEST_LIMIT_START_TIME="$(date +%s)" TEST_SUITE=openshift/conformance/parallel suite
    ;;
upgrade)
    upgrade
    ;;
suite-conformance)
    suite
    TEST_LIMIT_START_TIME="$(date +%s)" TEST_SUITE=openshift/conformance/parallel suite
    ;;
suite)
    suite
    ;;
*)
    echo >&2 "Unsupported test type '${TEST_TYPE}'"
    exit 1
    ;;
esac
