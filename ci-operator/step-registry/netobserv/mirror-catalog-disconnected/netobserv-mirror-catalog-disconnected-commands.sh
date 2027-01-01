#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "### Mirroring netobserv-operator to local registry for disconnected cluster"

# shellcheck source=/dev/null
source "${SHARED_DIR}/packet-conf.sh"
# shellcheck source=/dev/null
source "${SHARED_DIR}/ds-vars.conf"

SSHOPTS=(-o 'ConnectTimeout=5'
  -o 'StrictHostKeyChecking=no'
  -o 'UserKnownHostsFile=/dev/null'
  -o 'ServerAliveInterval=90'
  -o LogLevel=ERROR
  -i "${CLUSTER_PROFILE_DIR}/packet-ssh-key")

export KUBECONFIG="${SHARED_DIR}/kubeconfig"

OCP_VERSION=$(oc get clusterversion version -o jsonpath='{.status.desired.version}')
OCP_MAJOR_MINOR=$(echo "${OCP_VERSION}" | cut -d '.' -f1,2)
CATALOG_INDEX="registry.redhat.io/redhat/redhat-operator-index:v${OCP_MAJOR_MINOR}"
echo "OCP version: ${OCP_VERSION} (${OCP_MAJOR_MINOR}), catalog index: ${CATALOG_INDEX}"
echo "NOTE: If the catalog index tag v${OCP_MAJOR_MINOR} does not exist, oc-mirror will fail."

# --- Step 1: Merge registry.redhat.io credentials into provisioner pull secret ---

CI_AUTH_PATH="/var/run/secrets/ci-pull-credentials/.dockerconfigjson"
REDHAT_AUTH_ENTRY=$(jq -r '.auths."registry.redhat.io"' "${CI_AUTH_PATH}")
if [[ "$REDHAT_AUTH_ENTRY" == "null" ]]; then
    echo "ERROR: registry.redhat.io credentials not found in CI pull credentials"
    exit 1
fi

echo "Merging registry.redhat.io credentials into provisioner pull secret..."
echo "$REDHAT_AUTH_ENTRY" | jq '{ "auths": { "registry.redhat.io": . } }' > /tmp/redhat-auth-fragment.json
scp "${SSHOPTS[@]}" /tmp/redhat-auth-fragment.json "root@${IP}:/tmp/redhat-auth-fragment.json"

ssh "${SSHOPTS[@]}" "root@${IP}" bash -s -- "${DS_WORKING_DIR}" <<'MERGE_EOF'
set -euo pipefail
PULL_SECRET="$1/pull_secret.json"
jq -s '.[0] * .[1]' "${PULL_SECRET}" /tmp/redhat-auth-fragment.json > /tmp/pull_secret_merged.json
cp /tmp/pull_secret_merged.json "${PULL_SECRET}"
echo "registry.redhat.io credentials merged into ${PULL_SECRET}"
MERGE_EOF

# --- Step 2: Run oc-mirror on provisioner host ---

echo "Running oc-mirror on provisioner host to mirror netobserv-operator..."

ssh "${SSHOPTS[@]}" "root@${IP}" bash -s -- "${DS_REGISTRY}" "${DS_WORKING_DIR}" "${CATALOG_INDEX}" <<'MIRROR_EOF'
set -euo pipefail

LOCAL_REGISTRY="$1"
WORKING_DIR="$2"
CATALOG_INDEX="$3"
PULL_SECRET="${WORKING_DIR}/pull_secret.json"

if ! command -v oc-mirror &>/dev/null; then
    echo "Installing oc-mirror..."
    ARCH=$(uname -m)
    case "${ARCH}" in
        x86_64)  OC_MIRROR_ARCH="x86_64" ;;
        aarch64) OC_MIRROR_ARCH="aarch64" ;;
        *)       OC_MIRROR_ARCH="${ARCH}" ;;
    esac
    OC_MIRROR_URL="https://mirror.openshift.com/pub/openshift-v4/${OC_MIRROR_ARCH}/clients/ocp/latest-4.18/oc-mirror.tar.gz"
    echo "Downloading oc-mirror from ${OC_MIRROR_URL}"
    curl -sfL "${OC_MIRROR_URL}" | tar xz -C /usr/local/bin/
    chmod +x /usr/local/bin/oc-mirror
fi

echo "oc-mirror version: $(oc-mirror version 2>&1 || oc-mirror --version 2>&1 || echo 'unknown')"

rm -rf /tmp/netobserv-mirror-workspace
mkdir -p /tmp/netobserv-mirror-workspace

cat > /tmp/netobserv-imageset-config.yaml <<IEOF
kind: ImageSetConfiguration
apiVersion: mirror.openshift.io/v1alpha2
mirror:
  operators:
  - catalog: ${CATALOG_INDEX}
    packages:
    - name: netobserv-operator
IEOF

echo "ImageSetConfiguration:"
cat /tmp/netobserv-imageset-config.yaml

export XDG_RUNTIME_DIR=/tmp/netobserv-mirror-workspace
mkdir -p /root/.docker
cp "${PULL_SECRET}" /root/.docker/config.json
echo "Starting oc-mirror to ${LOCAL_REGISTRY}..."
cd /tmp/netobserv-mirror-workspace
oc-mirror --v1 \
    --config /tmp/netobserv-imageset-config.yaml \
    docker://${LOCAL_REGISTRY} \
    --dest-skip-tls \
    --source-skip-tls \
    --continue-on-error \
    --skip-missing 2>&1 | tee /tmp/oc-mirror-netobserv.log

echo "oc-mirror completed"

echo "Workspace contents:"
find /tmp/netobserv-mirror-workspace -type d 2>/dev/null | head -20
echo "Current directory contents:"
ls -la /tmp/netobserv-mirror-workspace/
RESULTS_DIR=$(find /tmp/netobserv-mirror-workspace -name "results-*" -type d 2>/dev/null | sort | tail -1)
if [[ -z "${RESULTS_DIR}" ]]; then
    RESULTS_DIR=$(find /tmp/netobserv-mirror-workspace -name "oc-mirror-workspace" -type d 2>/dev/null | sort | tail -1)
fi
if [[ -z "${RESULTS_DIR}" ]]; then
    echo "WARNING: No results-* directory found, checking for output manifests in workspace root..."
    ls -laR /tmp/netobserv-mirror-workspace/ || true
    exit 1
fi

echo "Results directory: ${RESULTS_DIR}"
ls -la "${RESULTS_DIR}/"
MIRROR_EOF

# --- Step 3: Copy generated manifests back and apply from test pod ---

echo "Copying oc-mirror results from provisioner..."
REMOTE_RESULTS_DIR=$(ssh "${SSHOPTS[@]}" "root@${IP}" 'find /tmp/netobserv-mirror-workspace -name "results-*" -type d 2>/dev/null | sort | tail -1')
if [[ -z "${REMOTE_RESULTS_DIR}" ]]; then
    echo "No results-* dir, looking for oc-mirror-workspace output..."
    REMOTE_RESULTS_DIR=$(ssh "${SSHOPTS[@]}" "root@${IP}" 'find /tmp/netobserv-mirror-workspace -type d -name "oc-mirror-workspace" 2>/dev/null | sort | tail -1')
fi
if [[ -z "${REMOTE_RESULTS_DIR}" ]]; then
    echo "ERROR: No results directory found on provisioner"
    exit 1
fi
mkdir -p /tmp/mirror-results
ssh "${SSHOPTS[@]}" "root@${IP}" "tar -cf - -C '${REMOTE_RESULTS_DIR}' ." | tar -xf - -C /tmp/mirror-results/

echo "Mirror results contents:"
ls -la /tmp/mirror-results/

# Save artifacts for debugging
cp -r /tmp/mirror-results/* "${ARTIFACT_DIR}/" 2>/dev/null || true
ssh "${SSHOPTS[@]}" "root@${IP}" "cat /tmp/oc-mirror-netobserv.log" > "${ARTIFACT_DIR}/oc-mirror.log" 2>/dev/null || true

# Apply IDMS or ICSP (triggers MCP rollout)
MIRROR_CONFIG_FILE=""
MIRROR_CONFIG_FILE=$(find /tmp/mirror-results -type f -name "*imageDigestMirrorSet*" 2>/dev/null | head -1)
if [[ -z "${MIRROR_CONFIG_FILE}" ]]; then
    MIRROR_CONFIG_FILE=$(find /tmp/mirror-results -type f -name "*imageContentSourcePolicy*" 2>/dev/null | head -1)
fi

if [[ -n "${MIRROR_CONFIG_FILE}" ]]; then
    echo "Applying mirror config from ${MIRROR_CONFIG_FILE}:"
    cat "${MIRROR_CONFIG_FILE}"
    oc apply -f "${MIRROR_CONFIG_FILE}"

    echo "Waiting for MCP rollout..."
    oc wait mcp --all --for=condition=Updating=True --timeout=5m || true
    oc wait mcp --all --for=condition=Updated=true --timeout=20m
else
    echo "WARNING: No IDMS or ICSP manifest found from oc-mirror output"
    echo "Available files:"
    find /tmp/mirror-results -type f
fi

# Apply CatalogSource and capture its name
CATALOG_FILE=$(find /tmp/mirror-results -type f -name "*catalogSource*" 2>/dev/null | head -1)
CS_NAME="redhat-operators"
if [[ -n "${CATALOG_FILE}" ]]; then
    ORIG_NAME=$(grep -m1 '^\s*name:' "${CATALOG_FILE}" | awk '{print $2}')
    echo "Renaming CatalogSource from '${ORIG_NAME}' to '${CS_NAME}' and applying:"
    sed -i "s/name: ${ORIG_NAME}/name: ${CS_NAME}/" "${CATALOG_FILE}"
    cat "${CATALOG_FILE}"
    oc apply -f "${CATALOG_FILE}"
else
    echo "WARNING: No CatalogSource manifest found, creating manually"
    cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${CS_NAME}
  namespace: openshift-marketplace
spec:
  displayName: Red Hat Operators (Mirrored)
  publisher: Red Hat
  sourceType: grpc
  image: ${DS_REGISTRY}/redhat/redhat-operator-index:v${OCP_MAJOR_MINOR}
  updateStrategy:
    registryPoll:
      interval: 45m
EOF
fi

echo "Verifying CatalogSource '${CS_NAME}' is READY..."
TIMEOUT=600
INTERVAL=10
ELAPSED=0

while [ $ELAPSED -lt $TIMEOUT ]; do
    CATALOG_STATE=$(oc get catalogsource "${CS_NAME}" -n openshift-marketplace -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)

    if [[ "$CATALOG_STATE" == "READY" ]]; then
        echo "CatalogSource '${CS_NAME}' is READY"
        break
    fi

    echo "CatalogSource state: ${CATALOG_STATE:-pending} (${ELAPSED}s/${TIMEOUT}s)"
    sleep $INTERVAL
    ELAPSED=$((ELAPSED + INTERVAL))
done

if [ $ELAPSED -ge $TIMEOUT ]; then
    echo "ERROR: CatalogSource '${CS_NAME}' did not become READY within ${TIMEOUT} seconds"
    oc get catalogsource -n openshift-marketplace -o yaml
    exit 1
fi

echo "netobserv-operator catalog mirror complete"
