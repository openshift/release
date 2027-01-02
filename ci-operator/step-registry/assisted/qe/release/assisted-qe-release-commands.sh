#!/bin/bash
set -euo pipefail
[[ -s "${SHARED_DIR}/qe-workspace" && -s "${SHARED_DIR}/qe-ssh.sh" ]] || exit 0
source "${SHARED_DIR}/qe-ssh.sh"
# Setup transfers credentials only after the checkout has been verified.
if qe_check_pin; then
    qe_ssh "cd '$ci_dir' && python3 -m ci.release.release '$work'"
else
    echo "Run checkout could not be verified for release" >&2
    exit 1
fi
