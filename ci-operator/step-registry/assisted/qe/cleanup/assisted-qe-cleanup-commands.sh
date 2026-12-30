#!/bin/bash
# Thin launcher: lease resolution and SSH stay pod-side; the host reset logic
# lives in the KNI repo under ci/ (pinned ref, verified before use).
set -euo pipefail
umask 077
host_alias=${ASSISTED_QE_HOST:?No host lease}
[[ "$host_alias" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "Unsafe Boskos lease name: $host_alias" >&2; exit 1; }
host_file="/var/run/assisted-qe-host-mappings/$host_alias/$host_alias"
[[ -s "$host_file" ]] || { echo "Missing host mapping secret for $host_alias (expected at $host_file)" >&2; exit 1; }
host=$(cat "$host_file")
[[ "$host" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]+$ ]] || { echo "Malformed host mapping for $host_alias" >&2; exit 1; }
[[ "$QE_SSH_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "Unsafe SSH user" >&2; exit 1; }

ci_repo=${ASSISTED_QE_CI_REPO:-https://gitlab.cee.redhat.com/dasulin/kni-assisted-installer-auto.git}
ci_branch=${ASSISTED_QE_CI_BRANCH:-ci-playbooks}
ci_ref=${ASSISTED_QE_CI_REF:-5ed459d58b9a038396558e78edfbdb8e83603d0e}
[[ "$ci_ref" =~ ^[0-9a-f]{40}$ ]] || { echo "ASSISTED_QE_CI_REF must be a full SHA" >&2; exit 1; }

key=$(mktemp)
trap 'rm -f "$key"' EXIT
cp /var/run/assisted-qe/ssh-privatekey "$key"
chmod 600 "$key"
ssh_options=(-i "$key" -o BatchMode=yes -o IdentitiesOnly=yes
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null
    -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=6)
printf -v remote_cmd 'bash -s -- %q %q %q' "$ci_repo" "$ci_branch" "$ci_ref"
# shellcheck disable=SC2029
ssh "${ssh_options[@]}" "${QE_SSH_USER}@${host}" "$remote_cmd" <<'REMOTE'
set -euo pipefail
ci_repo=$1; ci_branch=$2; ci_ref=$3
command -v git >/dev/null || { echo 'cleanup: git is not installed on the host' >&2; exit 1; }
command -v ansible-playbook >/dev/null || { echo 'cleanup: ansible-playbook is not installed on the host' >&2; exit 1; }
ci_dir="$HOME/.qe-ci-tools"
rm -rf "$ci_dir"
git clone --quiet --depth 1 --branch "$ci_branch" "$ci_repo" "$ci_dir"
resolved=$(git -C "$ci_dir" rev-parse HEAD)
[[ "$resolved" == "$ci_ref" ]] || { echo "cleanup: ci tools ref mismatch: cloned $resolved, expected $ci_ref" >&2; exit 1; }
cd "$ci_dir"
ansible-playbook -i localhost, -c local ci/steps/cleanup/cleanup.yaml
REMOTE
