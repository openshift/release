#!/bin/bash
set -euo pipefail
source "${SHARED_DIR}/qe-ssh.sh"
qe_check_pin
for credential in ocm-offline-token stage-sso-username stage-sso-password ui-lab-config; do
    qe_put_secret "$credential" "/var/run/assisted-qe-vault/$credential/$credential"
done
qe_ssh "cd '$ci_dir' && flock -n '$work/workload.lock' python3 -m ci.test.ui '$work'"
