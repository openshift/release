#!/bin/bash

set -euo pipefail

env_file="${SHARED_DIR}/cluster-debug-tools.env"

# Keep any settings written by earlier steps; make sure the appended export
# starts on its own line. The file is sourced, so the last assignment wins.
if [[ -s "${env_file}" && -n "$(tail -c 1 "${env_file}")" ]]; then
  printf '\n' >>"${env_file}"
fi
printf 'export TEST_GATEWAY_API_UNMANAGED_UPGRADE=true\n' >>"${env_file}"

echo "Set TEST_GATEWAY_API_UNMANAGED_UPGRADE=true for openshift-e2e-test in SHARED_DIR/cluster-debug-tools.env"
