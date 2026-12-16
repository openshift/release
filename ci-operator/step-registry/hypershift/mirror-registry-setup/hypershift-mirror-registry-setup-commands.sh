#!/bin/bash

set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/management_cluster_kubeconfig"

args=(
  --ca-cert-file="${SHARED_DIR}/mirror-registry-ho-ca.crt"
  --ca-key-file="${SHARED_DIR}/mirror-registry-ho-ca.key"
  --pull-secret-file=/etc/ci-pull-credentials/.dockerconfigjson
  --release-image="${RELEASE_IMAGE_LATEST}"
  --storage-size="${HYPERSHIFT_MIRROR_REGISTRY_STORAGE_SIZE}"
  --overrides-file="${SHARED_DIR}/hypershift_operator_registry_overrides"
  --env-file="${SHARED_DIR}/registry-overrides.env"
)

# Upgrade tests start the hosted cluster on the previous release
# (OCP_IMAGE_N1 from hypershift-resolve-nodepool-releases), so the mirror needs
# that payload too. The fixture takes payloads by digest; the release
# controller gives a tag.
if [[ "${HYPERSHIFT_MIRROR_PREVIOUS_RELEASE}" == "true" ]]; then
  if [[ ! -f "${SHARED_DIR}/nodepool_release_images" ]]; then
    echo "SHARED_DIR/nodepool_release_images is missing: hypershift-resolve-nodepool-releases must run first" >&2
    exit 1
  fi
  # shellcheck disable=SC1091
  source "${SHARED_DIR}/nodepool_release_images"
  previous="${OCP_IMAGE_N1:-}"
  if [[ -z "${previous}" ]]; then
    echo "OCP_IMAGE_N1 is not set: set NODEPOOL_N1_VERSION in the job" >&2
    exit 1
  fi
  digest="$(oc adm release info -a /etc/ci-pull-credentials/.dockerconfigjson "${previous}" -o jsonpath='{.digest}')"
  repository="${previous%@*}"
  if [[ "${repository##*/}" == *:* ]]; then
    repository="${repository%:*}"
  fi
  previous_by_digest="${repository}@${digest}"
  if [[ "${previous_by_digest}" == "${RELEASE_IMAGE_LATEST}" ]]; then
    echo "The previous release ${previous} is the tested release: nothing to upgrade from" >&2
    exit 1
  fi
  echo "Mirroring the previous release ${previous} as ${previous_by_digest}"
  args+=(
    --release-image="${previous_by_digest}"
    --release-mirror-repository="${HYPERSHIFT_MIRROR_RELEASE_REPOSITORY}"
  )
fi

/hypershift/bin/test-setup mirror-registry "${args[@]}"

echo "Registry overrides:"
cat "${SHARED_DIR}/hypershift_operator_registry_overrides"
