#!/bin/bash
# rosa-seaplane-resolve-platform-sha — resolve a rosa-seaplane branch HEAD
# into SHARED_DIR/rosa-seaplane-sha (ROSAENG-75290).
#
# Standing environments (integration, stage) are not provisioned by the
# workflow, so rosa-seaplane-e2e-env* has no rosa-seaplane-source.env to
# read the provisioned commit from. This step resolves the branch HEAD so
# suite pins are read at that commit. An explicit
# ROSA_REGIONAL_PLATFORM_REF (full SHA) on the job wins over this step.

set -euo pipefail

if [[ -n "${ROSA_REGIONAL_PLATFORM_REF:-}" ]]; then
  echo "ROSA_REGIONAL_PLATFORM_REF is set; using it for pin resolution (no automatic branch-HEAD resolution)"
  exit 0
fi

REPO_URL="https://github.com/openshift-online/rosa-seaplane.git"
SHA="$(git ls-remote "${REPO_URL}" "refs/heads/${ROSA_SEAPLANE_GIT_REF}" | cut -f1)"

if [[ ! "${SHA}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "ERROR: could not resolve HEAD of ${ROSA_SEAPLANE_GIT_REF} in ${REPO_URL} (got '${SHA}')" >&2
  exit 1
fi

echo "${SHA}" > "${SHARED_DIR}/rosa-seaplane-sha"
echo "Resolved openshift-online/rosa-seaplane ${ROSA_SEAPLANE_GIT_REF} HEAD: ${SHA}"
