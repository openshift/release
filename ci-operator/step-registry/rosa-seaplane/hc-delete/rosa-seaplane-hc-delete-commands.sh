#!/bin/bash

set -euo pipefail

# Use the repo and commit pinned by rosa-seaplane-provision, so every step runs
# the same code (the PR's own code on a rosa-seaplane PR).
WORK_DIR="$(mktemp -d)"
SOURCE_ENV="${SHARED_DIR}/rosa-seaplane-source.env"
if [[ -r "${SOURCE_ENV}" ]]; then
  # shellcheck source=/dev/null
  source "${SOURCE_ENV}"
  CLONE_REF="${PINNED_SHA}"
else
  REPOSITORY_URL="https://github.com/openshift-online/rosa-seaplane.git"
  CLONE_REF="${ROSA_REGIONAL_PLATFORM_REF}"
fi
echo "Using ${REPOSITORY_URL}@${CLONE_REF}"
git init -q "${WORK_DIR}/platform"
cd "${WORK_DIR}/platform"
git fetch -q --depth 1 "${REPOSITORY_URL}" "${CLONE_REF}"
git checkout -q FETCH_HEAD

# Scripts read the env prefix from ${SHARED_DIR}/eph-prefix (written by provision)
# and write the MC/guest kubeconfigs and cluster-name to ${SHARED_DIR}. Large
# files (extracted CLIs) stay out of SHARED_DIR.
export HCP_CONFORMANCE_PULL_SECRET=/etc/ci-pull-credentials/.dockerconfigjson
export HCP_CONFORMANCE_WORK_DIR="${WORK_DIR}/hcp-work"

# HostedCluster, guest infra and IAM, OIDC provider, base-domain zone and its
# delegation. rosa-seaplane-teardown sweeps anything left if this fails.
./ci/hypershift-conformance/hc.sh delete
