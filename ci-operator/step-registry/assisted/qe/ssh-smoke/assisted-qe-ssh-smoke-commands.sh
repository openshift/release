#!/bin/bash
set -euo pipefail
source "${SHARED_DIR}/qe-ssh.sh"

qe_remote ssh-smoke "$QE_SSH_SMOKE_TIMEOUT" <<'REMOTE'
sudo -n true
[[ -d "$WORKSPACE" && -w "$WORKSPACE" ]]
printf 'ssh-smoke=passed\n' > "$WORKSPACE/results/ssh-smoke-status.txt"
REMOTE

echo "SSH smoke passed for ${ASSISTED_QE_HOST}; SSH login and noninteractive sudo succeeded."
