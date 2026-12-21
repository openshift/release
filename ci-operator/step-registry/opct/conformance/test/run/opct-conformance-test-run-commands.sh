#!/bin/bash

#
# Provision the OPCT conformance workflow, watiching the results.
#

set -o nounset
set -o errexit
set -o pipefail

# shellcheck source=/dev/null
source "${SHARED_DIR}/env"
extract_opct

trap 'dump_opct_namespace' EXIT TERM INT

# Disconnected runs (conformance or upgrade) reach the cluster API and
# the image registry only through the bastion. Shadow the shared
# dump_opct_namespace helper with a bounded version: an unbounded
# `oc adm inspect` can hang for hours after an early failure, and the
# dump always runs (not only on failure) because sonobuoy deletes the
# plugin pods before the post-step must-gather, so this is the only
# place the tests-container logs are captured. Also trust the bastion
# mirror registry's self-signed CA so preflight image accessibility
# checks (oc image info) succeed -- the step container is unprivileged
# (non-root), so the CA cannot be installed into /etc/pki; combine it
# with the system bundle and point Go tools (oc, opct) at it via
# SSL_CERT_FILE instead. In-cluster consumers are already covered by the
# mirror-images-trust-registry-ca step (image.config
# additionalTrustedCA + nodes' trust bundle). No-op on connected runs,
# where no bastion mirror exists.
opct_disconnected_env() {
    [[ -f "${SHARED_DIR}/mirror_registry_url" ]] || return 0

    dump_opct_namespace() {
      rc=$?
      rm -f "${SHARED_DIR}/opct-pull-secret" || true
      show_msg "Dumping namespace (bounded to 5m)"
      mkdir -p "${ARTIFACT_DIR}/opct-namespace-logs"
      timeout 300 oc adm inspect ns/opct --dest-dir=/tmp/opct-inspect || true
      tar cfz "${ARTIFACT_DIR}/oc-inspect-opct.tar.gz" /tmp/opct-inspect || true
      # Bound every API call so a stalled API server cannot pin the exit
      # trap until the step timeout: a request that times out leaves an
      # empty log file and the loop moves on.
      for p in $(timeout 60 oc get pods -n opct -o name 2>/dev/null); do
        for c in $(timeout 60 oc get -n opct "$p" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null); do
          timeout 60 oc logs -n opct "$p" -c "$c" --tail=2000 > "${ARTIFACT_DIR}/opct-namespace-logs/${p##*/}-${c}.log" 2>/dev/null || true
        done
      done
      show_msg "Done with code=$rc"
      exit $rc
    }
    trap dump_opct_namespace EXIT TERM INT

    # Authenticate against the bastion mirror registry with the merged
    # pull secret persisted by the opct-mirror-images step. Go registry
    # clients (oc image, opct) honor DOCKER_CONFIG.
    if [[ -f "${SHARED_DIR}/additional_trust_bundle" ]]; then
      mkdir -p /tmp/pki
      cat /etc/pki/tls/certs/ca-bundle.crt "${SHARED_DIR}/additional_trust_bundle" > /tmp/pki/ca-bundle.crt
      export SSL_CERT_FILE=/tmp/pki/ca-bundle.crt
    fi

    if [[ -f "${SHARED_DIR}/opct-pull-secret" ]]; then
      export DOCKER_CONFIG=/tmp/opct-docker
      mkdir -p "${DOCKER_CONFIG}"
      cp "${SHARED_DIR}/opct-pull-secret" "${DOCKER_CONFIG}/config.json"
    else
      echo "WARN: ${SHARED_DIR}/opct-pull-secret not found, preflight may fail to authenticate to the mirror registry"
    fi
}

if [ -n "${OPCT_DEV_EXTRA_CMD:-}" ]; then
    echo "Running OPCT with regular mode with custom image"
    ${OPCT_CLI} run --watch ${OPCT_DEV_EXTRA_CMD:-}
elif [ "${OPCT_RUN_MODE:-}" == "disconnected" ]; then
    echo "Running OPCT with disconnected mode"
    opct_disconnected_env

    # Use the repository the e2e test images are mirrored into
    # (<mirror>/e2e/tests by mirror-images-community-e2e-images):
    # openshift-tests rewrites test images to <from-repository>/<name>
    # and only that repository holds the e2e-* tags.
    MIRROR_REPO="${OPCT_MIRROR_REGISTRY}/e2e/tests"
    echo "  image-repository: ${MIRROR_REPO}"

    # openshift-tests extracts its external test binaries from the release
    # payload; the payload referenced by ClusterVersion points at quay.io,
    # unreachable from the disconnected cluster. Redirect the extraction
    # to the payload mirrored on the bastion registry by
    # mirror-images-by-oc-adm-in-bastion (same pullspec formula: digest
    # stripped, tagged with the release version - digest references are
    # unreliable across registries, see openshift/oc#1331).
    DESIRED_IMAGE=$(oc get clusterversion version -o jsonpath='{.status.desired.image}')
    DESIRED_VERSION=$(oc get clusterversion version -o jsonpath='{.status.desired.version}')
    PAYLOAD_REPO="${OPCT_MIRROR_REGISTRY}/${DESIRED_IMAGE#*/}"
    PAYLOAD_REPO="${PAYLOAD_REPO%:*}"
    PAYLOAD_REPO="${PAYLOAD_REPO%@sha256*}"
    EXTENSIONS_PAYLOAD_IMAGE="${PAYLOAD_REPO}:${DESIRED_VERSION}"
    echo "  extensions-payload-image: ${EXTENSIONS_PAYLOAD_IMAGE}"

    ${OPCT_CLI} run \
        --watch \
        --workflow=disconnected \
        --image-repository="${MIRROR_REPO}" \
        --extensions-payload-image="${EXTENSIONS_PAYLOAD_IMAGE}" \
        --plugins-image="${MIRROR_REPO}/plugin-openshift-tests:${OPCT_PLUGIN_SRC##*:}" \
        --validation-timeout=900 \
        --validation-retry-interval=30
elif [ "${OPCT_RUN_MODE:-}" == "upgrade" ]; then
    echo "Running OPCT with upgrade mode"
    opct_disconnected_env

    UPGRADE_FLAGS=(--mode=upgrade --upgrade-to-image="${TARGET_RELEASE_IMAGE}")
    if [[ -f "${SHARED_DIR}/mirror_registry_url" ]]; then
        # Disconnected upgrade: quay.io and the build-farm registry are
        # unreachable, so the OPCT tool images (sonobuoy, collector,
        # plugins) must come from the bastion mirror. TARGET_RELEASE_IMAGE
        # was already rewritten to the mirrored target payload by
        # opct-pre-setup.
        MIRROR_REPO="${OPCT_MIRROR_REGISTRY}/e2e/tests"
        echo "  image-repository: ${MIRROR_REPO}"
        UPGRADE_FLAGS+=(--image-repository="${MIRROR_REPO}")
        UPGRADE_FLAGS+=(--plugins-image="${MIRROR_REPO}/plugin-openshift-tests:${OPCT_PLUGIN_SRC##*:}")
    fi
    ${OPCT_CLI} run \
        --watch \
        "${UPGRADE_FLAGS[@]}" \
        --validation-timeout=900 \
        --validation-retry-interval=30
else
    echo "Running OPCT with regular mode"
    ${OPCT_CLI} run \
        --watch \
        --validation-timeout=900 \
        --validation-retry-interval=30
fi
