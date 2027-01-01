#!/bin/bash

set -euo pipefail

## Functions

# Pipe input into redact() in order to redact secrets from your output, e.g.:
# echo "Authorization: Bearer ya29.a0AfH6SMBx1234567890abcdefghij" | scrub
redact() {
  echo " === redacted output ==="
  sed -r \
      -e 's|(Authorizatio[n]:[[:blank:]]*([Bb]earer[[:blank:]]+)?)[A-Za-z0-9._~+/=-]{16,}|\1[REDACTED]|g' \
      -e 's|([Bb]eare[r][[:blank:]]+)[A-Za-z0-9._~+/=-]{16,}|\1[REDACTED]|g' \
      -e 's|(toke[n]=[[:blank:]]*)([A-Za-z0-9._~+/=-]{16,})|\1[REDACTED]|g' \
      -e 's#-----BEGI[N] (CERTIFICATE|PRIVATE KEY|RSA PRIVATE KEY|EC PRIVATE KEY|PUBLIC KEY)-----#[REDACTED:PEM-HEADER]#g' \
      -e 's#-----EN[D] (CERTIFICATE|PRIVATE KEY|RSA PRIVATE KEY|EC PRIVATE KEY|PUBLIC KEY)-----#[REDACTED:PEM-FOOTER]#g' \
      -e 's#("[A-Za-z0-9_-]*(passwo[r]d|secre[t]|toke[n]|beare[r]|credentia[l])(_?(key|code))?[[:blank:]]*"[[:blank:]]*:[[:blank:]]*")([^"\\]|\\.)+#\1[REDACTED]#Ig' \
      -e 's/\{"auths":.*\}/{"auths":[REDACTED]}/g' \
      -e 's/\{\\"auths\\":.*\}/{"auths":[REDACTED]}/g'
}

echo "************ openperouter caas setup ************"

export DEPLOYMENT_MODE="${DEPLOYMENT_MODE:-day0}"
if [[ "${DEPLOYMENT_MODE}" != "day0" ]] && \
     [[ "${DEPLOYMENT_MODE}" != "standard" ]]; then
  echo "Unsupported DEPLOYMENT_MODE: '${DEPLOYMENT_MODE}'"
  exit 1
fi
echo "DEPLOYMENT_MODE: ${DEPLOYMENT_MODE}"

export DATAPLANE="${DATAPLANE:-kernel}"
if [[ "${DATAPLANE}" != "kernel" ]] && \
     [[ "${DATAPLANE}" != "grout" ]]; then
  echo "Unsupported DATAPLANE: '${DATAPLANE}'"
  exit 1
fi
echo "DATAPLANE: ${DATAPLANE}"

if [[ -z "${RELEASE_IMAGE_LATEST:-}" ]]; then
  echo "RELEASE_IMAGE_LATEST must be set and non-empty."
  echo "Make sure to set releases.latest in the test configuration. See 'Testing With an Ephemeral OpenShift Release'"
  echo "in the documentation."
  exit 1
fi
echo "RELEASE_IMAGE_LATEST: ${RELEASE_IMAGE_LATEST}"

if [[ -z "${IMAGE_OPENPEROUTER_OPERATOR:-}" ]]; then
  echo "IMAGE_OPENPEROUTER_OPERATOR must be set and non-empty."
  echo "Make sure to build the openperouter-operator image as part of the test configuration."
  echo "See 'Referring to Images in Tests' in the documentation."
  exit 1
fi
echo "IMAGE_OPENPEROUTER_OPERATOR: ${IMAGE_OPENPEROUTER_OPERATOR}"

if ! [[ "${VERIFY_TIMEOUT_MIN}" =~ ^[0-9]+$ ]]; then
  echo "VERIFY_TIMEOUT_MIN must be a numerical value."
  exit 1
fi

if ! [[ "${VERIFY_INTERVAL_SEC}" =~ ^[0-9]+$ ]]; then
  echo "VERIFY_INTERVAL_SEC must be a numerical value."
  exit 1
fi

# SHARED_DIR is the CI-provided workspace shared by all steps in the workflow.
# The ofcir-acquire step writes packet-conf.sh there; it defines the leased
# host's IP and SSHOPTS and verifies root SSH access.
# shellcheck source=/dev/null
source "${SHARED_DIR}/packet-conf.sh"

REPO_DIR="/opt/openperouterday0openshift"
PULL_SECRET="/opt/pull_secret.json"
WORKDIR="/tmp/workdir"
export REPO_DEPLOYMENT="${DEPLOYMENT_MODE}-${DATAPLANE}"

echo "REPO_DIR: ${REPO_DIR}"
echo "REPO_DEPLOYMENT: ${REPO_DEPLOYMENT}"
echo "WORKDIR: ${WORKDIR}"

echo "### Copying pull secret to remote host"
if [[ ! -f "${CLUSTER_PROFILE_DIR}/pull-secret" ]]; then
  echo "ERROR: ${CLUSTER_PROFILE_DIR}/pull-secret not found"
  exit 1
fi
ssh "${SSHOPTS[@]}" "root@${IP}" "mkdir -p /opt"
scp "${SSHOPTS[@]}" "${CLUSTER_PROFILE_DIR}/pull-secret" "root@${IP}:${PULL_SECRET}"

echo "### Copying OpenPERouter E2E source to remote host, directory ${REPO_DIR}"
ls -al .
# shellcheck disable=SC2029
tar -czf - . | ssh "${SSHOPTS[@]}" "root@${IP}" "mkdir -p ${REPO_DIR} && tar -C ${REPO_DIR} -xzf -"

echo "### Generating remote setup script with substituted variables"
remote_setup_script="$(mktemp /tmp/openperouter-caas-setup.XXXXXX.sh)"
remote_wait_script="$(mktemp /tmp/openperouter-caas-wait.XXXXXX.sh)"
remote_post_setup_script="$(mktemp /tmp/openperouter-caas-post-setup.XXXXXX.sh)"
remote_debug_script="$(mktemp /tmp/openperouter-caas-debug.XXXXXX.sh)"

cat << REMOTE_SETUP > "${remote_setup_script}"
set -euo pipefail

install_required_packages() {
  echo "  ===> Installing required packages"
  yum install -y \
    butane \
    coreos-installer \
    podman \
    pip \
    go \
    ansible-core \
    jq \
    git \
    nmstate \
    dnsmasq \
    libvirt-client \
    qemu-img \
    libvirt \
    qemu-kvm \
    dmidecode
  python3 -m pip install yq
}

install_kubernetes_clients() {
  echo "  ===> Installing oc and kubectl clients"
  tmp_dir=\$(mktemp -d)
  [[ -z "\${tmp_dir}" ]] && echo "Issue creating temp_dir: '\${tmp_dir}'" && exit 1
  pushd "\${tmp_dir}"
  curl -f -L -O https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/openshift-client-linux.tar.gz
  tar -zxvf openshift-client-linux.tar.gz
  mv oc /usr/local/bin/
  mv kubectl /usr/local/bin/
  popd
  rm -Rf "\${tmp_dir}"
}

start_libvirt() {
  echo "  ===> Starting libvirtd"
  systemctl enable --now libvirtd
}

ensure_ssh_keypair() {
  echo "  ===> Ensuring an SSH keypair exists for appliance generation"
  if [[ ! -f /root/.ssh/id_rsa ]]; then
    ssh-keygen -t rsa -b 2048 -f /root/.ssh/id_rsa -N ''
  fi
}

print_available_system_resources() {
  echo "  ===> Capturing system information"
  dmidecode -s system-manufacturer
  dmidecode -s system-product-name
  echo "  ===> Capturing CPU information"
  cat /sys/devices/system/cpu/online
  echo "  ===> Capturing memory information"
  free -m
  echo "  ===> Capturing disk information"
  df -h /var/lib/
  echo "  ===> Capturing OS information"
  uname -a
  cat /etc/redhat-release
  echo "  ===> Capturing network information"
  ip a
}

# TODO: For development / testing purposes - remove once done.
checkout_development_repository() {
  echo "  ===> Cloning ${OPENPEROUTER_DAY0_REPO} (branch: ${OPENPEROUTER_DAY0_BRANCH}) to ${REPO_DIR}"
  rm -Rf "${REPO_DIR}"
  git clone --depth 1 --branch "${OPENPEROUTER_DAY0_BRANCH}" "${OPENPEROUTER_DAY0_REPO}" "${REPO_DIR}"
}

deploy_cluster() {
  echo "  ===> Building appliance and config image"
  export SSH_PUB_KEY="\$(cat /root/.ssh/id_rsa.pub)"
  # export OPENSHIFT_RELEASE_IMAGE="${RELEASE_IMAGE_LATEST}"
  # export OPENSHIFT_RELEASE_IMAGE="quay.io/openshift-release-dev/ocp-release:5.1.0-rc.2-x86_64"
  export OPENSHIFT_RELEASE_IMAGE="quay.io/openshift-release-dev/ocp-release:5.2.0-ec.0-x86_64"
  export IMAGE_OPENPEROUTER_OPERATOR="${IMAGE_OPENPEROUTER_OPERATOR}"
  export OCP_RELEASE_VERSION=\$(
    oc adm release info --registry-config ${PULL_SECRET} \${OPENSHIFT_RELEASE_IMAGE} -ojsonpath='{.metadata.version}' |
      cut -d. -f1,2
  )
  echo "OPENSHIFT_RELEASE_IMAGE=\${OPENSHIFT_RELEASE_IMAGE}"
  echo "IMAGE_OPENPEROUTER_OPERATOR=\${IMAGE_OPENPEROUTER_OPERATOR}"
  echo "OCP_RELEASE_VERSION=\${OCP_RELEASE_VERSION}"
  "${REPO_DIR}/openshift/ci/isobuilders/${REPO_DEPLOYMENT}/generate_isos.sh" "${WORKDIR}" "${PULL_SECRET}"
  
  echo "  ===> Deploying the virtual environment"
  export MASTER_MEMORY="${MASTER_MEMORY}"
  export MASTER_DISK="${MASTER_DISK}"
  export MASTER_VCPU="${MASTER_VCPU}"
  export WORKER_MEMORY="${WORKER_MEMORY}"
  export WORKER_DISK="${WORKER_DISK}"
  export WORKER_VCPU="${WORKER_VCPU}"
  bash "${REPO_DIR}/openshift/ci/vmlab/lab-up.sh" \
    "${WORKDIR}/appliance/appliance.iso" \
    "${WORKDIR}/configimage/agentconfig.noarch.iso"
}

copy_kubeconfig() {
  echo "  ===> Copying kubeconfig to /root/kubeconfig"
  KUBECONFIG="${WORKDIR}/configimage/auth/kubeconfig"
  cp "\${KUBECONFIG}" /root/kubeconfig
}

print_available_system_resources
install_required_packages
  if [[ "${REPO_DIR}" == "" ]]; then
    echo "REPO_DIR cannot be empty"
    exit 1
  fi
install_kubernetes_clients
start_libvirt
ensure_ssh_keypair
# TODO: For development / testing purposes - remove once done.
checkout_development_repository
deploy_cluster
copy_kubeconfig
REMOTE_SETUP

echo "### Generating remote wait script with substituted variables"
cat << REMOTE_WAIT > "${remote_wait_script}"
set -euo pipefail

echo "  ===> Waiting for the OpenShift cluster to become available"
export KUBECONFIG="/root/kubeconfig"

deadline=\$(( SECONDS + ${VERIFY_TIMEOUT_MIN:-60} * 60 ))
request_timeout="--request-timeout=2s"
oc="oc \${request_timeout}"
while (( SECONDS < deadline )); do
  echo "  ===> cluster status at \$(date -u '+%Y-%m-%d %H:%M:%S UTC')   ===>"
  for cmd in \
    "\${oc} get nodes" \
    "\${oc} get clusterversion" \
    "\${oc} get co"; do
     echo "  -- \${cmd} --"
     \${cmd} || true
  done

  cluster_json="\$(\${oc} get clusterversion -o json 2>/dev/null || true)"
  available="\$(echo "\${cluster_json}" | jq -r '.items[0].status.conditions[] | select(.type=="Available").status' || true)"
  progressing="\$(echo "\${cluster_json}" | jq -r '.items[0].status.conditions[] | select(.type=="Progressing").status' || true)"
  echo "clusterversion: Available=\${available:-<unset>} Progressing=\${progressing:-<unset>}"

  if [[ "\${available}" == "True" && "\${progressing}" == "False" ]]; then
    echo "  ===> OpenShift cluster is ready"
    exit 0
  fi

  sleep "${VERIFY_INTERVAL_SEC:-60}"
done

echo "ERROR: OpenShift cluster did not become ready within ${VERIFY_TIMEOUT_MIN:-60} minutes"
exit 1
REMOTE_WAIT

echo "### Generating remote post-setup script"
cat << REMOTE_POST_SETUP > "${remote_post_setup_script}"
set -euo pipefail

export KUBECONFIG="/root/kubeconfig"

echo "  ===> Enabling the internal image registry (emptyDir storage)"
# The e2e day0 tests launch pods using the openshift/tools imagestream,
# which requires the internal image registry to be running.
oc patch configs.imageregistry.operator.openshift.io/cluster --type merge \
  -p '{"spec":{"managementState":"Managed","storage":{"emptyDir":{}}}}'

echo "  ===> Waiting up to 5 minutes for the image registry to become Available"
registry_deadline=\$(( SECONDS + 300 ))
until oc -n openshift-image-registry wait --for=condition=Available deployment/image-registry --timeout=5s >/dev/null 2>&1; do
  if (( SECONDS >= registry_deadline )); then
    echo "ERROR: image registry did not become Available within 5 minutes"
    oc -n openshift-image-registry get deployment image-registry
    exit 1
  fi
  sleep 5
done
oc -n openshift-image-registry get deployment image-registry

echo "  ===> Importing the openshift/tools image into the internal registry"
oc import-image tools:latest -n openshift

echo "  ===> Post-setup complete"
REMOTE_POST_SETUP

echo "### Generating debug script"
cat << REMOTE_WAIT > "${remote_debug_script}"
set -euo pipefail

echo "  ===> Network info"
ip address || true
ip link || true

echo "  ===> Libvirt info"
virsh list || true

echo "  ===> OpenShift info"
export KUBECONFIG="/root/kubeconfig"
oc get nodes || true
oc get co || true
oc get clusterversion || true
REMOTE_WAIT

echo "### Copying remote setup, remote wait and remote post-setup scripts to remote host"
scp "${SSHOPTS[@]}" "${remote_setup_script}" "root@${IP}:/tmp/openperouter-caas-setup.sh"
scp "${SSHOPTS[@]}" "${remote_wait_script}" "root@${IP}:/tmp/openperouter-caas-wait.sh"
scp "${SSHOPTS[@]}" "${remote_post_setup_script}" "root@${IP}:/tmp/openperouter-caas-post-setup.sh"
scp "${SSHOPTS[@]}" "${remote_debug_script}" "root@${IP}:/tmp/openperouter-caas-debug.sh"
rm -f "${remote_setup_script}"
rm -f "${remote_wait_script}"
rm -f "${remote_post_setup_script}"
rm -f "${remote_debug_script}"

set +e
echo "### Running remote setup (clone, appliance build, lab-up, cluster verification)"
ssh "${SSHOPTS[@]}" "root@${IP}" bash /tmp/openperouter-caas-setup.sh 2>&1 | redact
test_setup_rc="$?"
if [[ "${test_setup_rc}" -ne 0 ]]; then
  echo "### openperouter caas setup FAILED"
  exit "${test_setup_rc}"
fi

echo "### Running remote wait"
ssh "${SSHOPTS[@]}" "root@${IP}" bash /tmp/openperouter-caas-wait.sh 2>&1 | redact
test_wait_rc="$?"
if [[ "${test_wait_rc}" -ne 0 ]]; then
  echo "### openperouter caas wait FAILED"
  sleep 7200
  ssh "${SSHOPTS[@]}" "root@${IP}" bash /tmp/openperouter-caas-debug.sh 2>&1 | redact
  exit "${test_wait_rc}"
fi

echo "### Running remote post-setup (image registry enablement)"
ssh "${SSHOPTS[@]}" "root@${IP}" bash /tmp/openperouter-caas-post-setup.sh 2>&1 | redact
test_post_setup_rc="$?"
if [[ "${test_post_setup_rc}" -ne 0 ]]; then
  echo "### openperouter caas post-setup FAILED"
  exit "${test_post_setup_rc}"
fi

echo "### openperouter caas setup done"
