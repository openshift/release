#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail
set -o xtrace

function cleanup() {
  for child in $( jobs -p ); do
    kill "${child}"
  done
  wait
}
trap cleanup EXIT

check_e2e_flag() {
  grep -q "$1" <<<"$( bin/test-e2e -h 2>&1 )"
  return $?
}

REQUEST_SERVING_COMPONENT_TEST="${REQUEST_SERVING_COMPONENT_TEST:-}"
REQUEST_SERVING_COMPONENT_PARAMS=""

if [[ "${REQUEST_SERVING_COMPONENT_TEST:-}" == "true" ]]; then
   REQUEST_SERVING_COMPONENT_PARAMS="--e2e.test-request-serving-isolation \
  --e2e.management-parent-kubeconfig=${MGMT_PARENT_KUBECONFIG} \
  --e2e.management-cluster-namespace=$(cat "${SHARED_DIR}/management_cluster_namespace") \
  --e2e.management-cluster-name=$(cat "${SHARED_DIR}/management_cluster_name")"
fi

PKI_RECONCILIATION_PARAMS=""
if [[ "${DISABLE_PKI_RECONCILIATION:-}" == "true" ]]; then
  PKI_RECONCILIATION_PARAMS="--e2e.disable-pki-reconciliation=true"
fi

AWS_OBJECT_PARAMS=""
if check_e2e_flag 'e2e.aws-oidc-s3-bucket-name'; then
  AWS_OBJECT_PARAMS="--e2e.aws-oidc-s3-bucket-name=hypershift-ci-oidc --e2e.aws-kms-key-alias=alias/hypershift-ci"
fi

AWS_MULTI_ARCH_PARAMS=""
if [[ "${AWS_MULTI_ARCH:-}" == "true" ]]; then
  AWS_MULTI_ARCH_PARAMS="--e2e.aws-multi-arch=true"
fi

if [[ -f "${SHARED_DIR}/nodepool_release_images" ]]; then
    source "${SHARED_DIR}/nodepool_release_images"
fi

N1_NP_VERSION_TEST_ARGS=""
if [[ -n "${OCP_IMAGE_N1:-}" && "${OCP_IMAGE_N1}" != "${OCP_IMAGE_LATEST}" ]]; then
  N1_NP_VERSION_TEST_ARGS="--e2e.n1-minor-release-image=${OCP_IMAGE_N1}"
fi

N2_NP_VERSION_TEST_ARGS=""
if [[ -n "${OCP_IMAGE_N2:-}" && "${OCP_IMAGE_N2}" != "${OCP_IMAGE_LATEST}" ]]; then
  N2_NP_VERSION_TEST_ARGS="--e2e.n2-minor-release-image=${OCP_IMAGE_N2}"
fi

N3_NP_VERSION_TEST_ARGS=""
if [[ -n "${OCP_IMAGE_N3:-}" && "${OCP_IMAGE_N3}" != "${OCP_IMAGE_LATEST}" ]]; then
  N3_NP_VERSION_TEST_ARGS="--e2e.n3-minor-release-image=${OCP_IMAGE_N3}"
fi

N4_NP_VERSION_TEST_ARGS=""
if [[ -n "${OCP_IMAGE_N4:-}" && "${OCP_IMAGE_N4}" != "${OCP_IMAGE_LATEST}" ]]; then
  N4_NP_VERSION_TEST_ARGS="--e2e.n4-minor-release-image=${OCP_IMAGE_N4}"
fi

# Optional: source --e2e.previous-release-image from a payload resolved and
# verified by hypershift-resolve-nodepool-releases instead of from a
# ci-operator release alias. Release aliases skip the resolver's component
# digest check, so a release tag can resolve while its component images have
# been garbage-collected, which surfaces as a worker bootstrap failure.
# Unset by default: jobs that do not set it keep the OCP_IMAGE_PREVIOUS value
# supplied by their dependencies.
if [[ -n "${PREVIOUS_RELEASE_IMAGE_FROM:-}" ]]; then
  case "${PREVIOUS_RELEASE_IMAGE_FROM}" in
    N1|N2|N3|N4) ;;
    *)
      echo "ERROR: unsupported PREVIOUS_RELEASE_IMAGE_FROM=${PREVIOUS_RELEASE_IMAGE_FROM} (expected one of N1 N2 N3 N4)" >&2
      exit 1
      ;;
  esac

  RESOLVED_PREVIOUS_VAR="OCP_IMAGE_${PREVIOUS_RELEASE_IMAGE_FROM}"
  RESOLVED_PREVIOUS="${!RESOLVED_PREVIOUS_VAR:-}"
  if [[ -z "${RESOLVED_PREVIOUS}" || "${RESOLVED_PREVIOUS}" == "${OCP_IMAGE_LATEST}" ]]; then
    echo "ERROR: ${RESOLVED_PREVIOUS_VAR} was not resolved to an older payload; it is empty or still equal to OCP_IMAGE_LATEST. Ensure NODEPOOL_${PREVIOUS_RELEASE_IMAGE_FROM}_VERSION is set so hypershift-resolve-nodepool-releases can resolve it." >&2
    exit 1
  fi

  OCP_IMAGE_PREVIOUS="${RESOLVED_PREVIOUS}"
  echo "Using resolved ${RESOLVED_PREVIOUS_VAR} as the previous release image: ${OCP_IMAGE_PREVIOUS}"
fi

RUN_UPGRADE_PARAM=""
if [[ "${RUN_UPGRADE_TEST:-}" == "true" ]] && check_e2e_flag "upgrade.run-tests" ; then
  RUN_UPGRADE_PARAM="--upgrade.run-tests --e2e.private-platform=AWS --e2e.ho-enable-ci-debug-output=true --e2e.hypershift-operator-latest-image=${CI_HYPERSHIFT_OPERATOR}"
fi

ADDITIONAL_PULL_SECRET_PARAMS=""
if check_e2e_flag 'e2e.additional-pull-secret-file' && [[ -f /etc/hypershift-additional-pull-secret/.dockerconfigjson ]]; then
  ADDITIONAL_PULL_SECRET_PARAMS="--e2e.additional-pull-secret-file=/etc/hypershift-additional-pull-secret/.dockerconfigjson"
fi

OAUTH_EXTERNAL_OIDC_PARAM=""
if [[ "${OAUTH_EXTERNAL_OIDC_PROVIDER}" != "" ]]; then
  case "${OAUTH_EXTERNAL_OIDC_PROVIDER}" in
    "keycloak")
      # idp-external-oidc-keycloak-server-commands.sh
      source "${SHARED_DIR}/runtime_env"
      OAUTH_EXTERNAL_OIDC_PARAM="--e2e.external-oidc-provider=${OAUTH_EXTERNAL_OIDC_PROVIDER} \
      --e2e.external-oidc-cli-client-id=${KEYCLOAK_CLI_CLIENT_ID} \
      --e2e.external-oidc-console-client-id=${CONSOLE_CLIENT_ID} \
      --e2e.external-oidc-issuer-url=${KEYCLOAK_ISSUER} \
      --e2e.external-oidc-console-secret=${CONSOLE_CLIENT_SECRET_VALUE} \
      --e2e.external-oidc-ca-bundle-file=${KEYCLOAK_CA_BUNDLE_FILE}  \
      --e2e.external-oidc-test-users=${KEYCLOAK_TEST_USERS}"
      ;;
    "azure")
      #todo
      echo "azure is not supported yet"
      exit 1
      ;;
    *)
      echo "unsupported OAUTH_EXTERNAL_OIDC_PROVIDER ${OAUTH_EXTERNAL_OIDC_PROVIDER}"
      exit 1
      ;;
  esac
fi

export EVENTUALLY_VERBOSE="false"

# ========================================================================
# TEMPORARY OVERRIDE: Test PR #10478 before merge
# This can be removed after openshift/hypershift PR #10478 is merged
# ========================================================================
if [[ "${CI_TESTS_RUN}" == "^TestYStreamSkew$" ]]; then
  echo "=== [OVERRIDE] Building test binary from openshift/hypershift PR #10478 ==="

  # Use a fixed, writable directory in /tmp
  OVERRIDE_DIR="/tmp/hypershift-pr-10478"
  rm -rf "${OVERRIDE_DIR}"
  mkdir -p "${OVERRIDE_DIR}"

  git clone --depth=1 https://github.com/openshift/hypershift.git "${OVERRIDE_DIR}"
  cd "${OVERRIDE_DIR}"

  # Fetch and checkout PR #10478
  git fetch --depth=1 origin pull/10478/head:pr-10478
  git checkout pr-10478

  # Verify test file exists in source
  echo "Verifying test file exists in checked-out PR..."
  if [[ ! -f test/e2e/y_stream_skew_test.go ]]; then
    echo "❌ ERROR: test/e2e/y_stream_skew_test.go not found in PR #10478"
    exit 1
  fi
  grep -q "func TestYStreamSkew" test/e2e/y_stream_skew_test.go || {
    echo "❌ ERROR: TestYStreamSkew function not found in source file"
    exit 1
  }
  echo "✅ Test source file verified"

  # Build the test binary
  echo "Building bin/test-e2e from PR #10478..."
  if ! make e2e; then
    echo "make e2e failed, trying direct go test -c..."
    go test -c -tags e2e -o bin/test-e2e ./test/e2e || {
      echo "❌ ERROR: Failed to compile test binary"
      exit 1
    }
  fi

  if [[ ! -f bin/test-e2e ]]; then
    echo "❌ ERROR: bin/test-e2e was not created"
    exit 1
  fi
  chmod +x bin/test-e2e
  echo "✅ Binary compilation successful: $(ls -lh bin/test-e2e | awk '{print $5}')"

  # Prepend our new bin to PATH
  export PATH="${OVERRIDE_DIR}/bin:${PATH}"

  # STAY in ${OVERRIDE_DIR} so relative calls to "bin/test-e2e" and "hack/ci-test-e2e.sh" work
  echo "=== [OVERRIDE] Completed. Working directory set to: $(pwd) ==="
  echo "Active test-e2e binary: $(which test-e2e || echo 'bin/test-e2e (relative)')"
fi

hack/ci-test-e2e.sh -test.v \
  -test.run=${CI_TESTS_RUN:-''} \
  -test.parallel=20 \
  --e2e.aws-credentials-file=/etc/hypershift-pool-aws-credentials/credentials \
  --e2e.aws-zones=us-east-1a,us-east-1b,us-east-1c \
  ${AWS_OBJECT_PARAMS:-} \
  --e2e.pull-secret-file=/etc/ci-pull-credentials/.dockerconfigjson \
  --e2e.base-domain=ci.hypershift.devcluster.openshift.com \
  --e2e.latest-release-image="${OCP_IMAGE_LATEST}" \
  --e2e.previous-release-image="${OCP_IMAGE_PREVIOUS}" \
  ${PKI_RECONCILIATION_PARAMS:-} \
  ${N1_NP_VERSION_TEST_ARGS:-} \
  ${N2_NP_VERSION_TEST_ARGS:-} \
  ${N3_NP_VERSION_TEST_ARGS:-} \
  ${N4_NP_VERSION_TEST_ARGS:-} \
  --e2e.additional-tags="expirationDate=$(date -d '4 hours' --iso=minutes --utc)" \
  --e2e.aws-endpoint-access=PublicAndPrivate \
  --e2e.external-dns-domain=service.ci.hypershift.devcluster.openshift.com \
  ${AWS_MULTI_ARCH_PARAMS:-} \
  ${REQUEST_SERVING_COMPONENT_PARAMS:-} \
  ${OAUTH_EXTERNAL_OIDC_PARAM:-} \
  ${RUN_UPGRADE_PARAM} \
  ${ADDITIONAL_PULL_SECRET_PARAMS:-} &
wait $!
