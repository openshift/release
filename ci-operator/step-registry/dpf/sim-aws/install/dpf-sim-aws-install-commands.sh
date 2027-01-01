#!/bin/bash
set -euo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-ssh-user.sh"

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-hypervisors.env"
mode=${DPF_DEPLOYMENT_MODE:-host-trusted}
count=${DPF_SIM_DPU_COUNT:-1}
[[ $count == 1 || ( $count == 2 && $mode == zero-trust ) ]]
case "$mode" in
  host-trusted)
    # shellcheck disable=SC1091
    source "${SHARED_DIR}/dpf-sim-workers.env"
    ;;
  zero-trust)
    # shellcheck disable=SC1091
    source "${SHARED_DIR}/dpf-sim-zero-trust.env"
    ;;
  *) echo 'Invalid DPF deployment mode' >&2; exit 1 ;;
esac
export KUBECONFIG="${SHARED_DIR}/kubeconfig"
ssh_key=$(dpf_sim_ssh_key)
SSH_OPTS=(-i "$ssh_key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=10 -o BatchMode=yes)
arm() { ssh "${SSH_OPTS[@]}" "root@${ARM_PUBLIC_IP}" "$@"; }
work=/root/dpf-installer-run

# api.<cluster>.<domain>, as the installer derives it back.
api_host=$(oc get infrastructure cluster -o jsonpath='{.status.apiServerURL}' | sed -E 's|^https://api\.([^:]+):.*|\1|')
CLUSTER_NAME=${api_host%%.*}
BASE_DOMAIN=${api_host#*.}
echo "Management cluster ${CLUSTER_NAME}.${BASE_DOMAIN}"

pull_secret="${SHARED_DIR}/pull-secret-with-ci"
[[ -f "${pull_secret}" ]] || pull_secret="${CLUSTER_PROFILE_DIR}/pull-secret"

# Authorize the provisioner pod and its ARM OVN payload lookup with fresh CI
# credentials. Keep the token on the CI pod and cluster, not the hypervisor.
override_file="${SHARED_DIR}/dpf-hcp-provisioner-operator-override"
image=""
provisioner_pull_secret=""
if [[ -s "$override_file" ]]; then
  image=$(<"$override_file")
  registry=${image%%/*}
  if [[ "$registry" == registry.build*.ci.openshift.org ]]; then
    provisioner_pull_secret=dpf-hcp-provisioner-ci-pull
    (
      umask 077
      auth_dir=$(mktemp -d)
      trap 'rm -rf -- "$auth_dir"' EXIT
      KUBECONFIG="" oc registry login --registry="$registry" --to="$auth_dir/config.json"
      oc image info --registry-config="$auth_dir/config.json" "$image" >/dev/null
      namespace=dpf-hcp-provisioner-system
      oc create namespace "$namespace" --dry-run=client -o yaml | oc apply -f -
      oc create secret generic "$provisioner_pull_secret" -n "$namespace" \
        --type=kubernetes.io/dockerconfigjson --from-file=".dockerconfigjson=$auth_dir/config.json" \
        --dry-run=client -o yaml | oc apply -f -

      release=$(oc get clusterversion version -o jsonpath='{.status.desired.image}')
      if [[ "${release%%/*}" == "$registry" ]]; then
        # The operator resolves the ARM OVN component using the global pull
        # secret, not the pod's imagePullSecrets. Preserve other registry entries.
        oc extract secret/pull-secret -n openshift-config --to="$auth_dir" --confirm >/dev/null
        KUBECONFIG="" oc registry login --registry="$registry" --to="$auth_dir/.dockerconfigjson"
        oc adm release info --registry-config="$auth_dir/.dockerconfigjson" "$release" >/dev/null
        oc set data secret/pull-secret -n openshift-config --from-file=".dockerconfigjson=$auth_dir/.dockerconfigjson"
      fi
    )
  fi
fi

# What the installer reads: the kubeconfig and pull secret go with it to the hypervisor.
arm "rm -rf ${work} && mkdir -p ${work}/secrets && chmod 700 ${work}/secrets"
scp "${SSH_OPTS[@]}" -q "${KUBECONFIG}" "root@${ARM_PUBLIC_IP}:${work}/secrets/kubeconfig"
scp "${SSH_OPTS[@]}" -q "${pull_secret}" "root@${ARM_PUBLIC_IP}:${work}/secrets/pull-secret.json"

overrides="$(mktemp)"
chmod 600 "${overrides}"
{
  echo "KUBECONFIG=${work}/secrets/kubeconfig"
  echo "OPENSHIFT_PULL_SECRET=${work}/secrets/pull-secret.json"
  echo "SSH_KEY=/root/.ssh/id_ed25519.pub"
  echo "CLUSTER_NAME=${CLUSTER_NAME}"
  echo "BASE_DOMAIN=${BASE_DOMAIN}"
  echo "DPF_DEPLOYMENT_MODE=$mode"
  if [[ $mode == host-trusted ]]; then
    echo 'NODES_MTU=1500'
    echo 'OVN_MTU=1400'
  else
    echo 'NODES_MTU=9000'
    echo 'ZT_CONTROL_PLANE_MTU=1500'
    echo 'ZT_BFB_REGISTRY_PORT=30806'
  fi
  # Clear of the VPC (10.0.0.0/16) and the simulators' LAN.
  echo "VTEP_CIDR=${VTEP_CIDR:-10.250.120.0/22}"
  echo "DPU_HOST_CIDR=10.250.110.0/24"
  echo "HOSTED_CONTROL_PLANE_AVAILABILITY=SingleReplica"
  echo "HOSTED_CLUSTER_VIP="
  echo "ETCD_STORAGE_CLASS=lvms-vg1"
  echo "HOSTED_PLACE_ON_LVMS_WORKERS=true"
  if [[ $mode == host-trusted ]]; then
    echo 'WORKER_PROVISIONING=virtual-media'
  fi
  # Match openshift-dpf/main's ci/env.defaults and DPFOperatorConfig.
  echo "DPF_HELM_REPO=oci://quay.io/itsoiref"
  echo "DPF_VERSION=v30.0.0-main.7af627cc6c30.ocp-workarounds.6"
  echo "DPF_DPU_AGENT_BOOTSTRAP_CREDENTIAL=ServiceAccountToken"
  echo "SIMULATED_DPU_HOSTDRIVER_SOURCE_REPO=quay.io/itsoiref/hostdriver"
  # Expose the registry on the simulator management network without changing TLS identity.
  echo "DPF_SIM_BFB_STABLE_DNS=true"
  # DPF 30's CNI installer with the simulator-compatible OVS plugin.
  echo "SIMULATED_DPU_CNI_INSTALLER_IMAGE=quay.io/otuchfel/sim-dpu@sha256:9d574ed48c0e970cf1213b2999c20f727efc5914fdcda508d8ea26ba7a5e6724"
  # Keep the configured starting CSV for this test instead of upgrading mid-install.
  echo "GITOPS_OPERATOR_APPROVAL=Manual"
  if [[ $mode == host-trusted ]]; then
    echo 'SIMULATED_DPUS_ONLY=true'
  else
    echo 'SIMULATED_DPUS_ONLY=false'
  fi
  echo "SIMULATED_DPU_HOST_LAN_CIDR=${PRIVATE_LAN_CIDR}"
  echo "DPUSIMAAS_URL=${DPUSIMAAS_URL}"
  echo "DPUSIMAAS_CLUSTER=ci"
  if [[ -n "${HOSTED_OPENSHIFT_VERSION}" ]]; then
    echo "HOSTED_OPENSHIFT_VERSION=${HOSTED_OPENSHIFT_VERSION}"
  fi
  echo "WORKER_COUNT=$count"
  if [[ $mode == host-trusted ]]; then
    printf '%s\n' \
      "WORKER_NAME=${SIM_WORKER_1_NAME}" \
      "BMC_IP=${SIM_WORKER_1_BMC_IP}" \
      "BMC_USER=${SIM_WORKER_1_BMC_USER}" \
      "BMC_PASSWORD=${SIM_WORKER_1_BMC_PASSWORD}" \
      "ROOT_DEVICE=${SIM_WORKER_1_ROOT_DEVICE}" \
      "WORKER_SYSTEM_UUID=${SIM_WORKER_1_SYSTEM_UUID}"
  else
    # The installer uses the lower-case serial as a Kubernetes name and
    # renders the original upper-case serial in DPUDevice.spec.serialNumber.
    printf '%s\n' \
      'WORKER_NAME=sim-chassis' \
      "BMC_IP=${SIM_DPU_REDFISH_ADDRESS}" \
      "BMC_USER=${SIM_CHASSIS_IPMI_USER}" \
      "BMC_PASSWORD=${SIM_CHASSIS_IPMI_PASSWORD}" \
      "DPU1_SERIAL=${SIM_DPU_SERIAL,,}" \
      "DPU1_BMC_IP=${SIM_DPU_REDFISH_ADDRESS}" \
      "ZT_DPU_BMC_ROOT_PASSWORD=${SIM_DPU_REDFISH_PASSWORD}" \
      'ZT_DPU_DISCOVERY_MODE=static' \
      'ZT_AUTO_POWER_CYCLE=true'
    if [[ $count == 2 ]]; then
      # The inventory file is private. Only emit the validated second chassis
      # into the installer's private overrides; never print it to CI logs.
      jq -er '
        .[1] | select(.host==null and .mode=="zero-trust"
          and (.serial|test("^[A-Za-z0-9-]+$")) and (.ip|test("^[0-9]+(\\.[0-9]+){3}$"))
          and all(.ipmi_user,.ipmi_password; type=="string" and length>0 and test("^[^\\r\\n]+$"))) |
        "DPU2_SERIAL=\(.serial|ascii_downcase)", "DPU2_BMC_IP=\(.ip)",
        "WORKER_2_NAME=sim-chassis-2", "WORKER_2_BMC_IP=\(.ip)",
        "WORKER_2_BMC_USER=\(.ipmi_user)", "WORKER_2_BMC_PASSWORD=\(.ipmi_password)"
      ' "${SHARED_DIR}/dpf-sim-leases.json"
    fi
  fi
  if [[ -n "$image" ]]; then
    echo "DPF_HCP_PROVISIONER_IMAGE_REPO=${image%:*}"
    echo "DPF_HCP_PROVISIONER_IMAGE_TAG=${image##*:}"
  fi
  if [[ -n "$provisioner_pull_secret" ]]; then
    echo "DPF_HCP_PROVISIONER_IMAGE_PULL_SECRET=$provisioner_pull_secret"
  fi
  if [[ -n "${DPF_INSTALLER_EXTRA_ENV}" ]]; then
    printf '%s\n' "${DPF_INSTALLER_EXTRA_ENV}"
  fi
} > "${overrides}"
scp "${SSH_OPTS[@]}" -q "${overrides}" "root@${ARM_PUBLIC_IP}:${work}/secrets/overrides.env"
rm -f "${overrides}"

printf -v remote_env '%q ' DPF_INSTALLER_REPO="${DPF_INSTALLER_REPO}" DPF_INSTALLER_REF="${DPF_INSTALLER_REF}" WORK="${work}"
payload=$(mktemp)
trap 'rm -f -- "$payload"' EXIT
cat > "$payload" <<'REMOTE'
set -euo pipefail
echo "== Tools"
dnf -q -y install git make gettext python3 tar
mkdir -p /usr/local/bin
if ! command -v oc >/dev/null; then
  curl -sSfL https://mirror.openshift.com/pub/openshift-v4/aarch64/clients/ocp/stable-4.22/openshift-client-linux.tar.gz |
    tar -xz -C /usr/local/bin oc
fi
if ! command -v helm >/dev/null; then
  curl -sSfL https://get.helm.sh/helm-v3.17.3-linux-arm64.tar.gz | tar -xz -C /tmp linux-arm64/helm
  install -m 0755 /tmp/linux-arm64/helm /usr/local/bin/helm
fi
oc version --client
helm version --short

echo "== dpf-installer"
git clone -q --depth 1 -b "$DPF_INSTALLER_REF" "$DPF_INSTALLER_REPO" "$WORK/dpf-installer"
cd "$WORK/dpf-installer"
git log -1 --format='dpf-installer %h %s'
# The example's values, with this job's in place of the ones it sets.
keys=$(sed -n 's/^\([A-Z0-9_]*\)=.*/\1/p' "$WORK/secrets/overrides.env" | paste -sd'|')
grep -Ev "^(${keys})=" .env.example > .env
cat "$WORK/secrets/overrides.env" >> .env
chmod 600 .env
make check
make install
make status
REMOTE
remote_payload=$(arm 'mktemp /tmp/dpf-installer-payload.XXXXXX')
[[ $remote_payload =~ ^/tmp/dpf-installer-payload\.[A-Za-z0-9]+$ ]]
arm "cat > '$remote_payload'" < "$payload"
status=0
arm "${remote_env} bash '$remote_payload'" </dev/null 2>&1 | tee "${ARTIFACT_DIR}/dpf-installer.log" || status=$?
arm "rm -f -- '$remote_payload'" </dev/null || true
# The log has no secrets of its own (make prints none); keep the .env out of artifacts.
exit "${status}"
