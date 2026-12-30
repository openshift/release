#!/bin/bash
# Thin launcher: release logic lives in the KNI repo (ci/steps/release/release.py); it stops
# the phase, archives a private snapshot, deletes the workspace and always
# removes credentials.
set -euo pipefail
[[ -s "${SHARED_DIR}/qe-workspace" ]] || exit 0
source "${SHARED_DIR}/qe-ssh.sh"
work=$(cat "${SHARED_DIR}/qe-workspace")
[[ "$work" =~ ^/var/tmp/assisted-qe/run\.[[:alnum:]]+$ ]] || { echo "Unsafe workspace path" >&2; exit 1; }
ci_dir=$(qe_ci_dir)
qe_ssh "[[ -d '$ci_dir/ci' ]]" || { echo 'ci tools checkout missing on the host; setup must run first' >&2; exit 1; }
printf -v remote_cmd 'python3 %q %q' "$ci_dir/ci/steps/release/release.py" "$work"
# shellcheck disable=SC2029
qe_ssh "$remote_cmd" || exit 1
