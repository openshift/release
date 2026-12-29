#!/bin/bash
set -euo pipefail

finish_step() {
  local result=$?

  trap - EXIT
  if (( result != 0 )); then
    printf 'HA install step: failed (exit %s)\n' "${result}" >&2
  else
    echo 'HA install step: completed successfully'
  fi

  exit "${result}"
}
trap finish_step EXIT

echo 'HA install step: starting'

umask 077

# SSH requires an entry for the random UID assigned to this container.
if ! whoami &> /dev/null; then
  if [[ -w /etc/passwd ]]; then
    echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> /etc/passwd
  else
    echo '/etc/passwd is not writable, and no user exists for the current UID.' >&2
    exit 1
  fi
fi

SSHOPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o ServerAliveInterval=30 -o ServerAliveCountMax=6 -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")
remote="$(cat "${SHARED_DIR}/ssh_user")@$(cat "${SHARED_DIR}/public_address")"
workdir="/home/$(cat "${SHARED_DIR}/ssh_user")/topology-transition"
printf '%s\n' "${workdir}" > "${SHARED_DIR}/remote_workdir"
printf '%s\n' "${workdir}/pull-secret" > "${SHARED_DIR}/pull_secret_file"

echo 'Preparing the EC2 work directory and install inputs'

# Keep the handoff even if installation fails so post steps can gather logs.
ssh "${SSHOPTS[@]}" "${remote}" "mkdir -p '${workdir}/bin' '${workdir}/results'"
jq -cs '.[0] * .[1]' "${CLUSTER_PROFILE_DIR}/pull-secret" \
  /var/run/pull-secret/.dockerconfigjson > "${SHARED_DIR}/topology-pull-secret"
scp "${SSHOPTS[@]}" "${SHARED_DIR}/topology-pull-secret" "${remote}:${workdir}/pull-secret"
scp "${SSHOPTS[@]}" "${CLUSTER_PROFILE_DIR}/ssh-publickey" "${remote}:${workdir}/ssh-publickey"
scp "${SSHOPTS[@]}" /var/run/rhsm/subscription-manager-{org,act-key} "${remote}:${workdir}/"

echo 'Copying dev-scripts to the EC2 host'

# The dev-scripts image contains the source tree in its working directory.
# Follow the same source handoff as baremetalds-devscripts-setup.
[[ -f Makefile && -f agent/06_agent_create_cluster.sh ]]
tar -czf - . | ssh "${SSHOPTS[@]}" "${remote}" "cat > '${workdir}/dev-scripts.tar.gz'"

# The test, fixture, and gather steps source this from the remote work directory.
# Dev-scripts owns the load balancer and DNS, so no node-add helpers are needed.
cat > "${SHARED_DIR}/topology-common.sh" <<'COMMON'
set -euo pipefail
export PATH="${PWD}/bin:${PATH}"
export KUBECONFIG="${PWD}/install/auth/kubeconfig"
export REGISTRY_AUTH_FILE="${PWD}/pull-secret"
COMMON
scp "${SSHOPTS[@]}" "${SHARED_DIR}/topology-common.sh" "${remote}:${workdir}/common.sh"

# Values are passed as positional args, never expanded into generated shell code.
ssh "${SSHOPTS[@]}" "${remote}" sudo env HOME=/root bash -s -- "${workdir}" "${RELEASE_IMAGE_LATEST}" <<'REMOTE'
set -euo pipefail
umask 077
cd "$1"
monitor_pids=()

stop_install_progress() {
  local pid

  for pid in "${monitor_pids[@]}"; do
    kill "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true
  done
  monitor_pids=()
}

cleanup_remote() {
  local result=$?

  trap - EXIT
  stop_install_progress
  if ! chown -R ec2-user:ec2-user .; then
    echo 'Could not restore host file ownership' >&2
    if (( result == 0 )); then
      result=1
    fi
  fi

  exit "${result}"
}
trap cleanup_remote EXIT

release_image=$2
export PATH="${PWD}/bin:${PATH}"
export REGISTRY_AUTH_FILE="${PWD}/pull-secret"

echo 'Preparing host packages and subscription'
subscription-manager config --rhsm.manage_repos=1
if ! subscription-manager identity >/dev/null 2>&1; then
  subscription-manager register --org="$(cat subscription-manager-org)" \
    --activationkey="$(cat subscription-manager-act-key)" >/dev/null
fi
rm -f subscription-manager-org subscription-manager-act-key
subscription-manager repos --enable=rhel-9-for-x86_64-baseos-rpms --enable=rhel-9-for-x86_64-appstream-rpms
# As in baremetalds-devscripts-setup, install only the tools needed to start make.
# Dev-scripts installs the VM, network, load balancer, and Agent dependencies.
for attempt in 1 2 3; do
  printf 'Host package install: attempt %s of 3\n' "${attempt}"
  if dnf install -y git sysstat sos make podman python3 jq net-tools gcc \
    dnf-plugins-core openssl bind-utils; then
    break
  fi
  [[ ${attempt} -lt 3 ]] || exit 1
  sleep 15
done
[[ -c /dev/kvm ]]
export PATH="/usr/local/bin:${PATH}"

echo 'Preparing dev-scripts configuration and cluster state'

# Fail on reuse. Do not overwrite an earlier deployment or format host disks.
mkdir dev-scripts
tar -xzf dev-scripts.tar.gz -C dev-scripts
rm dev-scripts.tar.gz
cp pull-secret dev-scripts/pull_secret.json
# QEMU must reach the ISO under this source tree, as it does for TNF under /root.
# Allow directory traversal while keeping the input credentials at mode 0600.
chmod o+x "$(dirname "${PWD}")" "${PWD}"
chmod 755 dev-scripts
ln -s dev-scripts/ocp/transition install
# Gather reads the network name from this file.
jq -n --arg release "${release_image}" \
  '{network:"transitionbm", bridge:"transitionbm", gateway:"192.168.126.1", cidr:"192.168.126.0/24",
    clusterDomain:"transition.example.test", releaseImage:$release}' > state.json

# HA_IPV4 is three control-plane nodes and two workers. With platform None,
# dev-scripts runs an HAProxy load balancer on the host for API, MCS and
# ingress, and adds the api, api-int and *.apps records to the VM network.
cat > dev-scripts/config_root.sh <<'CONFIG'
export OPENSHIFT_CI=true
export CLUSTER_NAME=transition
export BASE_DOMAIN=example.test
export BAREMETAL_NETWORK_NAME=transitionbm
export EXTERNAL_SUBNET_V4=192.168.126.0/24
export AGENT_E2E_TEST_SCENARIO=HA_IPV4
export AGENT_E2E_TEST_BOOT_MODE=ISO
export AGENT_PLATFORM_TYPE=none
export FEATURE_SET=CustomNoUpgrade
export FEATURE_GATES=MutableTopology=true
export MASTER_MEMORY=32768
export MASTER_VCPU=8
export MASTER_DISK=120
export WORKER_MEMORY=16384
export WORKER_VCPU=8
export WORKER_DISK=120
export NUM_EXTRA_WORKERS=0
export MIRROR_IMAGES=false
export WORKING_DIR=/opt/dev-scripts
export OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY=true
CONFIG
printf 'export OPENSHIFT_RELEASE_IMAGE=%q\nexport OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE=%q\n' \
  "${release_image}" "${release_image}" >> dev-scripts/config_root.sh
printf 'export PULL_SECRET_FILE=%q\nexport SSH_PUB_KEY=%q\n' \
  "${PWD}/pull-secret" "$(cat ssh-publickey)" >> dev-scripts/config_root.sh
# Cache the EC2 resolver before dev-scripts switches to NetworkManager dnsmasq.
upstream_dns=$(awk '/^nameserver / && $2 !~ /:/ {print $2; exit}' /etc/resolv.conf)
[[ -n "${upstream_dns}" ]]
printf 'export ADDN_DNS=%q\n' "${upstream_dns}" >> dev-scripts/config_root.sh

# Dev-scripts uses xtrace internally. Keep its full output private on the host;
# gather publishes only known public files and the redacted installer log.
echo 'Starting dev-scripts Agent HA install (150 minute limit)'
# Record host disk, memory and load balancer backend state every minute so an
# install timeout can be traced to API backends going down or to host resource
# pressure. These files hold device counters and VM network addresses only.
monitor=results/host/monitor
mkdir -p "${monitor}"
iostat -dxmt 60 > "${monitor}/iostat.log" 2>&1 &
monitor_pids+=("$!")
vmstat -t -w 60 > "${monitor}/vmstat.log" 2>&1 &
monitor_pids+=("$!")
(
  started=${SECONDS}
  while true; do
    # Detach sleep from the SSH channel so an orphaned sleep cannot hold it open.
    sleep 60 < /dev/null > /dev/null 2>&1
    printf 'Dev-scripts Agent HA install: still running, elapsed %ss of 9000s\n' "$((SECONDS - started))"
    # Dev-scripts' HAProxy publishes backend health on its stats port with fixed
    # local credentials. Keep the proxy, server and status columns only.
    printf '== %s\n' "$(date -u +%FT%TZ)" >> "${monitor}/haproxy-backends.log"
    curl -sf --max-time 5 -u admin:ocp4 'http://127.0.0.1:1936/stats;csv' 2>/dev/null |
      awk -F, '!/^#/ && $2 != "FRONTEND" {print $1, $2, $18}' >> "${monitor}/haproxy-backends.log" ||
      echo 'stats unavailable' >> "${monitor}/haproxy-backends.log"
  done
) &
monitor_pids+=("$!")

# Dev-scripts' agent-config.yaml sets no host roles, so the assisted installer
# auto-assigns every host but the rendezvous one and tends to choose the
# smaller worker VMs as control plane. Its HAProxy sends API and MCS traffic to
# master-0..2 by name, so a swapped role leaves api-int without a live backend
# once bootstrap hands off. Run make agent's targets in two halves and pin the
# roles by hostname before the ISO is built.
pin_host_roles() {
  local config=ocp/transition/agent-config.yaml

  sed -E -i 's/^( *)- hostname: (master|worker)(-[0-9]+)$/&\n\1  role: \2/' "${config}"
  [[ $(grep -cE '^ *role: master$' "${config}") -eq 3 && $(grep -cE '^ *role: worker$' "${config}") -eq 2 ]]
}

run_make_agent() {
  local deadline=$((SECONDS + 9000))

  timeout --kill-after=5m 150m make agent_requirements requirements configure \
    agent_build_installer agent_prepare_release agent_configure || return
  if ! pin_host_roles; then
    echo 'Failed to pin three master and two worker host roles'
    return 1
  fi
  echo 'Pinned agent-config.yaml host roles: three masters and two workers'
  # timeout treats 0s as no limit, so stop if the shared budget is spent.
  remaining=$((deadline - SECONDS))
  (( remaining > 0 )) || return 124
  timeout --kill-after=5m "${remaining}s" make agent_create_cluster
}

if (umask 022; cd dev-scripts && run_make_agent) > dev-scripts.log 2>&1; then
  stop_install_progress
  echo 'Dev-scripts Agent HA install completed'
else
  result=$?
  stop_install_progress
  # Report only a known phase name and exit code, never raw xtrace output.
  phase=make
  for candidate in 01_agent_requirements 01_install_requirements 02_configure_host \
    03_agent_build_installer 03_build_installer 04_agent_prepare_release \
    05_agent_configure 06_agent_create_cluster; do
    if compgen -G "dev-scripts/logs/${candidate}-*.log" >/dev/null; then
      phase=${candidate}
    fi
  done
  mkdir -p results/host
  printf 'phase=%s\nexit=%s\n' "${phase}" "${result}" > results/host/dev-scripts-status.txt
  printf 'Dev-scripts failed in %s (exit %s); gathering installer and VM logs\n' "${phase}" "${result}" >&2
  exit "${result}"
fi

echo 'Recording the installed cluster state'

# Use the payload client extracted by dev-scripts in all later steps.
cp /usr/local/bin/oc bin/oc
ln -s "${PWD}/install/openshift-install" bin/openshift-install
# shellcheck source=/dev/null
source common.sh

echo 'Waiting for five ready nodes with the expected roles (20 minute limit)'
started=${SECONDS}
deadline=$((started + 1200))
attempt=0
while true; do
  attempt=$((attempt + 1))
  printf 'Node role check: attempt %s, elapsed %ss of 1200s\n' "${attempt}" "$((SECONDS - started))"
  # Three dedicated control-plane nodes and two schedulable workers. Origin
  # requires that no control-plane node carries the worker role.
  if oc --request-timeout=30s get nodes -o json > initial-nodes.json 2>/dev/null && jq -e '
    def ready: any(.status.conditions[]?; .type == "Ready" and .status == "True");
    def cp: .metadata.labels | has("node-role.kubernetes.io/master") or has("node-role.kubernetes.io/control-plane");
    def worker: .metadata.labels | has("node-role.kubernetes.io/worker");
    (.items | length) == 5 and all(.items[]; ready) and
    ([.items[] | select(cp and (worker | not))] | length) == 3 and
    ([.items[] | select(worker and (cp | not) and (.spec.unschedulable | not))] | length) == 2
    ' initial-nodes.json >/dev/null; then
    echo 'Node role checks passed: three dedicated control-plane nodes and two schedulable workers'
    break
  fi

  if (( SECONDS >= deadline )); then
    echo 'Timed out waiting for the expected nodes and roles' >&2
    exit 1
  fi

  sleep 15
done

# Inventory is public triage data: node names, roles and addresses only.
jq '[.items[] | {name: .metadata.name,
  role: (if (.metadata.labels | has("node-role.kubernetes.io/worker")) then "worker" else "control-plane" end),
  ip: ([.status.addresses[] | select(.type == "InternalIP") | .address][0])}]' initial-nodes.json > inventory.json

# Operators can start another rollout just after the installer reports success.
echo 'Waiting for cluster operators to settle'
started=${SECONDS}
deadline=$((started + 1200))
attempt=0
while true; do
  attempt=$((attempt + 1))
  printf 'Cluster operator check: attempt %s, elapsed %ss of 1200s\n' "${attempt}" "$((SECONDS - started))"
  if oc --request-timeout=30s get clusteroperators -o json 2>/dev/null | jq -e '.items | length > 0 and all(.[];
    any(.status.conditions[]; .type == "Available" and .status == "True") and
    all(.status.conditions[]; (.type != "Degraded" and .type != "Progressing") or .status == "False"))' >/dev/null; then
    echo 'Cluster operator checks passed'
    break
  fi

  if (( SECONDS >= deadline )); then
    echo 'Timed out waiting for cluster operators to settle' >&2
    exit 1
  fi

  sleep 10
done
echo 'Checking that MutableTopology is enabled'
oc get featuregate cluster -o json | jq -e '.spec.featureSet == "CustomNoUpgrade" and
  any(.status.featureGates[]; any(.enabled[]; .name == "MutableTopology"))' >/dev/null
REMOTE

echo 'Copying the cluster handoff files for later steps'

# These files contain credentials. Keep them in SHARED_DIR, never ARTIFACT_DIR.
scp "${SSHOPTS[@]}" "${remote}:${workdir}/install/auth/kubeconfig" "${SHARED_DIR}/kubeconfig"
scp "${SSHOPTS[@]}" "${remote}:${workdir}/state.json" "${SHARED_DIR}/topology-state.json"
scp "${SSHOPTS[@]}" "${remote}:${workdir}/inventory.json" "${SHARED_DIR}/topology-inventory.json"
