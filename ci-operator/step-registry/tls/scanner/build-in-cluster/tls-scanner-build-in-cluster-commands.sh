#!/bin/bash
set -o nounset
set -o errexit
set -o pipefail

# Build tls-scanner-tool on the DUT cluster so the image matches the cluster
# architecture (e.g. s390x) without relying on a pre-promoted multi-arch
# ImageStream from the CI build farm. Writes the in-cluster pullspec to
# ${SHARED_DIR}/tls-scanner-image for tls-scanner-run.

if test -f "${SHARED_DIR}/proxy-conf.sh"; then
  # Disable tracing: proxy-conf.sh may export HTTP_PROXY with credentials.
  [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
  set +x
  # shellcheck disable=SC1090
  source "${SHARED_DIR}/proxy-conf.sh"
  $WAS_TRACING && set -x
fi

export KUBECONFIG="${SHARED_DIR}/kubeconfig"

BUILD_NAMESPACE="${TLS_SCANNER_BUILD_NAMESPACE:-tls-scanner-build}"
GIT_URI="${TLS_SCANNER_GIT_URI:-https://github.com/openshift/tls-scanner.git}"
GIT_REF="${TLS_SCANNER_GIT_REF:-main}"
GO_VERSION="${TLS_SCANNER_GO_VERSION:-1.25.0}"
TESTSSL_VERSION="${TLS_SCANNER_TESTSSL_VERSION:-3.2.2}"
IMAGESTREAM_NAME="${TLS_SCANNER_IMAGESTREAM_NAME:-tls-scanner-tool}"
IMAGESTREAM_TAG="${TLS_SCANNER_IMAGESTREAM_TAG:-latest}"

# ci-operator injects NAMESPACE=ci-op-*; that namespace does not exist on the DUT.
# Drop it so bare `oc apply -f -` never targets the CI namespace by default.
unset NAMESPACE

# Prefer job ARCH (libvirt s390x sets this); fall back to a worker node's arch.
TARGETARCH="${TLS_SCANNER_TARGETARCH:-${ARCH:-}}"
if [[ -z "${TARGETARCH}" ]]; then
  TARGETARCH="$(oc get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}' 2>/dev/null || true)"
fi
case "${TARGETARCH}" in
  amd64|arm64|s390x|ppc64le) ;;
  x86_64) TARGETARCH=amd64 ;;
  aarch64) TARGETARCH=arm64 ;;
  "")
    echo "ERROR: could not determine TARGETARCH (set TLS_SCANNER_TARGETARCH or ARCH)" >&2
    exit 1
    ;;
  *)
    echo "ERROR: unsupported TARGETARCH='${TARGETARCH}'" >&2
    exit 1
    ;;
esac

echo "=== Building tls-scanner-tool in-cluster ==="
echo "Namespace: ${BUILD_NAMESPACE}"
echo "Git: ${GIT_URI}@${GIT_REF}"
echo "TARGETARCH: ${TARGETARCH}"
echo "Go: ${GO_VERSION}"

oc create namespace "${BUILD_NAMESPACE}" --dry-run=client -o yaml | oc apply -f -

# Allow any namespace to pull the resulting ImageStream (scanner pod may run
# in a different namespace such as tls-scanner).
oc adm policy add-role-to-group system:image-puller system:authenticated -n "${BUILD_NAMESPACE}" || true

# Optional: attach the cluster install pull-secret so builds can reach
# registries that require auth. Safe no-op if missing.
PULL_SECRET_FILE=""
for candidate in \
  "${SHARED_DIR}/pull-secret" \
  "${CLUSTER_PROFILE_DIR:-}/pull-secret" \
  "${CLUSTER_PROFILE_DIR:-}/.dockerconfigjson"; do
  if [[ -f "${candidate}" ]]; then
    PULL_SECRET_FILE="${candidate}"
    break
  fi
done
if [[ -n "${PULL_SECRET_FILE}" ]]; then
  echo "Linking pull secret for builder"
  [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
  set +x
  oc create secret generic tls-scanner-pull \
    -n "${BUILD_NAMESPACE}" \
    --type=kubernetes.io/dockerconfigjson \
    --from-file=.dockerconfigjson="${PULL_SECRET_FILE}" \
    --dry-run=client -o yaml | oc apply -n "${BUILD_NAMESPACE}" -f -
  oc secrets link builder tls-scanner-pull -n "${BUILD_NAMESPACE}" --for=pull || true
  $WAS_TRACING && set -x
fi

oc create imagestream "${IMAGESTREAM_NAME}" -n "${BUILD_NAMESPACE}" --dry-run=client -o yaml \
  | oc apply -n "${BUILD_NAMESPACE}" -f -

# Propagate proxy into the build pod when the step env has one (VPN DUTs).
# Values may contain credentials — never echo them.
BUILD_PROXY_ENV=""
[[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
set +x
if [[ -n "${HTTP_PROXY:-}${http_proxy:-}" ]]; then
  BUILD_PROXY_ENV+="
      - name: HTTP_PROXY
        value: \"${HTTP_PROXY:-${http_proxy}}\"
      - name: http_proxy
        value: \"${HTTP_PROXY:-${http_proxy}}\""
fi
if [[ -n "${HTTPS_PROXY:-}${https_proxy:-}" ]]; then
  BUILD_PROXY_ENV+="
      - name: HTTPS_PROXY
        value: \"${HTTPS_PROXY:-${https_proxy}}\"
      - name: https_proxy
        value: \"${HTTPS_PROXY:-${https_proxy}}\""
fi
if [[ -n "${NO_PROXY:-}${no_proxy:-}" ]]; then
  BUILD_PROXY_ENV+="
      - name: NO_PROXY
        value: \"${NO_PROXY:-${no_proxy}}\"
      - name: no_proxy
        value: \"${NO_PROXY:-${no_proxy}}\""
fi
$WAS_TRACING && set -x

# Custom Dockerfile: UBI9 + official Go tarball so we do not depend on
# registry.ci.openshift.org images being pullable from the DUT.
# Source context is still the tls-scanner git tree (COPY . .); vendor/ is
# present so `make build` (-mod=readonly) does not need module downloads.
# Delete prior BuildConfig so Dockerfile/git changes always apply.
oc delete buildconfig "${IMAGESTREAM_NAME}" -n "${BUILD_NAMESPACE}" --ignore-not-found=true

oc apply -n "${BUILD_NAMESPACE}" -f - <<EOF
apiVersion: build.openshift.io/v1
kind: BuildConfig
metadata:
  name: ${IMAGESTREAM_NAME}
  namespace: ${BUILD_NAMESPACE}
  labels:
    app: tls-scanner-build
spec:
  output:
    to:
      kind: ImageStreamTag
      name: ${IMAGESTREAM_NAME}:${IMAGESTREAM_TAG}
  source:
    type: Git
    git:
      uri: ${GIT_URI}
      ref: ${GIT_REF}
    dockerfile: |
      FROM registry.access.redhat.com/ubi9/ubi:latest AS builder
      ARG GO_VERSION=${GO_VERSION}
      ARG TARGETARCH=${TARGETARCH}
      USER 0
      RUN dnf -y install git make wget tar gzip gcc && dnf clean all \\
       && wget -q "https://go.dev/dl/go\${GO_VERSION}.linux-\${TARGETARCH}.tar.gz" \\
       && tar -C /usr/local -xzf "go\${GO_VERSION}.linux-\${TARGETARCH}.tar.gz" \\
       && rm -f "go\${GO_VERSION}.linux-\${TARGETARCH}.tar.gz"
      ENV PATH=/usr/local/go/bin:\$PATH
      WORKDIR /app
      COPY . .
      RUN make build

      FROM registry.access.redhat.com/ubi9/ubi:latest
      ARG TARGETARCH=${TARGETARCH}
      ARG OC_VERSION=latest
      ARG TESTSSL_VERSION=${TESTSSL_VERSION}
      USER 0
      RUN dnf -y update \\
       && dnf install -y --allowerasing binutils file tar openssl bash wget curl jq \\
       && dnf clean all
      RUN wget -O /tmp/oc.tgz "https://mirror.openshift.com/pub/openshift-v4/\${TARGETARCH}/clients/ocp/\${OC_VERSION}/openshift-client-linux.tar.gz" \\
       && tar -C /usr/local/bin -xzf /tmp/oc.tgz oc \\
       && rm -f /tmp/oc.tgz
      RUN curl -fsSL "https://testssl.sh/testssl.sh-\${TESTSSL_VERSION}.tar.gz" -o /tmp/testssl.tar.gz \\
       && mkdir -p /opt/testssl \\
       && tar -xzf /tmp/testssl.tar.gz -C /opt/testssl --strip-components=1 \\
       && chmod +x /opt/testssl/testssl.sh \\
       && ln -sf /opt/testssl/testssl.sh /usr/local/bin/testssl.sh \\
       && rm -f /tmp/testssl.tar.gz
      COPY --from=builder /app/bin/tls-scanner /usr/local/bin/tls-scanner
      ENTRYPOINT ["/usr/local/bin/tls-scanner"]
      LABEL com.redhat.component="tls-scanner"
  strategy:
    type: Docker
    dockerStrategy:
      buildArgs:
      - name: TARGETARCH
        value: "${TARGETARCH}"
      - name: GO_VERSION
        value: "${GO_VERSION}"
      - name: TESTSSL_VERSION
        value: "${TESTSSL_VERSION}"
$(if [[ -n "${BUILD_PROXY_ENV}" ]]; then printf '      env:%s\n' "${BUILD_PROXY_ENV}"; fi)
  resources:
    requests:
      cpu: "2"
      memory: 4Gi
    limits:
      cpu: "4"
      memory: 8Gi
  successfulBuildsHistoryLimit: 2
  failedBuildsHistoryLimit: 3
EOF

echo "Starting build ${IMAGESTREAM_NAME}..."
if ! oc start-build "${IMAGESTREAM_NAME}" -n "${BUILD_NAMESPACE}" --follow --wait; then
  echo "ERROR: tls-scanner in-cluster build failed" >&2
  oc get builds -n "${BUILD_NAMESPACE}" -o wide || true
  oc describe builds -n "${BUILD_NAMESPACE}" -l buildconfig="${IMAGESTREAM_NAME}" || true
  exit 1
fi

REPO="$(oc get imagestream "${IMAGESTREAM_NAME}" -n "${BUILD_NAMESPACE}" \
  -o jsonpath='{.status.dockerImageRepository}')"
REF="$(oc get istag "${IMAGESTREAM_NAME}:${IMAGESTREAM_TAG}" -n "${BUILD_NAMESPACE}" \
  -o jsonpath='{.image.dockerImageReference}')"
if [[ -z "${REPO}" || -z "${REF}" ]]; then
  echo "ERROR: could not resolve ImageStream pullspec for ${IMAGESTREAM_NAME}:${IMAGESTREAM_TAG}" >&2
  oc get imagestream "${IMAGESTREAM_NAME}" -n "${BUILD_NAMESPACE}" -o yaml || true
  oc get istag "${IMAGESTREAM_NAME}:${IMAGESTREAM_TAG}" -n "${BUILD_NAMESPACE}" -o yaml || true
  exit 1
fi

if [[ "${REF}" == *"@"* ]]; then
  PULLSPEC="${REPO}@${REF##*@}"
else
  PULLSPEC="${REPO}:${IMAGESTREAM_TAG}"
fi

# Prefer the internal registry service hostname for in-cluster pod pulls.
if [[ "${PULLSPEC}" != image-registry.openshift-image-registry.svc:5000/* ]]; then
  if [[ "${PULLSPEC}" == *"@"* ]]; then
    PULLSPEC="image-registry.openshift-image-registry.svc:5000/${BUILD_NAMESPACE}/${IMAGESTREAM_NAME}@${PULLSPEC##*@}"
  else
    PULLSPEC="image-registry.openshift-image-registry.svc:5000/${BUILD_NAMESPACE}/${IMAGESTREAM_NAME}:${IMAGESTREAM_TAG}"
  fi
fi

echo "${PULLSPEC}" > "${SHARED_DIR}/tls-scanner-image"
echo "✓ Wrote in-cluster scanner pullspec to SHARED_DIR/tls-scanner-image"