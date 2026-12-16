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

/hypershift/bin/test-setup mirror-registry "${args[@]}"

echo "Registry overrides:"
cat "${SHARED_DIR}/hypershift_operator_registry_overrides"
