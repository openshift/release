#!/bin/bash
set -euo pipefail
source "${SHARED_DIR}/qe-ssh.sh"
qe_check_pin
[[ "$QE_TEST_TIMEOUT_SECONDS" =~ ^[1-9][0-9]*$ ]]
qe_ssh "cd '$ci_dir' && flock -n '$work/workload.lock' python3 -m ci.test.api '$work' --timeout-seconds '$QE_TEST_TIMEOUT_SECONDS'"
