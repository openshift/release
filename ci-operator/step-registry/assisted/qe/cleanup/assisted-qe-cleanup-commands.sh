#!/bin/bash
# Resolve the lease once. Subsequent steps use the same SSH identity and checkout.
set -euo pipefail
umask 077
host_alias=${ASSISTED_QE_HOST:?No host lease}
[[ "$host_alias" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "Invalid Boskos lease name" >&2; exit 1; }
host_file="/var/run/assisted-qe-host-mappings/$host_alias/$host_alias"
[[ -s "$host_file" ]] || { echo "No mapping for the leased host" >&2; exit 1; }
host=$(cat "$host_file")
[[ "$host" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]+$ && "$QE_SSH_USER" =~ ^[a-z_][a-z0-9_-]*$ ]]
[[ "$ASSISTED_QE_CI_REF" =~ ^[0-9a-f]{40}$ ]]
work="/var/tmp/assisted-qe/run.${BUILD_ID:?}$RANDOM$RANDOM"
[[ "$work" =~ ^/var/tmp/assisted-qe/run\.[[:alnum:]]+$ ]]
printf '%s\n' "$work" > "${SHARED_DIR}/qe-workspace"
printf '%s\n' "$host" > "${SHARED_DIR}/qe-host"
printf '%s\n' "$QE_SSH_USER" > "${SHARED_DIR}/qe-user"
printf '%s\n' "$ASSISTED_QE_CI_REF" > "${SHARED_DIR}/qe-ref"
cat > "${SHARED_DIR}/qe-ssh.sh" <<'HELPER'
umask 077
key=$(mktemp)
trap 'rm -f "$key"' EXIT
cp /var/run/assisted-qe/ssh-privatekey "$key"
known_hosts=/var/run/assisted-qe-known-hosts/known_hosts
[[ -s "$known_hosts" ]] || { echo "Trusted host keys are missing" >&2; exit 1; }
host=$(cat "${SHARED_DIR}/qe-host")
ssh_user=$(cat "${SHARED_DIR}/qe-user")
work=$(cat "${SHARED_DIR}/qe-workspace")
ci_dir="$work/ci-tools"
ref=$(cat "${SHARED_DIR}/qe-ref")
[[ "$work" =~ ^/var/tmp/assisted-qe/run\.[[:alnum:]]+$ && "$ref" =~ ^[0-9a-f]{40}$ ]]
qe_ssh() {
    ssh -i "$key" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes \
        -o "UserKnownHostsFile=$known_hosts" -o GlobalKnownHostsFile=/dev/null -o ConnectTimeout=30 \
        -o ServerAliveInterval=30 -o ServerAliveCountMax=4 "${ssh_user}@${host}" "$@"
}
qe_check_pin() {
    local head
    head=$(qe_ssh "git -C '$ci_dir' rev-parse HEAD") && [[ "$head" == "$ref" ]]
}
qe_put_secret() {
    local name=$1 file=$2
    [[ "$name" =~ ^[a-z0-9-]+$ && -s "$file" ]] || return 1
    qe_ssh "umask 077; cat > '$work/secrets/$name'" < "$file"
}
HELPER
source "${SHARED_DIR}/qe-ssh.sh"
printf -v bootstrap 'bash -s -- %q %q %q' "$work" "$ASSISTED_QE_CI_REPO" "$ref"
qe_ssh "$bootstrap" <<'REMOTE'
set -euo pipefail
work=$1 repo=$2 pin=$3
umask 077
sudo -n install -d -m 0755 /var/tmp/assisted-qe
sudo -n mkdir -m 0755 -- "$work"
sudo -n chown "$(id -u):$(id -g)" "$work"
mkdir -m 0700 "$work/secrets" "$work/results"
git init --quiet "$work/ci-tools"
cd "$work/ci-tools"
git fetch --quiet --depth=1 "$repo" "$pin"
git checkout --quiet --detach FETCH_HEAD
[[ "$(git rev-parse HEAD)" == "$pin" ]]
REMOTE
qe_check_pin
qe_ssh "cd '$ci_dir' && python3 -m ci.cleanup.cleanup '$work' --stage-token-stdin" \
    < /var/run/assisted-qe-vault/ocm-offline-token/ocm-offline-token
