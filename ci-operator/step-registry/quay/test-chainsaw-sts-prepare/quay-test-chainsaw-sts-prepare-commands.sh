#!/bin/bash
set -euo pipefail

mkdir -p /tmp/bin bin
ln -sf "$(which oc)" /tmp/bin/kubectl
export PATH="/tmp/bin:${PATH}"
GOFLAGS="" GOBIN=/tmp/bin GOMODCACHE=/tmp/gomodcache GOCACHE=/tmp/gocache go install github.com/google/go-containerregistry/cmd/crane@v0.20.3
GOFLAGS="" GOBIN=/tmp/bin GOMODCACHE=/tmp/gomodcache GOCACHE=/tmp/gocache go install github.com/itchyny/gojq/cmd/gojq@v0.12.17
ln -sf /tmp/bin/gojq /tmp/bin/jq
make chainsaw

make test-e2e-sts \
  STS_TEST_PHASE=prepare \
  STS_TEST_NAMESPACE="$(cat "${SHARED_DIR}/STS_TEST_NAMESPACE")" \
  STS_S3_BUCKET="$(cat "${SHARED_DIR}/STS_S3_BUCKET")" \
  STS_S3_REGION="$(cat "${SHARED_DIR}/STS_S3_REGION")" \
  STS_ROLE_ARN="$(cat "${SHARED_DIR}/STS_ROLE_ARN")" \
  STS_SECOND_ROLE_ARN="$(cat "${SHARED_DIR}/STS_SECOND_ROLE_ARN")" \
  CHAINSAW_EXTRA_ARGS="--skip-delete --assert-timeout 20m --report-path ${ARTIFACT_DIR} --report-format XML --report-name junit_chainsaw_sts_prepare"
touch "${SHARED_DIR}/STS_ROTATION_READY"
