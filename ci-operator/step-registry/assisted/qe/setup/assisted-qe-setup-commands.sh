#!/bin/bash
# Thin launcher: lease resolution, credential transfer and the pod-side SSH
# helper stay here; all host logic lives in the KNI repo under ci/ (pinned,
# verified ref). The regression/gather/release steps use the helper.
set -euo pipefail
umask 077
host_alias=${ASSISTED_QE_HOST:?No host lease}
[[ "$host_alias" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "Unsafe Boskos lease name: $host_alias" >&2; exit 1; }
host_file="/var/run/assisted-qe-host-mappings/$host_alias/$host_alias"
[[ -s "$host_file" ]] || { echo "Missing host mapping secret for $host_alias (expected at $host_file)" >&2; exit 1; }
host=$(cat "$host_file")
[[ "$host" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]+$ ]] || { echo "Malformed host mapping for $host_alias" >&2; exit 1; }
[[ "$QE_OCP_VERSION" =~ ^[0-9]+\.[0-9]+$ ]] || { echo "Unsafe QE_OCP_VERSION" >&2; exit 1; }
[[ "$QE_SSH_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "Unsafe SSH user" >&2; exit 1; }
[[ "$ASSISTED_TEST_INFRA_MARKER" =~ ^[a-z0-9_]+$ ]] || { echo "Unsafe marker" >&2; exit 1; }
[[ "$ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL" =~ ^[0-9]+$ ]] || { echo "Unsafe parallelism" >&2; exit 1; }
[[ "$ASSISTED_API_ENDPOINT" =~ ^https:// ]] || { echo "Endpoint must be https" >&2; exit 1; }
[[ "$ASSISTED_TEST_INFRA_BRANCH" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]] || { echo "Unsafe infra branch" >&2; exit 1; }
[[ "$KNI_ASSISTED_INSTALLER_AUTO_BRANCH" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]] || { echo "Unsafe kni branch" >&2; exit 1; }
[[ "$BASE_DOMAIN" =~ ^[a-z0-9][a-z0-9.-]+$ ]] || { echo "Unsafe BASE_DOMAIN" >&2; exit 1; }
for name in MASTER_DISK_SIZE WORKER_DISK_SIZE MASTER_MEMORY WORKER_MEMORY MASTER_VCPUS WORKER_VCPUS; do
    [[ "${!name}" =~ ^[0-9]+$ ]] || { echo "Unsafe $name" >&2; exit 1; }
done

ci_repo=${ASSISTED_QE_CI_REPO:-https://gitlab.cee.redhat.com/dasulin/kni-assisted-installer-auto.git}
ci_branch=${ASSISTED_QE_CI_BRANCH:-ci-playbooks}
ci_ref=${ASSISTED_QE_CI_REF:-3d2fc18e56f3dee82e37c1364fbe57ce5220ecdc}
[[ "$ci_ref" =~ ^[0-9a-f]{40}$ ]] || { echo "ASSISTED_QE_CI_REF must be a full SHA" >&2; exit 1; }

cat > "${SHARED_DIR}/qe-ssh.sh" <<'HELPER'
set -euo pipefail
umask 077
key=$(mktemp)
cp /var/run/assisted-qe/ssh-privatekey "$key"
chmod 600 "$key"
trap 'rm -f "$key"' EXIT
ssh_options=(-i "$key" -o BatchMode=yes -o IdentitiesOnly=yes
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null
    -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=6)
host=$(cat "${SHARED_DIR}/qe-host")
ssh_user=$(cat "${SHARED_DIR}/qe-user")
# Commands are constructed locally with quoted, validated paths.
# shellcheck disable=SC2029
qe_ssh() { ssh "${ssh_options[@]}" "${ssh_user}@${host}" "$@"; }
qe_ci_dir() { qe_ssh 'printf %s "$HOME/.qe-ci-tools"'; }
HELPER
printf '%s\n' "$host" > "${SHARED_DIR}/qe-host"
printf '%s\n' "$QE_SSH_USER" > "${SHARED_DIR}/qe-user"
source "${SHARED_DIR}/qe-ssh.sh"

# The pod picks the workspace name so credentials can be staged before the
# host-side provisioning runs; provision reuses it (mkdir -p semantics).
work=/var/tmp/assisted-qe/run.${BUILD_ID:?}$RANDOM$RANDOM
[[ "$work" =~ ^/var/tmp/assisted-qe/run\.[[:alnum:]]+$ ]]
cmd=$(cat <<REMOTE_CMD
set -e
sudo -n mkdir -p /var/tmp/assisted-qe '$work/secrets' '$work/results' '$work/public' '$work/assisted-test-infra/storage_pool'
sudo -n chmod 755 /var/tmp/assisted-qe '$work' '$work/results' '$work/public' '$work/assisted-test-infra' '$work/assisted-test-infra/storage_pool'
sudo -n chmod 700 '$work/secrets'
sudo -n chown -R '$QE_SSH_USER':'$QE_SSH_USER' '$work'
REMOTE_CMD
)
qe_ssh "$cmd"
printf '%s\n' "$work" > "${SHARED_DIR}/qe-workspace"

for name in ocm-offline-token second-ocm-offline-token; do
    credential="/var/run/assisted-qe-vault/$name/$name"
    [[ -s "$credential" ]] || { echo "Missing required workload credential: $name" >&2; exit 1; }
    qe_ssh "umask 077; cat > '$work/secrets/$name'" < "$credential"
done

# Provisioning environment: no secrets, only knobs (tokens stay in files).
{
    printf 'export WORKSPACE=%q\n' "$work"
    printf 'export QE_OCP_VERSION=%q\n' "$QE_OCP_VERSION"
    printf 'export ASSISTED_API_ENDPOINT=%q\n' "$ASSISTED_API_ENDPOINT"
    printf 'export BASE_DOMAIN=%q\n' "$BASE_DOMAIN"
    printf 'export ASSISTED_TEST_INFRA_BRANCH=%q\n' "$ASSISTED_TEST_INFRA_BRANCH"
    printf 'export KNI_ASSISTED_INSTALLER_AUTO_BRANCH=%q\n' "$KNI_ASSISTED_INSTALLER_AUTO_BRANCH"
    printf 'export ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL=%q\n' "$ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL"
    printf 'export ASSISTED_TEST_INFRA_MARKER=%q\n' "$ASSISTED_TEST_INFRA_MARKER"
    printf 'export MASTER_DISK_SIZE=%q\n' "$MASTER_DISK_SIZE"
    printf 'export WORKER_DISK_SIZE=%q\n' "$WORKER_DISK_SIZE"
    printf 'export MASTER_MEMORY=%q\n' "$MASTER_MEMORY"
    printf 'export WORKER_MEMORY=%q\n' "$WORKER_MEMORY"
    printf 'export MASTER_VCPUS=%q\n' "$MASTER_VCPUS"
    printf 'export WORKER_VCPUS=%q\n' "$WORKER_VCPUS"
    printf 'export QE_PREPARE_TIMEOUT=%q\n' "${QE_PREPARE_TIMEOUT:-95m}"
} | qe_ssh "umask 077; cat > '$work/provision.env'"

printf -v remote_cmd 'bash -s -- %q %q %q %q' "$ci_repo" "$ci_branch" "$ci_ref" "$work/provision.env"
# shellcheck disable=SC2029
qe_ssh "$remote_cmd" <<'REMOTE'
set -euo pipefail
ci_repo=$1; ci_branch=$2; ci_ref=$3; env_file=$4
command -v git >/dev/null || { echo 'setup: git is not installed on the host' >&2; exit 1; }
command -v ansible-playbook >/dev/null || { echo 'setup: ansible-playbook is not installed on the host' >&2; exit 1; }
ci_dir="$HOME/.qe-ci-tools"
rm -rf "$ci_dir"
git clone --quiet --depth 1 --branch "$ci_branch" "$ci_repo" "$ci_dir"
resolved=$(git -C "$ci_dir" rev-parse HEAD)
[[ "$resolved" == "$ci_ref" ]] || { echo "setup: ci tools ref mismatch: cloned $resolved, expected $ci_ref" >&2; exit 1; }
set -a
# shellcheck disable=SC1090
. "$env_file"
set +a
cd "$ci_dir"
ansible-playbook -i localhost, -c local ci/provision.yaml
REMOTE
echo "setup: provisioning complete (workspace $work)"
