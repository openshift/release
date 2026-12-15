#!/bin/bash

set -x

# Agent hosted cluster configs
CLUSTERS_NAMESPACE="local-cluster"
HOSTED_CLUSTER_NAME="$(printf $PROW_JOB_ID|sha256sum|cut -c-20)"
export HOSTED_CLUSTER_NAME
export HOSTED_CONTROL_PLANE_NAMESPACE="${CLUSTERS_NAMESPACE}-${HOSTED_CLUSTER_NAME}"

# MCE agentserviceconfig configs
DB_VOLUME_SIZE="10Gi"
FS_VOLUME_SIZE="10Gi"

# Installing required tools
echo "$(date) Installing required tools"
mkdir /tmp/bin
curl -L https://github.com/stedolan/jq/releases/download/jq-1.6/jq-linux64 -o /tmp/bin/jq && chmod +x /tmp/bin/jq
curl -L https://github.com/mikefarah/yq/releases/download/v4.31.2/yq_linux_amd64 -o /tmp/bin/yq && chmod +x /tmp/bin/yq
export PATH=$PATH:/tmp/bin

HYPERSHIFT_CLI_NAME=hcp
# Installing hypershift cli
echo "$(date) Installing hypershift cli"
mkdir /tmp/${HYPERSHIFT_CLI_NAME}_cli
downURL=$(oc get ConsoleCLIDownload ${HYPERSHIFT_CLI_NAME}-cli-download -o json | jq -r '.spec.links[] | select(.text | test("Linux for x86_64")).href')
curl -k --output /tmp/${HYPERSHIFT_CLI_NAME}.tar.gz ${downURL}
tar -xvf /tmp/${HYPERSHIFT_CLI_NAME}.tar.gz -C /tmp/${HYPERSHIFT_CLI_NAME}_cli
chmod +x /tmp/${HYPERSHIFT_CLI_NAME}_cli/${HYPERSHIFT_CLI_NAME}
export PATH=$PATH:/tmp/${HYPERSHIFT_CLI_NAME}_cli

# Fetching Domain from Vault
if [[ -z "${HYPERSHIFT_BASE_DOMAIN}" ]]; then
		HYPERSHIFT_BASE_DOMAIN=$(jq -r '.hypershiftBaseDomain' "${AGENT_POWER_CREDENTIALS}/ibmcloud-resources.json")
fi

# Applying mirror config
echo "$(date) Applying mirror config"
cat <<EOF | oc apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: mirror-config
  namespace: multicluster-engine
  labels:
    app: assisted-service
data:
  registries.conf: |
    unqualified-search-registries = ["registry.access.redhat.com", "docker.io"]

    [[registry]]
      location = "registry.stage.redhat.io"
      insecure = false
      blocked = false
      mirror-by-digest-only = true
      prefix = ""

      [[registry.mirror]]
        location = "brew.registry.redhat.io"
        insecure = false

    [[registry]]
      location = "registry.redhat.io"
      insecure = false
      blocked = false
      mirror-by-digest-only = true
      prefix = ""

      [[registry.mirror]]
        location = "brew.registry.redhat.io"
        insecure = false

    [[registry]]
      location = "registry.redhat.io/multicluster-engine"
      insecure = false
      blocked = false
      mirror-by-digest-only = true
      prefix = ""

      [[registry.mirror]]
        location = "quay.io:443/acm-d"
        insecure = false

      [[registry.mirror]]
        location = "brew.registry.redhat.io/multicluster-engine"
        insecure = false
EOF


# Creating AgentServiceConfig
if [ -z "${OCP_IMAGE_MULTI:-}" ]; then
  echo "OCP_IMAGE_MULTI is required" >&2
  exit 1
fi
if ! RELEASE_INFO=$(oc adm release info "${OCP_IMAGE_MULTI}" --output=json); then
  echo "Failed to inspect release image ${OCP_IMAGE_MULTI}" >&2
  exit 1
fi
if ! RELEASE_VERSION=$(echo "${RELEASE_INFO}" | jq -er '.metadata.version // empty'); then
  echo "Release image ${OCP_IMAGE_MULTI} has no metadata.version" >&2
  exit 1
fi
if [ -z "${RELEASE_VERSION}" ]; then
  echo "Release image ${OCP_IMAGE_MULTI} has no metadata.version" >&2
  exit 1
fi
CLUSTER_VERSION=$(echo "${RELEASE_VERSION}" | cut -d '.' -f 1,2)

if ! MACHINE_OS_IMAGE=$(oc adm release info \
  --image-for=machine-os-images \
  --filter-by-os=linux/amd64 \
  "${OCP_IMAGE_MULTI}"); then
  echo "Failed to resolve machine-os-images from ${OCP_IMAGE_MULTI}" >&2
  exit 1
fi
if [ -z "${MACHINE_OS_IMAGE}" ]; then
  echo "Release image ${OCP_IMAGE_MULTI} does not contain machine-os-images" >&2
  exit 1
fi

if ! COREOS_STREAM_DIR=$(mktemp -d "${TMPDIR:-/tmp}/coreos-stream.XXXXXX"); then
  echo "Failed to create a temporary directory for coreos-stream.json" >&2
  exit 1
fi
COREOS_STREAM_JSON="${COREOS_STREAM_DIR}/coreos-stream.json"
if ! oc image extract "${MACHINE_OS_IMAGE}" \
  --path="/coreos/coreos-stream.json:${COREOS_STREAM_DIR}" \
  --registry-config=/etc/ci-pull-credentials/.dockerconfigjson \
  --filter-by-os=linux/amd64 \
  --confirm; then
  echo "Failed to extract /coreos/coreos-stream.json from ${MACHINE_OS_IMAGE}" >&2
  exit 1
fi
if [ ! -s "${COREOS_STREAM_JSON}" ]; then
  echo "${MACHINE_OS_IMAGE} does not contain /coreos/coreos-stream.json" >&2
  exit 1
fi
if ! OS_IMAGE_VERSION=$(jq -er '.architectures.ppc64le.artifacts.metal.release // empty' "${COREOS_STREAM_JSON}"); then
  echo "No RHCOS metal release found for ppc64le in ${MACHINE_OS_IMAGE}" >&2
  exit 1
fi
if [ -z "${OS_IMAGE_VERSION}" ]; then
  echo "No RHCOS metal release found for ppc64le in ${MACHINE_OS_IMAGE}" >&2
  exit 1
fi
if ! OS_IMAGE_URL=$(jq -er '.architectures.ppc64le.artifacts.metal.formats.iso.disk.location // empty' "${COREOS_STREAM_JSON}"); then
  echo "No RHCOS metal ISO URL found for ppc64le in ${MACHINE_OS_IMAGE}" >&2
  exit 1
fi
if [ -z "${OS_IMAGE_URL}" ]; then
  echo "No RHCOS metal ISO URL found for ppc64le in ${MACHINE_OS_IMAGE}" >&2
  exit 1
fi
echo "$(date) Creating AgentServiceConfig"
cat <<EOF | oc create -f -
apiVersion: agent-install.openshift.io/v1beta1
kind: AgentServiceConfig
metadata:
  annotations:
    # TODO: Remove after OCPBUGS-55106 is fixed
    # OCPBUGS-55106 workaround
    unsupported.agent-install.openshift.io/assisted-service-allow-unrestricted-image-pulls: 'true'
  name: agent
spec:
  databaseStorage:
    accessModes:
    - ReadWriteOnce
    resources:
      requests:
        storage: ${DB_VOLUME_SIZE}
  filesystemStorage:
    accessModes:
    - ReadWriteOnce
    resources:
      requests:
        storage: ${FS_VOLUME_SIZE}
  mirrorRegistryRef:
    name: mirror-config
  osImages:
    - openshiftVersion: "${CLUSTER_VERSION}"
      version: "${OS_IMAGE_VERSION}"
      url: "${OS_IMAGE_URL}"
      cpuArchitecture: ppc64le
EOF

oc wait --timeout=5m --for=condition=DeploymentsHealthy agentserviceconfig agent
echo "$(date) AgentServiceConfig ready"

set +x
# Setting up pull secret with brew token
oc extract secret/pull-secret -n openshift-config --to=/tmp --confirm
brewToken="${AGENT_POWER_CREDENTIALS}/brew-token"
cat /tmp/.dockerconfigjson | jq --arg brew_token "$(cat ${brewToken})" '.auths += {"brew.registry.redhat.io": {"auth": $brew_token}}' > /tmp/pull-secret
PULL_SECRET=/tmp/pull-secret
set -x

# Creating agent hosted cluster manifests
echo "$(date) Creating agent hosted cluster manifests"
oc create ns ${HOSTED_CONTROL_PLANE_NAMESPACE}
mkdir /tmp/hc-manifests

# The hosted cluster is auto-imported into the hub, which deploys the klusterlet addons
# (cluster-proxy, managed-serviceaccount, klusterlet-addon-workmgr) on it. Their images are
# pre-release digests under registry.redhat.io/multicluster-engine and rhacm2 that only exist in
# the quay.io:443/acm-d (or brew) mirrors, otherwise they end up in ImagePullBackOff.
# Always add these mirrors to the hosted cluster's image content sources, on top of the
# management cluster's ICSP. The pull secret above carries the quay.io:443 and brew credentials.
ICSP_COMMAND=""
if [[ $ENABLE_ICSP == "true" ]]; then
  HC_ICSP_FILE="${SHARED_DIR}/hc_icsp.yaml"
  if [[ -s "${SHARED_DIR}/mgmt_icsp.yaml" ]]; then
    cp "${SHARED_DIR}/mgmt_icsp.yaml" "${HC_ICSP_FILE}"
  else
    : > "${HC_ICSP_FILE}"
  fi
  echo >> "${HC_ICSP_FILE}"
  cat >> "${HC_ICSP_FILE}" <<EOF
- mirrors:
  - quay.io:443/acm-d
  - brew.registry.redhat.io/multicluster-engine
  source: registry.redhat.io/multicluster-engine
- mirrors:
  - quay.io:443/acm-d
  source: registry.redhat.io/rhacm2
EOF
  if ! jq -e '.auths["quay.io:443"]' "${PULL_SECRET}" > /dev/null; then
    echo "WARNING: pull secret has no quay.io:443 credentials; mirrored addon images may fail to pull"
  fi
  ICSP_COMMAND="--image-content-sources ${HC_ICSP_FILE}"
fi

SSH_PUB_KEY_FILE="${AGENT_POWER_CREDENTIALS}/ssh-publickey"

# Set RENDER_COMMAND based on MCE_VERSION
# >= 2.7: "--render-sensitive --render", else: "--render"
if [[ "$(printf '%s\n' "2.7" "$MCE_VERSION" | sort -V | head -n1)" == "2.7" ]]; then
  extra_flags+="--render-sensitive --render > /tmp/hc.yaml "
else
  extra_flags+="--render > /tmp/hc.yaml "
fi

${HYPERSHIFT_CLI_NAME} create cluster agent ${ICSP_COMMAND} \
    --name=${HOSTED_CLUSTER_NAME} \
    --namespace=${CLUSTERS_NAMESPACE} \
    --pull-secret=${PULL_SECRET} \
    --agent-namespace=${HOSTED_CONTROL_PLANE_NAMESPACE} \
    --base-domain=${HYPERSHIFT_BASE_DOMAIN} \
    --api-server-address=api.${HOSTED_CLUSTER_NAME}.${HYPERSHIFT_BASE_DOMAIN} \
    --ssh-key=${SSH_PUB_KEY_FILE}\
    --release-image=${OCP_IMAGE_MULTI} \
    --control-plane-availability-policy=${CP_AVAILABILITY_POLICY} \
    --infra-availability-policy ${HYPERSHIFT_INFRA_AVAILABILITY_POLICY} \
    --node-pool-replicas -1 \
    ${extra_flags} > /tmp/hc-manifests/cluster-agent.yaml

## Testing
# Split the manifest to replace routing strategy of various services
csplit -z -k -f /tmp/hc-manifests/manifest_ /tmp/hc-manifests/cluster-agent.yaml '/^---[[:space:]]*$/' '{*}'

# Service strategy to replace
printf "  - service: APIServer
    servicePublishingStrategy:
      type: LoadBalancer
  - service: OAuthServer
    servicePublishingStrategy:
      type: Route
  - service: OIDC
    servicePublishingStrategy:
      type: None
  - service: Konnectivity
    servicePublishingStrategy:
      type: Route
  - service: Ignition
    servicePublishingStrategy:
      type: Route
  - service: OVNSbDb
    servicePublishingStrategy:
      type: Route
" > /tmp/hc-manifests/replacement.yaml

for file in /tmp/hc-manifests/manifest_*
do
    if grep -q 'kind: HostedCluster' "$file"
    then
        yq eval-all -i 'select(fileIndex==0).spec.services = select(fileIndex==1) | select(fileIndex==0)' "$file" "/tmp/hc-manifests/replacement.yaml"
    fi
done

# Applying agent cluster manifests
echo "$(date) Applying agent cluster manifests"
ls /tmp/hc-manifests/manifest_* | awk ' { print " -f " $1 } ' | xargs oc apply

oc wait --timeout=15m --for=condition=Available --namespace=${CLUSTERS_NAMESPACE} hostedcluster/${HOSTED_CLUSTER_NAME}
echo "$(date) Agent cluster is available"
echo "${HOSTED_CLUSTER_NAME}" > "${SHARED_DIR}/cluster-name"
