#!/bin/bash

set -euo pipefail

deployment_dir=$(<"${SHARED_DIR}/dpf-deployment-dir")
remote_host=$(<"${CLUSTER_PROFILE_DIR}/remote-host")
key_file=$(mktemp)
trap 'rm -f "${key_file}"' EXIT
base64 --decode < "${CLUSTER_PROFILE_DIR}/private-key" > "${key_file}"
printf '\n' >> "${key_file}"

printf -v remote_command '%q ' bash -s -- "${deployment_dir}" "${ZT_TENANT_CLUSTER_NAME}" "${ZT_TENANT_CLUSTER_NETWORK_CIDR}"
echo "Deploying tenant ${ZT_TENANT_CLUSTER_NAME} on the physical DPU hosts."
ssh -q -i "${key_file}" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
  -o UserKnownHostsFile=/dev/null -o ConnectTimeout=30 -o ServerAliveInterval=10 \
  -o ServerAliveCountMax=3 "root@${remote_host}" "${remote_command}" <<'REMOTE'
set -euo pipefail
cd -- "$1"
umask 077
log=logs/deploy-zt-tenant-cluster.log
# A remote make can outlive SSH. Keep the lock for as long as it writes to the log.
exec 9>>"$log"
if ! flock -n 9; then
  echo "Tenant deployment is already running in $PWD. See $PWD/$log." >&2
  exit 1
fi
echo "Writing make output to $PWD/$log"
printf '\n[%s] Deploying %s with pod CIDR %s\n' "$(date -Is)" "$2" "$3" >&9
status=0
make deploy-zt-tenant-cluster DPF_DEPLOYMENT_MODE=zero-trust \
  ZT_TENANT_CLUSTER_NAME="$2" ZT_TENANT_CLUSTER_NETWORK_CIDR="$3" >&9 2>&1 || status=$?
printf '[%s] make exited with status %s\n' "$(date -Is)" "$status" >&9
if (( status != 0 )); then
  exit "$status"
fi

printf '[%s] Verifying host restrictions for tenant %s\n' "$(date -Is)" "$2" | tee -a "$log"
make verify-zt-host-restriction DPF_DEPLOYMENT_MODE=zero-trust 2>&1 | tee -a "$log"
REMOTE
