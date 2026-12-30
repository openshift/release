#!/bin/bash
set -euo pipefail

gather_skipped=false
transfer_archive=''

finish_step() {
  local result=$?

  trap - EXIT
  if [[ -n "${transfer_archive}" ]]; then
    rm -f -- "${transfer_archive}" || echo 'Gather warning: could not remove the temporary archive' >&2
  fi

  if (( result != 0 )); then
    printf 'Gather step: failed (exit %s)\n' "${result}" >&2
  elif [[ "${gather_skipped}" == true ]]; then
    echo 'Gather step: skipped (no EC2 host handoff)'
  else
    echo 'Gather step: completed successfully'
  fi

  exit "${result}"
}
trap finish_step EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

echo 'Gather step: starting'

# The host may not exist if EC2 allocation failed. Cleanup still runs next.
if [[ ! -s "${SHARED_DIR}/remote_workdir" || ! -s "${SHARED_DIR}/public_address" ]]; then
  gather_skipped=true
  exit 0
fi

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
  -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/ssh-privatekey")
remote="$(cat "${SHARED_DIR}/ssh_user")@$(cat "${SHARED_DIR}/public_address")"
workdir=$(cat "${SHARED_DIR}/remote_workdir")

ssh "${SSHOPTS[@]}" "${remote}" sudo bash -s -- "${workdir}" <<'REMOTE'
set -uo pipefail
cd "$1" || exit 1
mkdir -p results/host results/cluster || exit 1
warnings=0

warn() {
  warnings=$((warnings + 1))
  printf 'Gather warning: %s\n' "$1" >&2
}

# The install step links bin/oc only after a successful install. Fall back to the
# client dev-scripts extracts to /usr/local/bin, which sudo's secure_path omits.
export PATH="${PWD}/bin:${PATH}:/usr/local/bin"
export KUBECONFIG="${PWD}/install/auth/kubeconfig"

collect_operator_logs() {
  local namespace=$1 operator=$2 pods pod log
  local directory="results/cluster/operator-logs/${namespace}"

  if ! mkdir -p "${directory}"; then
    warn "could not create log directory for ${operator}"
    return
  fi

  if ! pods=$(timeout 20s oc -n "${namespace}" get pods -o json 2>/dev/null |
    jq -er --arg prefix "${operator}-" '.items[].metadata.name | select(startswith($prefix))' 2>/dev/null); then
    warn "could not find pods for ${operator}"
    return
  fi

  while IFS= read -r pod; do
    log="${directory}/${pod}"
    if ! timeout 20s oc -n "${namespace}" logs "${pod}" -c "${operator}" \
      --timestamps --tail=5000 --limit-bytes=4194304 > "${log}.log" 2>/dev/null; then
      warn "could not collect current logs for ${operator}"
    fi

    # No previous log is normal if the container never restarted.
    timeout 20s oc -n "${namespace}" logs "${pod}" -c "${operator}" \
      --previous --timestamps --tail=5000 --limit-bytes=4194304 > "${log}-previous.log" 2>/dev/null || true
    if [[ ! -s "${log}-previous.log" ]]; then
      rm -f -- "${log}-previous.log"
    fi
  done <<< "${pods}"
}

collect_node_operator_logs() {
  local nodes node
  local directory=results/cluster/operator-logs/openshift-config-operator

  if ! mkdir -p "${directory}"; then
    warn 'could not create node log directory'
    return
  fi

  if ! nodes=$(timeout 20s oc get nodes -l node-role.kubernetes.io/master -o name 2>/dev/null); then
    warn 'could not list control-plane nodes for config-operator logs'
    return
  fi

  # The old pod may already be gone from the API. Check every control-plane
  # node for config-operator container logs before kubelet removes them.
  while IFS= read -r node; do
    [[ -n "${node}" ]] || continue
    if ! timeout --kill-after=10s 60s oc --request-timeout=30s debug "${node}" --quiet -T -- \
      chroot /host bash -s > "${directory}/node-${node#node/}.log" 2>/dev/null <<'NODE_LOGS'
shopt -s nullglob
for log in /var/log/pods/openshift-config-operator_openshift-config-operator-*/openshift-config-operator/*.log; do
  [[ -f "${log}" && ! -L "${log}" ]] || continue
  printf '\n--- %s ---\n' "${log#/var/log/pods/}"
  tail -c 4194304 -- "${log}"
done | tail -c 8388608
NODE_LOGS
    then
      warn 'could not collect node-local config-operator logs from a control-plane node'
    fi
  done <<< "${nodes}"
}

# A failed install leaves a kubeconfig behind with no API serving. Probe first so
# every request below does not wait out its own timeout, retrying so a brief API
# blip does not drop the cluster diagnostics (at most about 3 minutes).
cluster_api=false
if [[ -s "${KUBECONFIG}" ]]; then
  for attempt in 1 2 3 4; do
    if timeout 45s oc --request-timeout=30s get --raw=/version > /dev/null 2>&1; then
      cluster_api=true
      break
    fi
    printf 'Cluster API probe: attempt %s of 4 failed\n' "${attempt}"
    (( attempt == 4 )) || sleep 15
  done
fi
if [[ "${cluster_api}" != true ]]; then
  # Tells the CI side to collect node logs over SSH instead.
  touch results/host/cluster-api-unavailable
  [[ -s "${KUBECONFIG}" ]] && warn 'the cluster API is not answering; skipping cluster collection'
fi

if [[ "${cluster_api}" == true ]]; then
  echo 'Collecting operator logs and cluster events'
  collect_node_operator_logs
  collect_operator_logs openshift-config-operator openshift-config-operator
  collect_operator_logs openshift-machine-config-operator machine-config-operator
  collect_operator_logs openshift-etcd-operator etcd-operator
  timeout 2m oc get events -A -o yaml > results/cluster/events.yaml 2>/dev/null || warn 'could not collect cluster events'
fi

echo 'Collecting VM and host status'

# Copy only known public files. Install assets and Ignition contain credentials.
cp inventory.json state.json results/host/ 2>/dev/null || warn 'some host state files are unavailable'
virsh list --all > results/host/vms.txt 2>/dev/null || warn 'could not list VMs'
network=$(jq -er '.network // "transitionbm"' state.json 2>/dev/null) || network=transitionbm
virsh net-dumpxml "${network}" > results/host/network.xml 2>/dev/null || warn 'could not collect VM network state'
journalctl --no-pager -u libvirtd -u virtqemud -u virtnetworkd -u haproxy > results/host/services.log 2>/dev/null || warn 'could not collect host service logs'
cp /var/log/libvirt/qemu/*.log results/host/ 2>/dev/null || warn 'VM logs are unavailable'
# Node addresses and names, used by the CI-side node log collection below.
cp install/hosts results/host/node-hosts.txt 2>/dev/null || warn 'the dev-scripts node list is unavailable'
# Dev-scripts runs the API and ingress load balancer as a podman container.
podman ps -a --filter name=extlb- > results/host/load-balancer.txt 2>&1 || warn 'could not collect load balancer state'
{ uptime; free -m; df -h; } > results/host/resources.txt 2>&1 || warn 'could not collect host resource usage'

echo 'Collecting a filtered dev-scripts error summary'
# Dev-scripts logs include shell tracing and credential/config dumps. Extract
# diagnostics before writing artifacts; never copy the raw logs or nearby lines.
if ! python3 - 2>/dev/null <<'DEV_SCRIPTS_ERRORS'
from collections import deque
import json
from pathlib import Path
import re

phases = (
    'make', '01_agent_requirements', '01_install_requirements', '02_configure_host',
    '03_agent_build_installer', '03_build_installer', '04_agent_prepare_release',
    '05_agent_configure', '06_agent_create_cluster',
)
phase, exit_code = 'unknown', 'unknown'
status = Path('results/host/dev-scripts-status.txt')
if status.is_file():
    for line in status.read_text(errors='replace').splitlines():
        key, _, value = line.partition('=')
        if key == 'phase' and value in phases:
            phase = value
        if key == 'exit' and re.fullmatch(r'[0-9]{1,3}', value) and int(value) <= 255:
            exit_code = str(int(value))

sources = [('make', Path('dev-scripts.log'))]
if phase in phases[1:]:
    # Match the known phase only. Keep names, paths and command arguments private.
    sources.extend((phase, path) for path in sorted(Path('dev-scripts/logs').glob(phase + '-*.log'))[-2:])

ansi = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
timestamp = re.compile(r'^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?\s+')
diagnostic = re.compile(
    r'\b(?:error|fatal|failed|failure|panic|exception|timed out|permission denied|'
    r'not found|no such file|unbound variable)\b|\b\w+(?:Error|Exception):', re.I)
sensitive = re.compile(
    r'\b(?:password|passwd|secret|auth|api[-_ ]?key|credentials?|pull[-_ ]?secret|authorization|bearer|token|'
    r'client[-_ ]?key|private[-_ ]?key|kubeconfig|dockerconfigjson|auths|'
    r'identitytoken|activation[-_ ]?key|subscription[-_ ]?manager[-_ ]?org)\b', re.I)
credential_assignment = re.compile(
    r'(?:^|[^\w])[-\w.]*(?:password|passwd|token|secret|auth|credential|key)[-\w.]*'
    r'["\']?\s*[:=]', re.I)
messages = deque(maxlen=80)
read_count, omitted = 0, 0

for label, path in sources:
    if not path.is_file() or path.is_symlink():
        continue

    read_count += 1
    # Bound reads even when make has produced hours of verbose output.
    with path.open('rb') as stream:
        stream.seek(0, 2)
        offset = max(0, stream.tell() - 4 * 1024 * 1024)
        stream.seek(offset)
        if offset:
            stream.readline()
        lines = stream.read().decode('utf-8', errors='replace').splitlines()

    for raw in lines:
        line = timestamp.sub('', ansi.sub('', raw).strip())
        if not line or line.startswith(('+', '++', '---', '>>>')):
            continue

        # Select only the message from structured loggers, never their fields.
        if line.startswith('{'):
            try:
                record = json.loads(line)
            except (ValueError, TypeError):
                continue
            if not isinstance(record, dict) or str(record.get('level', '')).lower() not in ('error', 'fatal', 'panic'):
                continue
            line = record.get('msg', record.get('message', ''))
            if not isinstance(line, str):
                continue
            cause = record.get('error')
            if isinstance(cause, str) and cause:
                line += '; cause: ' + cause
        elif re.search(r'\blevel=(?:error|fatal|panic)\b', line, re.I):
            fields = []
            for match in re.finditer(r'\b(msg|message|error)=("(?:\\.|[^"\\])*"|[^\s]+)', line):
                value = match.group(2)
                try:
                    fields.append(json.loads(value) if value.startswith('"') else value)
                except ValueError:
                    continue
            if not fields:
                continue
            line = '; cause: '.join(fields)
        elif not diagnostic.search(line) and not re.match(r'^make(?:\[\d+\])?: \*\*\*', line):
            continue

        # A diagnostic that embeds credential material is unsafe even if one
        # value could be masked: config dumps can span lines or contain JSON.
        if (sensitive.search(line) or credential_assignment.search(line) or
                re.search(r'\b[A-Z_][A-Z0-9_]*=', line) or any(char in line for char in '{}')):
            omitted += 1
            continue

        line = re.sub(r'\b[a-zA-Z][a-zA-Z0-9+.-]*://[^\s<>"\']+', '[URL]', line)
        line = re.sub(r'\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b', '[ADDRESS]', line)
        line = re.sub(r'\b[0-9a-fA-F]*:[0-9a-fA-F:]+(?:%[\w.-]+)?\b', '[ADDRESS]', line)
        line = re.sub(r'(?<!\w)(?:/|\./|\.\./)[^\s:;,)\]"\']+', '[PATH]', line)
        line = re.sub(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|`[^`]*`', '[VALUE]', line)
        line = re.sub(r'\b[\w-]+(?:\.[\w-]+)+\b|\b(?:[\w-]+[_-])?(?:master|worker|infra)[_-]\d+\b', '[NAME]', line)
        line = re.sub(r'(?<!\w)[A-Za-z0-9_+/=-]{24,}(?!\w)', '[VALUE]', line)
        line = ''.join(char for char in line if char.isprintable())[:500]
        if line:
            item = f'{label}: {line}'
            if not messages or messages[-1] != item:
                messages.append(item)

report = [f'phase={phase}', f'exit={exit_code}', f'logs_read={read_count}',
          f'credential_or_config_diagnostics_omitted={omitted}']
report.extend(messages or ['No safe error diagnostics found in the available log tails.'])
Path('results/host/dev-scripts-errors.txt').write_text('\n'.join(report) + '\n')
print(f'Dev-scripts error summary saved: {read_count} logs checked, {len(messages)} diagnostics retained')
DEV_SCRIPTS_ERRORS
then
  warn 'could not collect the dev-scripts error summary'
fi

echo 'Collecting the redacted installer log'
if [[ -s install/.openshift_install.log ]]; then
  # Redact before writing artifacts; keep the surrounding log text intact.
  sed -E 's/(password: (\\?")?)[^"\\[:space:]]+/\1REDACTED/g' \
    install/.openshift_install.log > results/cluster/install.log || warn 'could not collect the installer log'
else
  echo 'Installer log is not available yet'
fi
if [[ "${cluster_api}" == true ]]; then
  echo 'Collecting cluster state (up to 2 minutes per request)'
  timeout 2m oc get nodes,clusteroperators -o yaml > results/cluster/status.yaml 2>&1 || warn 'could not collect node and operator state'
  timeout 2m oc get infrastructure cluster -o yaml > results/cluster/infrastructure.yaml 2>&1 || warn 'could not collect infrastructure state'
  # Quick triage views of node roles and scheduling, rollouts, and the replica
  # counts that follow the infrastructure topology.
  timeout 2m oc get nodes -o wide > results/cluster/nodes.txt 2>&1 || warn 'could not collect the node summary'
  timeout 2m oc get clusteroperators > results/cluster/clusteroperators.txt 2>&1 || warn 'could not collect the operator summary'
  timeout 2m oc get machineconfigpools -o yaml > results/cluster/machineconfigpools.yaml 2>&1 || warn 'could not collect machine config pools'
  timeout 2m oc -n openshift-ingress-operator get ingresscontroller default -o yaml \
    > results/cluster/ingresscontroller.yaml 2>&1 || warn 'could not collect the default IngressController'
  {
    timeout 1m oc -n openshift-ingress get deployment router-default -o wide
    timeout 1m oc -n openshift-console get deployment console -o wide
    timeout 1m oc -n openshift-monitoring get statefulset prometheus-k8s alertmanager-main -o wide
    timeout 1m oc get pods -A -o wide --field-selector=status.phase!=Running,status.phase!=Succeeded
  } > results/cluster/workloads.txt 2>&1 || warn 'could not collect the workload replica summary'
  echo 'Starting must-gather (20 minute limit)'
  started=${SECONDS}
  deadline=$((started + 1200))
  must_gather_result=1
  : > results/cluster/must-gather.log
  for attempt in 1 2 3; do
    remaining=$((deadline - SECONDS))
    if (( remaining <= 0 )); then
      break
    fi

    printf 'Must-gather startup: attempt %s of 3, elapsed %ss of 1200s\n' "${attempt}" "$((SECONDS - started))"
    attempt_log="results/cluster/must-gather-attempt-${attempt}.log"
    if timeout --kill-after=1m "${remaining}s" oc adm must-gather --dest-dir=results/cluster/must-gather \
        > "${attempt_log}" 2>&1; then
      must_gather_result=0
    else
      must_gather_result=$?
    fi
    printf 'Must-gather attempt %s (exit %s)\n' "${attempt}" "${must_gather_result}" >> results/cluster/must-gather.log
    cat "${attempt_log}" >> results/cluster/must-gather.log || warn 'could not append a must-gather attempt log'
    if (( must_gather_result == 0 )); then
      echo 'Must-gather completed successfully'
      break
    fi

    # A new namespace's default account may not exist at the first pod create.
    # Retry only that startup race, using this attempt's log rather than old errors.
    if (( attempt == 3 || must_gather_result == 124 || must_gather_result == 137 )) ||
      ! grep -Eq 'error looking up service account.*serviceaccounts?[[:space:]]+"?default"?[[:space:]]+not found' "${attempt_log}"; then
      break
    fi
    remaining=$((deadline - SECONDS))
    if (( remaining <= 0 )); then
      break
    fi
    retry_delay=10
    if (( remaining < retry_delay )); then
      retry_delay=${remaining}
    fi
    printf 'Must-gather service account startup pending; retrying in %ss\n' "${retry_delay}"
    sleep "${retry_delay}"
  done
  if (( must_gather_result != 0 )); then
    warn 'must-gather did not complete successfully'
  fi
else
  echo 'Skipping cluster collection: no cluster API is available'
fi
printf 'Host and cluster collection finished with %s warnings\n' "${warnings}"

# One archive avoids an SSH round trip for every small must-gather file.
echo 'Packing collected files for transfer (5 minute limit)'
if ! timeout --kill-after=10s 5m tar -czf gather.tar.gz -C results . 2>/dev/null; then
  echo 'Could not pack the gathered files' >&2
  exit 1
fi
if ! chown ec2-user:ec2-user gather.tar.gz 2>/dev/null; then
  echo 'Could not set the archive ownership for transfer' >&2
  exit 1
fi
echo 'Collected files packed successfully'
REMOTE

mkdir -p "${ARTIFACT_DIR}"
# Keep the uncensored archive outside Prow's upload directory, even if interrupted.
transfer_archive=$(mktemp "${TMPDIR:-/tmp}/topology-gather.XXXXXX.tar.gz")
echo 'Copying the gathered archive to CI (20 minute limit)'
if timeout --kill-after=10s 20m scp "${SSHOPTS[@]}" "${remote}:${workdir}/gather.tar.gz" "${transfer_archive}" 2>/dev/null; then
  echo 'Gathered archive copied successfully'
else
  result=$?
  printf 'Could not copy the gathered archive (exit %s)\n' "${result}" >&2
  exit "${result}"
fi

# Keep the existing browsable artifact paths and let Prow censor files individually.
echo 'Unpacking gathered files into CI artifacts (5 minute limit)'
if ! timeout --kill-after=10s 5m tar -xzf "${transfer_archive}" -C "${ARTIFACT_DIR}" --no-same-owner --no-same-permissions 2>/dev/null; then
  echo 'Could not unpack the gathered archive' >&2
  exit 1
fi
echo 'Gathered files unpacked successfully'

# Without a cluster handoff or a reachable API, must-gather cannot explain the
# failure. The nodes trust the cluster profile key, which only this pod holds,
# so reach them through the EC2 host. Collect control-plane container logs and
# node journals.
if [[ ( ! -s "${SHARED_DIR}/kubeconfig" || -e "${ARTIFACT_DIR}/host/cluster-api-unavailable" ) &&
  -s "${ARTIFACT_DIR}/host/node-hosts.txt" ]]; then
  echo 'No reachable cluster API; collecting node logs through the EC2 host (up to 4 minutes per node)'
  printf -v proxy_command 'ssh %s-W %%h:%%p %q' "$(printf '%q ' "${SSHOPTS[@]}")" "${remote}"
  while read -r ip name _ || [[ -n "${ip:-}" ]]; do
    if [[ ! "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || ! "${name}" =~ ^[a-z0-9-]+$ ]]; then
      echo 'Gather warning: skipping a malformed node list entry' >&2
      continue
    fi
    node_dir="${ARTIFACT_DIR}/nodes/${name}"
    mkdir -p "${node_dir}"
    printf 'Collecting node logs from %s\n' "${name}"
    if ! timeout --kill-after=10s 2m ssh "${SSHOPTS[@]}" -o ProxyCommand="${proxy_command}" "core@${ip}" \
      sudo bash -s > "${node_dir}/status.log" 2>&1 <<'NODE'
uptime
free -m
df -h /var
printf '\n--- containers\n'
crictl ps -a
for name in etcd kube-apiserver kube-controller-manager; do
  for id in $(crictl ps -a --name "^${name}\$" -q 2>/dev/null | head -3); do
    printf '\n--- %s container %s (last 400 lines)\n' "${name}" "${id}"
    crictl logs --tail 400 "${id}" 2>&1
  done
done
printf '\n--- kernel warnings\n'
journalctl -b -k --no-pager | grep -iE 'blocked for more than|hung_task|i/o error|out of memory|oom-kill|watchdog' | tail -50
NODE
    then
      echo 'Gather warning: could not collect node status' >&2
    fi
    if ! timeout --kill-after=10s 2m ssh -n "${SSHOPTS[@]}" -o ProxyCommand="${proxy_command}" "core@${ip}" \
      "sudo journalctl -b --no-pager -o short-iso -u kubelet -u crio -u bootkube -u release-image -u agent -u assisted-service | tail -c 4194304" \
      > "${node_dir}/journal.log" 2>&1; then
      echo 'Gather warning: could not collect the node journal' >&2
    fi
  done < "${ARTIFACT_DIR}/host/node-hosts.txt"
fi
