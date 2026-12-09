#!/bin/bash

set -euo pipefail

NAMESPACE="quay-enterprise"
# The operator prefixes its quay-app ServiceAccount with the QuayRegistry name
# (quay); app, migration Job and mirror pods all run as it.
QUAY_APP_SA="quay-quay-app"
PULL_SECRET_NAME="ci-registry-pull-secret"

# quay-operator parses a tag reference with a plain colon split, so a registry
# host:port tag ref breaks it; its docs prescribe a digest.
if [[ ! "${QUAY_CI_IMAGE}" =~ ^[^@[:space:]]+@sha256:[0-9a-f]{64}$ ]]; then
  echo "ERROR: QUAY_CI_IMAGE must be <name>@sha256:<64 hex>; got '${QUAY_CI_IMAGE}'" >&2
  exit 1
fi
echo "CI image: ${QUAY_CI_IMAGE}"

oc create namespace "${NAMESPACE}" --dry-run=client -o yaml | oc apply -f -

# Disable tracing due to registry credential handling.
[[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
set +x

CI_REGISTRY_AUTH=$(mktemp)
MERGED_PS=$(mktemp)

# Credentials target the exact host the kubelet will contact
# (e.g. registry.build01.ci.openshift.org).
CI_REGISTRY="${QUAY_CI_IMAGE%%/*}"
echo "CI registry: ${CI_REGISTRY}"

# Build Docker auth directly from the build-cluster SA token.
# `oc registry login` was unreliable:
#  - KUBECONFIG="" does not fall back to in-cluster auth on all images
#  - oc registry login may register credentials for the internal hostname
#    (image-registry.openshift-image-registry.svc) instead of the external one
# Using the SA token as HTTP Basic Auth (serviceaccount:<token>) targets the
# exact hostname the cluster nodes will pull from.
SA_TOKEN_FILE="/var/run/secrets/kubernetes.io/serviceaccount/token"
if [[ -f "${SA_TOKEN_FILE}" ]]; then
  AUTH=$(printf 'serviceaccount:%s' "$(cat "${SA_TOKEN_FILE}")" | base64 | tr -d '\n')
  printf '{"auths":{"%s":{"auth":"%s"}}}' "${CI_REGISTRY}" "${AUTH}" > "${CI_REGISTRY_AUTH}"
  echo "CI registry auth created for ${CI_REGISTRY} via SA token"
else
  echo "SA token not found at ${SA_TOKEN_FILE}, trying oc registry login fallback..."
  (unset KUBECONFIG; oc registry login --to="${CI_REGISTRY_AUTH}") 2>&1 || true
fi

if [[ ! -s "${CI_REGISTRY_AUTH}" ]]; then
  echo "ERROR: Could not obtain CI registry credentials" >&2
  rm -f "${CI_REGISTRY_AUTH}" "${MERGED_PS}"
  exit 1
fi
jq -r '.auths | keys[]' "${CI_REGISTRY_AUTH}"

# Global pull secret: any node can pull the image, including pods rescheduled
# later in the job.
oc get secret pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d \
  | jq -s '.[0] * .[1]' - "${CI_REGISTRY_AUTH}" > "${MERGED_PS}"
oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson="${MERGED_PS}"
echo "Global pull secret updated"

# Namespace secret with only the CI host auth: global pull secret propagation
# to nodes can take minutes, and the operator's first pods start right away.
oc -n "${NAMESPACE}" create secret docker-registry "${PULL_SECRET_NAME}" \
  --from-file=.dockerconfigjson="${CI_REGISTRY_AUTH}" \
  --dry-run=client -o yaml | oc apply -f -
rm -f "${CI_REGISTRY_AUTH}" "${MERGED_PS}"

$WAS_TRACING && set -x

# Pre-create the SA so its pull-secret link exists before the operator's first
# pods are admitted. Assumes the operator's apply of this SA leaves
# imagePullSecrets alone; the global pull secret above covers it otherwise.
oc -n "${NAMESPACE}" create serviceaccount "${QUAY_APP_SA}" --dry-run=client -o yaml | oc apply -f -
for sa in "${QUAY_APP_SA}" default; do
  oc -n "${NAMESPACE}" secrets link "${sa}" "${PULL_SECRET_NAME}" --for=pull
done
echo "Namespace pull secret linked to ${QUAY_APP_SA} and default"

printf '%s' "${QUAY_CI_IMAGE}" > "${SHARED_DIR}/quay-ci-image"
echo "Wrote ${SHARED_DIR}/quay-ci-image for the quay-deploy-* step"
