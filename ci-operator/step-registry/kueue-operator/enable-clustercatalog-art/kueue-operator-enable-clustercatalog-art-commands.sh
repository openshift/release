#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# OLMv1 variant of kueue-operator-enable-catalogsource-art.
#
# ART FBC images are at quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc (public).
# The bundle/component images inside the FBC reference registry.redhat.io by digest, but
# nightly/pre-release digests are NOT yet published to registry.redhat.io — ART promotes
# them to registry.stage.redhat.io. So OLMv1 bundle unpack of a fresh FBC fails with
# "manifest unknown" when pulling registry.redhat.io/kueue/... directly.
#
# To fix this we mirror registry.redhat.io/kueue -> registry.stage.redhat.io/kueue with an
# ImageDigestMirrorSet and wait for the MachineConfigPool rollout. The namespace-level
# mirror covers kueue-rhel9-operator, kueue-rhel9 (operand), kueue-operator-bundle and
# kueue-must-gather-rhel9; GA RHEL dependencies (registry.redhat.io/rhel9/...) stay on
# production and are not mirrored.
#
# registry.stage.redhat.io pull credentials must already be present in the cluster global
# pull secret. Wire the shared `merge-stage-registry-credentials` step BEFORE this step in
# the ci-operator config; it merges the stage credentials (from the openshift-qe vault)
# and waits for its own MCP rollout.

IDMS_NAME="kueue-stage-registry"

# Create an ImageDigestMirrorSet redirecting registry.redhat.io/kueue digests to
# registry.stage.redhat.io/kueue, where ART publishes pre-release Kueue images. The
# default mirrorSourcePolicy (AllowContactingSource) lets pulls fall back to production
# for any digest already promoted there.
function create_idms () {
  cat <<EOF | oc apply -f -
apiVersion: config.openshift.io/v1
kind: ImageDigestMirrorSet
metadata:
  name: ${IDMS_NAME}
spec:
  imageDigestMirrors:
  - source: registry.redhat.io/kueue
    mirrors:
    - registry.stage.redhat.io/kueue
EOF
}

# Wait for the MachineConfigPool rollout triggered by the IDMS.
function wait_mcp_ready () {
    echo "Waiting for MachineConfigPool rollout after IDMS creation..."
    # Give MCO time to start the rollout before waiting for completion. A pool may still
    # report Updated=True from an earlier change, so the initial wait is best-effort.
    oc wait mcp --all --for=condition=Updating=True --timeout=5m || true
    oc wait mcp --all --for=condition=Updated=True --timeout="${MCP_WAIT_TIMEOUT:-20m}"
}

# Create a ClusterCatalog (OLMv1) pointing at the ART FBC index image.
function create_cluster_catalog () {
  cat <<EOF | oc apply -f -
apiVersion: olm.operatorframework.io/v1
kind: ClusterCatalog
metadata:
  name: ${KUEUE_OPERATOR_SOURCE}
spec:
  source:
    type: Image
    image:
      ref: ${MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE}
EOF
}

# Wait for the ClusterCatalog to report Serving=True.
function check_cluster_catalog_status () {
    local COUNTER=0
    local STATUS=""
    while [ $COUNTER -lt 600 ] # 10 min at most
    do
        COUNTER=$((COUNTER + 20))
        echo "waiting ${COUNTER}s"
        sleep 20
        STATUS=$(oc get clustercatalog "${KUEUE_OPERATOR_SOURCE}" -o jsonpath='{.status.conditions[?(@.type=="Serving")].status}' || true)
        if [[ "${STATUS}" == "True" ]]; then
            echo "ClusterCatalog ${KUEUE_OPERATOR_SOURCE} is Serving"
            return 0
        fi
    done
    echo "!!! ClusterCatalog ${KUEUE_OPERATOR_SOURCE} did not reach Serving=True"
    oc get clustercatalog "${KUEUE_OPERATOR_SOURCE}" -o yaml
    return 1
}


# Resolve the ART FBC catalog index image to a pinned digest.
# Precedence:
#   1. An explicit MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE is used verbatim, so a
#      specific ART build can be hard-pinned (ART FBCs are distinguished by digest).
#   2. Otherwise the ART floating tag on KUEUE_INDEX_IMAGE_REPO (naming convention
#      <group>__v<ocp_version>__<component_name>, e.g. kueue-1.5__v5.0__kueue-rhel9-operator)
#      is resolved to an immutable @sha256 digest, so each run tracks the newest FBC
#      build. The art-fbc repo has no ":latest" tag. The repo is public, so no auth is
#      needed for the resolve.
# The resolved reference is written to ${SHARED_DIR}/kueue_index_image for traceability,
# and the reference it was resolved from to ${SHARED_DIR}/kueue_index_image_requested.
function resolve_index_image () {
  if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE}" ]]; then
    echo "Using explicitly pinned index image: ${MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE}"
    echo "${MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE}" > "${SHARED_DIR}/kueue_index_image_requested"
  else
    local ref="${KUEUE_INDEX_IMAGE_REPO}:${KUEUE_INDEX_IMAGE_TAG}"
    echo "${ref}" > "${SHARED_DIR}/kueue_index_image_requested"
    echo "Resolving ART FBC catalog ${ref} to a digest..."
    local digest=""
    # The catalog repo is public, so no auth is needed for the resolve.
    digest=$(oc image info --show-multiarch "${ref}" -o json 2>/dev/null \
      | jq -r 'if type=="array" then .[0].listDigest else .digest end') || true
    if [[ -z "${digest}" || "${digest}" == "null" ]]; then
      echo "oc image info could not resolve ${ref}; trying skopeo..." >&2
      if command -v skopeo >/dev/null 2>&1; then
        digest=$(skopeo inspect --no-tags "docker://${ref}" 2>/dev/null | jq -r '.Digest // ""') || true
      fi
    fi
    if [[ -z "${digest}" || "${digest}" == "null" ]]; then
      echo "!!! Failed to resolve ${ref} to a digest" >&2
      return 1
    fi
    MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE="${KUEUE_INDEX_IMAGE_REPO}@${digest}"
    echo "Resolved ${ref} -> ${MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE}"
  fi
  echo "${MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE}" > "${SHARED_DIR}/kueue_index_image"

  # Record what this run tested (resolved digest + the reference it was
  # resolved from) directly in the job artifacts, mirroring the quay-gather
  # convention, so every run self-documents which ART build was under test.
  # Best-effort: never fails the step over bookkeeping.
  if [[ -d "${ARTIFACT_DIR:-}" ]]; then
    jq -n \
      --arg requested "$(<"${SHARED_DIR}/kueue_index_image_requested")" \
      --arg resolved "${MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE}" \
      '{requested: $requested, resolved: $resolved}' \
      > "${ARTIFACT_DIR}/tested-images.json" 2>/dev/null || true
  fi
}

# "redhat-operators" is the official catalog source for released builds
if [ "$KUEUE_OPERATOR_SOURCE" == "redhat-operators" ] || [ "$KUEUE_OPERATOR_SOURCE" == "openshift-redhat-operators" ]; then
  echo "Installing Kueue from released build"
  printf '{"source": "redhat-operators"}\n' > "${ARTIFACT_DIR:-/tmp}/tested-images.json" 2>/dev/null || true
else # Install Kueue operator with the ART pre-release FBC image via OLMv1 ClusterCatalog
  resolve_index_image
  echo "Installing Kueue from ART FBC image (OLMv1): ${MULTISTAGE_PARAM_OVERRIDE_KUEUE_INDEX_IMAGE}"
  create_idms
  wait_mcp_ready
  create_cluster_catalog
  check_cluster_catalog_status
fi
