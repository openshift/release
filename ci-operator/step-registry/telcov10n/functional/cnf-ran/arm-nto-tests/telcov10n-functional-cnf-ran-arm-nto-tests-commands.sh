#!/bin/bash
set -e
set -o pipefail

echo "Setup SSH connection..."
echo "Set bastion SSH configuration"
PROJECT_DIR=$(mktemp -d)
export PROJECT_DIR

install -m 600 /var/group_variables/common/all/ansible_ssh_private_key "${PROJECT_DIR}/temp_ssh_key"
trap 'rm -f "${PROJECT_DIR}/temp_ssh_key"' EXIT


SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)

BASTION_IP=$(sed "s/'//g" "/var/host_variables/${CLUSTER_NAME}/bastion/ansible_host")
BASTION_USER=$(sed "s/'//g" /var/group_variables/common/all/ansible_user)

# Quote local values for the remote Bash command. The quoted heredoc below
# leaves all variables and command substitutions in its body for the bastion.
printf -v REMOTE_COMMAND 'bash -se -- %q %q %q' \
  "${CLUSTER_NAME}" \
  "${SPOKE_CLUSTER_NAME}" \
  "${NTO_GIT_URL}"

ssh "${SSH_OPTS[@]}" \
  -i "${PROJECT_DIR}/temp_ssh_key" \
  "${BASTION_USER}@${BASTION_IP}" "${REMOTE_COMMAND}" <<'EOF'
set -o pipefail

CLUSTER_NAME="$1"
SPOKE_CLUSTER_NAME="$2"
NTO_GIT_URL="$3"
export KUBECONFIG="/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/kubeconfig"

WORK_DIR=$(mktemp -d)
cd "${WORK_DIR}"

echo "Clone NTO repo"
if [ -d "cluster-node-tuning-operator" ]; then
  rm -rf cluster-node-tuning-operator 
fi

git clone "${NTO_GIT_URL}" cluster-node-tuning-operator
cd cluster-node-tuning-operator


SPOKE_KUBECONFIG_PATH=/home/telcov10n/project/generated/${CLUSTER_NAME}/auth/spoke-kubeconfig

# Auto-detects cluster name, decodes kubeconfig, and writes to kubeconfig-spoke
echo "Getting Spoke ${SPOKE_CLUSTER_NAME} kubeconfig"
oc extract secret/$(oc get clusterdeployment -n ${SPOKE_CLUSTER_NAME} -o jsonpath='{.items[0].metadata.name}')-admin-kubeconfig \
  -n ${SPOKE_CLUSTER_NAME} \
  --to=- \
  --keys=kubeconfig > "${SPOKE_KUBECONFIG_PATH}" && chmod 600 "${SPOKE_KUBECONFIG_PATH}"


echo "Creating Must Gather"
export MUSTGATHER_DIR=$(mktemp -d --suffix -must-gather)
oc adm must-gather --kubeconfig=${SPOKE_KUBECONFIG_PATH} --dest-dir=${MUSTGATHER_DIR}

export NTO_IMAGE=$(oc --kubeconfig ${SPOKE_KUBECONFIG_PATH} get -n openshift-cluster-node-tuning-operator deployment/cluster-node-tuning-operator -o jsonpath='{.spec.template.spec.containers[0].image}')
export IMAGE_REGISTRY="quay.io/redhat-user-workloads/telco-5g-tenant/"
export CNF_TESTS_IMAGE=cnf-tests-4-20:on-pr-2751
export PERF_TEST_PROFILE=openshift-node-performance-profile
export ROLE_WORKER_CNF=worker

# Authenticate podman for the PPC specs, which pull the release payload NTO
# image (quay.io/openshift-release-dev/ocp-vX-art-dev) on the bastion: stage
# the hub's pull secret as a podman authfile so the quay.io pull succeeds.
# KUBECONFIG still points at the hub here.
oc get secret pull-secret -n openshift-config \
  -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > /tmp/eco-ci-podman-auth.json
chmod 600 /tmp/eco-ci-podman-auth.json

if [ ! -s /tmp/eco-ci-podman-auth.json ]; then
  echo "ERROR: failed to fetch the hub pull secret"
  exit 1
fi

export REGISTRY_AUTH_FILE=/tmp/eco-ci-podman-auth.json

export PATH="/home/telcov10n/go/bin:/usr/local/go/bin:$PATH"
export KUBECONFIG="${SPOKE_KUBECONFIG_PATH}"
export BUSY_CPUS_IMAGE="${CNF_TESTS_IMAGE}"
export TEST_FOLDER_PATH='test/e2e/performanceprofile/functests'


OUTPUT_DIR="/tmp/artifacts"
rm -rf "${OUTPUT_DIR}" && mkdir -p "${OUTPUT_DIR}"

echo "Installing ginkgo and gomega..."
go install github.com/onsi/ginkgo/v2/ginkgo@latest

go mod tidy && go mod vendor
make vet

echo "Running gotests..."
# NTO test failures are deliberately non-gating: the TuneD cpu-partitioning
# profile is degraded on the ARM workers (kvm is built into the aarch64
# kernel, so modinfo kvm fails in the TuneD container; tracked upstream) and
# ci-operator aborts the remaining test steps when one fails, which would
# block the PTP go tests. Capture the exit code, keep generating the report
# and artifacts, and let the step exit 0; failures stay visible in the step
# log. Restore the propagating exit code once the TuneD issue is fixed.
nto_rc=0
ginkgo -v -r --keep-separate-reports --keep-going --flake-attempts=2 --junit-report=_report.xml \
  --label-filter="tier-0 && !hypershift" \
  --timeout=24h \
  --output-dir="${OUTPUT_DIR}" \
  --require-suite "${TEST_FOLDER_PATH}/0_config" \
                  "${TEST_FOLDER_PATH}/1_performance" \
                  "${TEST_FOLDER_PATH}/2_performance_update" \
                  "${TEST_FOLDER_PATH}/3_performance_status" \
                  "${TEST_FOLDER_PATH}/6_mustgather_testing" \
                  "${TEST_FOLDER_PATH}/7_performance_kubelet_node" \
                  "${TEST_FOLDER_PATH}/8_performance_workloadhints" \
                  "${TEST_FOLDER_PATH}/10_performance_ppc" || nto_rc=$?

if [ "${nto_rc}" -ne 0 ]; then
  echo "WARNING: NTO ginkgo failed with rc=${nto_rc} — continuing (known aarch64 TuneD degradation; see the JUnit reports in the artifacts)"
fi


echo "Generate HTML report"

script_url=https://raw.githubusercontent.com/openshift-kni/telco5gci/refs/heads/master/j2html.py
requirements_url=https://raw.githubusercontent.com/openshift-kni/telco5gci/refs/heads/master/requirements.txt

echo "Install dependencies"
pip install -r ${requirements_url}

echo "Download script"
curl -o /tmp/j2html.py ${script_url}

cd "${OUTPUT_DIR}"
python3 /tmp/j2html.py --format xml *.xml --output /tmp/artifacts/nto_test_report.html 2>/dev/null || echo "No JUnit files found to generate HTML report"

echo "Publish the JUnit reports for the Report Portal upload"
# telcov10n-functional-cnf-ran-arm-process-junit-reports merges this directory
# with the PTP collector output (/tmp/eco_gotests_junit_ptp, which the
# collector resets on every run) into the single upload set that
# telcov10n-functional-report uploads. Only a complete publish is marked
# (.published): the merge step copies the reports only when the marker
# exists, so partial or stale sets are never merged. Never fail the step
# over the publish: the remote script runs with errexit (bash -se), so
# every path below is guarded — a failure warns and skips the publish
# instead of failing the step and blocking the PTP go tests.
NTO_JUNIT_DIR=/tmp/eco_gotests_junit_nto
if rm -rf "${NTO_JUNIT_DIR}" && mkdir -p "${NTO_JUNIT_DIR}"; then
  if compgen -G "${OUTPUT_DIR}/*.xml" > /dev/null; then
    if cp "${OUTPUT_DIR}"/*.xml "${NTO_JUNIT_DIR}/"; then
      touch "${NTO_JUNIT_DIR}/.published" || true
    else
      rm -rf "${NTO_JUNIT_DIR}" || true
      echo "WARNING: failed to publish the NTO JUnit reports — discarding the partial set"
    fi
  else
    echo "No JUnit XML files to publish"
  fi
else
  echo "WARNING: failed to prepare ${NTO_JUNIT_DIR} — skipping the publish"
fi
EOF


# copy artifacts to ArtifactsDir
mkdir -p "${ARTIFACT_DIR}"
if ! scp -r "${SSH_OPTS[@]}" -i "${PROJECT_DIR}/temp_ssh_key" \
  "${BASTION_USER}@${BASTION_IP}:/tmp/artifacts" "${ARTIFACT_DIR}/"; then
  echo "WARNING: failed to copy test artifacts from bastion"
fi

