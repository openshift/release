#!/bin/bash
set -euo pipefail
[[ -s "${SHARED_DIR}/qe-workspace" ]] || exit 0
source "${SHARED_DIR}/qe-ssh.sh"
stop_rc=0
qe_stop || stop_rc=$?
work=$(cat "${SHARED_DIR}/qe-workspace")
[[ "$work" =~ ^/var/tmp/assisted-qe/run\.[[:alnum:]]+$ ]]
printf -v command 'bash -s -- %q %q' "$work" "$stop_rc"
qe_ssh "$command" <<'REMOTE' || exit 1
set -euo pipefail
work=$1
stop_rc=$2
# Credentials are removed on every exit path. The worktree is deleted only
# after a confirmed stop and a successful archive; otherwise it is kept as
# the only remaining copy for forensics.
trap 'rm -rf -- "$work/secrets"; rm -f -- "$work/job.env"' EXIT
if [[ "$stop_rc" != 0 ]]; then
    echo 'Stop could not be confirmed; keeping the workspace and skipping archival.' >&2
    exit 1
fi
snapshot="$work/snapshot"
mkdir -p "$snapshot"
for directory in logs results; do
    [[ ! -d "$work/$directory" ]] || { mkdir -p "$snapshot/$directory"; cp -a "$work/$directory/." "$snapshot/$directory/"; }
done
infra="$work/assisted-test-infra/assisted_test_infra_logs"
if [[ -d "$infra" ]]; then
    mkdir -p "$snapshot/assisted-test-infra"
    cp -a "$infra" "$snapshot/assisted-test-infra/"
fi
archive="$HOME/prow-assisted-qe/artifacts/${work##*/}"
mkdir -p "$archive"
sudo -n cp -r "$snapshot/." "$archive/"
sudo -n chown -R "$(id -un):$(id -gn)" "$archive"
rm -rf -- "$work"
REMOTE
exit 0
