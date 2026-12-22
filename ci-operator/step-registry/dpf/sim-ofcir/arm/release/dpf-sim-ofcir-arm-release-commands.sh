#!/bin/bash
set -euo pipefail
export OFCIR_ARM_STATE="${SHARED_DIR}/dpf-ofcir-arm" OFCIR_ARM_FLAT_STATE=true
export OFCIR_ARM_OWNER="${JOB_NAME}/${BUILD_ID}-dpf-arm"
export OFCIR_TOKEN_FILE="${CLUSTER_PROFILE_DIR}/ofcir-auth-token"
if [[ -s ${CLUSTER_PROFILE_DIR}/ofcir-ca.crt ]]; then
  export OFCIR_CA_FILE="${CLUSTER_PROFILE_DIR}/ofcir-ca.crt"
fi
if [[ ! -e ${OFCIR_ARM_STATE}-requested ]]; then
  echo 'No separate OFCIR Arm allocation attempted.'
  exit 0
fi
bash "${SHARED_DIR}/dpf-ofcir-arm-lease.sh" release
