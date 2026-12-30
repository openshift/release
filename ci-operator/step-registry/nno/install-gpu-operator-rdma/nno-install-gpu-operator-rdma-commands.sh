#!/bin/bash
set -euo pipefail

if [[ -f "${SHARED_DIR}/skip-work-steps" ||
      ( "${NNO_USE_PREPARED_OFED:-false}" == "true" && -f "${SHARED_DIR}/skip-nno-precompiled" ) ]]; then
  echo "Skipping GPU setup: skip marker is present."
  exit 0
fi
if [[ -n "${NVIDIA_CI_REHEARSAL_COMMIT:-}" ]]; then
  pr_checkout="$(mktemp -d)"
  git -C "${pr_checkout}" init --quiet
  git -C "${pr_checkout}" fetch --depth=1 https://github.com/rh-ecosystem-edge/nvidia-ci.git refs/pull/881/head
  git -C "${pr_checkout}" checkout --quiet --detach "${NVIDIA_CI_REHEARSAL_COMMIT}"
  cd "${pr_checkout}"
  printf 'Rehearsing nvidia-ci #881 at %s\n' "$(git rev-parse HEAD)"
fi
export TEST_FEATURES=nvidiagpu
export TEST_LABELS=nvidia-ci,gpu
export TEST_VERBOSE=true
export NVIDIAGPU_CLEANUP=false
export NVIDIAGPU_DEPLOY_FROM_BUNDLE=false
export NVIDIAGPU_GPU_CLUSTER_POLICY_PATCH='[{"op": "add", "path": "/spec/driver/rdma", "value": {"enabled": true} }]'
make run-tests
