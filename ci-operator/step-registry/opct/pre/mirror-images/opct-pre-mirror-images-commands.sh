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

# OPCT images are mirrored into the same repository the e2e test images
# already live in (<mirror>/e2e/tests, populated by
# mirror-images-community-e2e-images from
# quay.io/openshift/community-e2e-images). openshift-tests rewrites every
# test image to <from-repository>/<name>:<tag> when --image-repository is
# set, and those tags only exist in that repository - pointing OPCT
# anywhere else leaves the test pods in ImagePullBackOff and every
# affected test burns its multi-minute timeout.
#
# The list of images comes from the CLI itself: `opct get images
# --to-repository` prints one "source destination" pair per line, so the
# mirror always matches what the pinned CLI version will pull, regardless
# of the tags it pins. Until v0.7.0-rc.2 (OPCT-520) the command does not
# list the dedicated controller image, which is mirrored explicitly below.
opct_bin_dir=$(mktemp -d)
(cd "${opct_bin_dir}" && oc image extract "${OPCT_CLI_IMAGE}" --registry-config="${new_pull_secret}" \
    --file=/usr/bin/opct)
OPCT_CLI="${opct_bin_dir}/opct"
chmod u+x "${OPCT_CLI}"

# The CLI initializes a file logger (opct.log) in the current directory,
# which is not writable in the step pod: run it from its own temporary
# directory so the log lines cannot leak into the parsed output.
echo "Images declared by ${OPCT_CLI_IMAGE}:"
(cd "${opct_bin_dir}" && "${OPCT_CLI}" get images --to-repository "${MIRROR_REGISTRY_HOST}/e2e/tests")

while read -r src dst; do
  [[ -n "${src}" && -n "${dst}" ]] || continue
  # only pullspec pairs: a source repository always contains a slash,
  # guarding the loop against any CLI output that is not an image list
  [[ "${src}" == */* ]] || continue
  echo "Mirroring ${src} -> ${dst}"
  # Required image: a missing mirror entry breaks every later pull, so
  # retry a bounded number of times and fail the step when exhausted
  # instead of continuing with an incomplete mirror.
  try=1
  until oc image mirror "${src}" "${dst}" \
      --registry-config="${new_pull_secret}" \
      --insecure=true; do
    (( try += 1 ))
    if (( try > 3 )); then
      echo "ERROR: failed to mirror required image ${src} after 3 attempts"
      exit 1
    fi
    echo "WARN: attempt ${try} to mirror ${src}"
    sleep 30
  done
done < <(cd "${opct_bin_dir}" && "${OPCT_CLI}" get images --to-repository "${MIRROR_REGISTRY_HOST}/e2e/tests")

# Mirror the OPCT CLI image for the dedicated-e2e-controller deployment:
# `opct run --image-repository` resolves the controller to
# <image-repository>/opct:<cli-version>. The controller image is not part
# of the `opct get images` output until v0.7.0-rc.2 (OPCT-520).
OPCT_TAG="${OPCT_CLI_IMAGE##*:}"
echo "Mirroring OPCT ${OPCT_CLI_IMAGE} -> ${MIRROR_REGISTRY_HOST}/e2e/tests/opct:${OPCT_TAG}"
try=1
until oc image mirror "${OPCT_CLI_IMAGE}" "${MIRROR_REGISTRY_HOST}/e2e/tests/opct:${OPCT_TAG}" \
    --registry-config="${new_pull_secret}" \
    --insecure=true; do
  (( try += 1 ))
  if (( try > 3 )); then
    echo "ERROR: failed to mirror the controller image after 3 attempts"
    exit 1
  fi
  echo "WARN: attempt ${try} to mirror the controller image"
  sleep 30
done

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
