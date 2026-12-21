#!/bin/bash

# Mirror the OPCT images to the bastion mirror registry used by the
# disconnected installation, so the pods inside the disconnected cluster
# can pull them.

set -o nounset
set -o errexit
set -o pipefail

# shellcheck source=/dev/null
source "${SHARED_DIR}/env" || true

if [[ ! -f "${SHARED_DIR}/mirror_registry_url" ]]; then
  echo "ERROR: mirror_registry_url not found, cannot mirror OPCT images"
  exit 1
fi
MIRROR_REGISTRY_HOST=$(head -n1 "${SHARED_DIR}/mirror_registry_url")

# Build pull-secret with bastion mirror registry credentials merged in.
# The mirror-images-payload step creates new_pull_secret but deletes it
# after use, so we rebuild it from the vault credentials.
# The cli image has no jq, so use sed to inject the auth entry.
new_pull_secret=$(mktemp)
cp "${CLUSTER_PROFILE_DIR}/pull-secret" "${new_pull_secret}"
registry_cred=$(head -n 1 "/var/run/vault/mirror-registry/registry_creds" | base64 -w 0)
sed -i "s|\"auths\":{|\"auths\":{\"${MIRROR_REGISTRY_HOST}\":{\"auth\":\"${registry_cred}\"},|" "${new_pull_secret}"

# OPCT tool images are mirrored into the same repository the e2e test
# images already live in (<mirror>/e2e/tests, populated by
# mirror-images-community-e2e-images from
# quay.io/openshift/community-e2e-images). openshift-tests rewrites every
# test image to <from-repository>/<name>:<tag> when --image-repository is
# set, and those tags only exist in that repository - pointing OPCT
# anywhere else leaves the test pods in ImagePullBackOff and every
# affected test burns its multi-minute timeout.
# `opct run --image-repository` rewrites the sonobuoy pod image to
# <repo>/sonobuoy:<version>, not :latest. The :latest sonobuoy tag does
# not exist upstream and is skipped.
#
# The collector and must-gather tags must track the CLI: pkg/types.go pins
# all four tool images to the CLI's own version, and `--image-repository`
# rewrites each to <repo>/<name>:<that tag>. Hardcoding :latest here breaks
# the moment OPCT_CLI_IMAGE is a release tag - the CLI would request
# <mirror>/e2e/tests/plugin-artifacts-collector:v0.7.0-rc.1, which this step
# never pushed. Deriving the tag from OPCT_CLI_IMAGE keeps the set in sync
# and still resolves to :latest when the workflow default is in use.
OPCT_TOOLS_TAG="${OPCT_CLI_IMAGE##*:}"
OPCT_IMAGES=(
  "quay.io/opct/sonobuoy:v0.57.3"
  "quay.io/opct/plugin-artifacts-collector:${OPCT_TOOLS_TAG}"
  "quay.io/opct/must-gather-monitoring:${OPCT_TOOLS_TAG}"
)
for img in "${OPCT_IMAGES[@]}"; do
  target="${MIRROR_REGISTRY_HOST}/e2e/tests/${img##*/}"
  echo "Mirroring ${img} -> ${target}"
  # Required tool image: a missing mirror entry breaks every later pull,
  # so retry a bounded number of times and fail the step when exhausted
  # instead of continuing with an incomplete mirror.
  try=1
  until oc image mirror "${img}" "${target}" \
      --registry-config="${new_pull_secret}" \
      --insecure=true; do
    (( try += 1 ))
    if (( try > 3 )); then
      echo "ERROR: failed to mirror required tool image ${img} after 3 attempts"
      exit 1
    fi
    echo "WARN: attempt ${try} to mirror ${img}"
    sleep 30
  done
done

# Mirror the plugin image.
# Also mirror the :latest tag: `opct run --image-repository` rewrites the
# plugin image to <repo>/plugin-openshift-tests:latest (the
# --plugins-image flag value is currently clobbered by the rewrite), so
# both tags must exist in the mirror.
PLUGIN_SRC="${OPCT_PLUGIN_SRC}"
PLUGIN_TAG="${PLUGIN_SRC##*:}"
echo "Mirroring plugin ${PLUGIN_SRC} -> ${MIRROR_REGISTRY_HOST}/e2e/tests/plugin-openshift-tests:${PLUGIN_TAG}"
oc image mirror "${PLUGIN_SRC}" "${MIRROR_REGISTRY_HOST}/e2e/tests/plugin-openshift-tests:${PLUGIN_TAG}" \
  --registry-config="${new_pull_secret}" \
  --insecure=true
oc image mirror "${PLUGIN_SRC}" "${MIRROR_REGISTRY_HOST}/e2e/tests/plugin-openshift-tests:latest" \
  --registry-config="${new_pull_secret}" \
  --insecure=true

# Mirror the OPCT CLI image. The dedicated-e2e-controller deployment
# pulls <image-repository>/opct:<cli-version>, where <cli-version> is the
# version of the running CLI.
OPCT_SRC="${OPCT_CLI_IMAGE}"
OPCT_TAG="${OPCT_SRC##*:}"
echo "Mirroring OPCT ${OPCT_SRC} -> ${MIRROR_REGISTRY_HOST}/e2e/tests/opct:${OPCT_TAG}"
oc image mirror "${OPCT_SRC}" "${MIRROR_REGISTRY_HOST}/e2e/tests/opct:${OPCT_TAG}" \
  --registry-config="${new_pull_secret}" \
  --insecure=true

# Persist the merged pull secret (cluster pull-secret + mirror registry
# credentials) so the test steps can authenticate against the mirror
# registry for their preflight image accessibility checks. Removed by the
# run step after use.
cp "${new_pull_secret}" "${SHARED_DIR}/opct-pull-secret"

# Inject proxy-conf and mirror registry into the OPCT env script
cat >> "${SHARED_DIR}/env" <<'ENVEOF'

# Proxy configuration for disconnected environment
if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
  source "${SHARED_DIR}/proxy-conf.sh"
fi
ENVEOF
echo "export OPCT_MIRROR_REGISTRY=${MIRROR_REGISTRY_HOST}" >> "${SHARED_DIR}/env"
cp "${SHARED_DIR}/env" "${ARTIFACT_DIR}/env-disconnected"
