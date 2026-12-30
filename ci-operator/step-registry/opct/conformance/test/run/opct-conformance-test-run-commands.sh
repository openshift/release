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

if [ -n "${OPCT_DEV_EXTRA_CMD:-}" ]; then
    echo "Running OPCT with regular mode with custom image"
    ${OPCT_CLI} run --watch ${OPCT_DEV_EXTRA_CMD:-}
elif [ "${OPCT_RUN_MODE:-}" == "disconnected" ]; then
    echo "Running OPCT with disconnected mode"

    # Always dump the namespace on exit (not only on failure): sonobuoy
    # deletes the plugin pods before the post-step must-gather, so this is
    # the only place the tests-container logs are captured. The shared
    # dump_opct_namespace helper runs the bounded dump; the local trap
    # only removes the merged pull secret first.
    export OPCT_DUMP_ALWAYS=1
    trap 'rm -f "${SHARED_DIR}/opct-pull-secret"; dump_opct_namespace' EXIT TERM INT

    # Trust the bastion mirror registry's self-signed CA so preflight
    # image accessibility checks (oc image info) succeed. The step
    # container is unprivileged (non-root), so the CA cannot be installed
    # into /etc/pki; combine it with the system bundle and point Go tools
    # (oc, opct) at it via SSL_CERT_FILE instead. In-cluster consumers are
    # already covered by the mirror-images-trust-registry-ca step
    # (image.config additionalTrustedCA + nodes' trust bundle).
    if [[ -f "${SHARED_DIR}/additional_trust_bundle" ]]; then
      mkdir -p /tmp/pki
      cat /etc/pki/tls/certs/ca-bundle.crt "${SHARED_DIR}/additional_trust_bundle" > /tmp/pki/ca-bundle.crt
      export SSL_CERT_FILE=/tmp/pki/ca-bundle.crt
    fi

    # Authenticate against the bastion mirror registry with the merged
    # pull secret persisted by the opct-mirror-images step. Go registry
    # clients (oc image, opct) honor DOCKER_CONFIG.
    if [[ -f "${SHARED_DIR}/opct-pull-secret" ]]; then
      export DOCKER_CONFIG=/tmp/opct-docker
      mkdir -p "${DOCKER_CONFIG}"
      cp "${SHARED_DIR}/opct-pull-secret" "${DOCKER_CONFIG}/config.json"
    else
      echo "WARN: ${SHARED_DIR}/opct-pull-secret not found, preflight may fail to authenticate to the mirror registry"
    fi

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
        --validation-timeout=900 \
        --validation-retry-interval=30
elif [ "${OPCT_RUN_MODE:-}" == "upgrade" ]; then
    echo "Running OPCT with upgrade mode"
    ${OPCT_CLI} run \
        --watch \
        --mode=upgrade \
        --upgrade-to-image="${TARGET_RELEASE_IMAGE}" \
        --validation-timeout=900 \
        --validation-retry-interval=30
else
    echo "Running OPCT with regular mode"
    ${OPCT_CLI} run \
        --watch \
        --validation-timeout=900 \
        --validation-retry-interval=30
fi
