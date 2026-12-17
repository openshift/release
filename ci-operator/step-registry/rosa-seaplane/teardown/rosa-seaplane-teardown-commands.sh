#!/bin/bash

set -euo pipefail

WORK_DIR="$(mktemp -d)"

# Use the repo, branch and commit pinned by the provision step so all workflow
# steps run the same code (the PR's own code on a rosa-seaplane PR). Fall back
# to ROSA_REGIONAL_PLATFORM_REF of openshift-online/rosa-seaplane otherwise.
SOURCE_ENV="${SHARED_DIR}/rosa-seaplane-source.env"
if [[ -r "${SOURCE_ENV}" ]]; then
  # shellcheck source=/dev/null
  source "${SOURCE_ENV}"
  CLONE_REF="${PINNED_SHA}"
  echo "Using pinned ${REPOSITORY_URL}@${CLONE_REF} from provision step..."
else
  export REPOSITORY_URL="https://github.com/openshift-online/rosa-seaplane.git"
  export REPOSITORY_BRANCH="${ROSA_REGIONAL_PLATFORM_REF}"
  CLONE_REF="${ROSA_REGIONAL_PLATFORM_REF}"
  echo "No pinned commit found, cloning at ref ${CLONE_REF}..."
fi

# Fetch the commit itself rather than cloning the branch, so a force-push to
# the PR branch after provisioning doesn't lose it. If it can't be fetched,
# tear down with main anyway rather than leave the environment running.
git init -q "${WORK_DIR}/platform"
cd "${WORK_DIR}/platform"
if ! git fetch -q --depth 1 "${REPOSITORY_URL}" "${CLONE_REF}"; then
  echo "WARNING: could not fetch ${CLONE_REF} from ${REPOSITORY_URL}; tearing down with openshift-online/rosa-seaplane@main" >&2
  git fetch -q --depth 1 https://github.com/openshift-online/rosa-seaplane.git main
fi
git checkout -q FETCH_HEAD

if [[ "${ROSA_SEAPLANE_CONFIG:-}" == "MC_ONLY" ]]; then
  # HyperShift conformance env: remove leftover HostedClusters (guest infra, OIDC
  # provider, base-domain zone) before the destroy, and check for leftovers after
  # it, in one step. Synchronous, so "post" runs after the destroy.
  export HCP_CONFORMANCE_PULL_SECRET=/etc/ci-pull-credentials/.dockerconfigjson
  export HCP_CONFORMANCE_WORK_DIR="${WORK_DIR}/hcp-work"
  pre_rc=0
  ./ci/hypershift-conformance/teardown.sh pre || pre_rc=$?
  if [[ ${pre_rc} -ne 0 ]]; then
    echo "WARNING: HostedCluster cleanup failed (exit ${pre_rc}); continuing with the teardown." >&2
  fi

  echo "Starting ephemeral teardown (synchronous, --config MC_ONLY)..."
  uv run --no-cache ci/ephemeral-provider/main.py --teardown --config MC_ONLY

  post_rc=0
  ./ci/hypershift-conformance/teardown.sh post || post_rc=$?
  if [[ ${pre_rc} -ne 0 || ${post_rc} -ne 0 ]]; then
    echo "ERROR: infrastructure is destroyed but HostedCluster cleanup is incomplete (see above); the aws-nuke janitor removes leftovers." >&2
    exit 1
  fi
elif [[ "${ROSA_REGIONAL_TEARDOWN_FIRE_AND_FORGET:-true}" == "true" ]]; then
  echo "Starting ephemeral teardown (fire-and-forget)..."
  uv run --no-cache ci/ephemeral-provider/main.py --teardown-fire-and-forget${ROSA_SEAPLANE_CONFIG:+ --config ${ROSA_SEAPLANE_CONFIG}}
else
  echo "Starting ephemeral teardown (synchronous)..."
  uv run --no-cache ci/ephemeral-provider/main.py --teardown${ROSA_SEAPLANE_CONFIG:+ --config ${ROSA_SEAPLANE_CONFIG}}
fi
