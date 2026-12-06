#!/bin/bash

set +x
set -euo pipefail

readonly SHARED_DIR="${SHARED_DIR:-/tmp}"
readonly MARKETPLACE_DRY_RUN="${MARKETPLACE_DRY_RUN:-true}"
readonly MARKETPLACE_EXPECTED_OCP_VERSION="${MARKETPLACE_EXPECTED_OCP_VERSION:-}"
readonly MARKETPLACE_EXPECTED_AMI_ID="${MARKETPLACE_EXPECTED_AMI_ID:-}"
readonly CREDENTIALS_DIR="${MARKETPLACE_AWS_CREDENTIALS_DIR:-/etc/rosa-marketplace-stage}"
readonly AWS_BIN="${AWS_BIN:-aws}"
readonly JQ_BIN="${JQ_BIN:-jq}"
readonly STAGING_PRODUCT_CODE="5316afb0-9ac2-4c40-8c8d-8fd2a6f56856"
readonly PUBLISH_RESULT_FILE="${SHARED_DIR}/rosa-marketplace-publish-result"

TEMP_CREDENTIALS_FILE=""
cleanup() {
  [[ -z "${TEMP_CREDENTIALS_FILE}" ]] || rm -f -- "${TEMP_CREDENTIALS_FILE}"
}
trap cleanup EXIT

log() { printf '[rosa-marketplace-release-postflight] %s\n' "$*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

prepare_credentials() {
  local field
  for field in aws_access_key_id aws_secret_access_key; do
    [[ -s "${CREDENTIALS_DIR}/${field}" ]] || fail "staging AWS credentials are missing"
  done
  umask 077
  TEMP_CREDENTIALS_FILE=$(mktemp)
  {
    printf '[stage-release]\n'
    printf 'aws_access_key_id=%s\n' "$(<"${CREDENTIALS_DIR}/aws_access_key_id")"
    printf 'aws_secret_access_key=%s\n' "$(<"${CREDENTIALS_DIR}/aws_secret_access_key")"
  } > "${TEMP_CREDENTIALS_FILE}"
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE
  export AWS_SHARED_CREDENTIALS_FILE="${TEMP_CREDENTIALS_FILE}"
  export AWS_CONFIG_FILE=/dev/null
  export AWS_EC2_METADATA_DISABLED=true
}

product_details() {
  "${AWS_BIN}" --profile stage-release --region us-east-1 \
    --cli-connect-timeout 10 --cli-read-timeout 30 \
    marketplace-catalog describe-entity --catalog AWSMarketplace \
    --entity-id "${STAGING_PRODUCT_CODE}" --output json 2>/dev/null
}

main() {
  local result version ami product deadline
  [[ "${MARKETPLACE_DRY_RUN}" == true || "${MARKETPLACE_DRY_RUN}" == false ]] \
    || fail "MARKETPLACE_DRY_RUN must be true or false"
  if [[ "${MARKETPLACE_DRY_RUN}" == true ]]; then
    [[ ! -e "${PUBLISH_RESULT_FILE}" ]] || fail "unexpected publication result in dry-run"
    log "No Marketplace write to read back in dry-run"
    return 0
  fi

  [[ -s "${PUBLISH_RESULT_FILE}" ]] || fail "publication result is missing"
  result=$(<"${PUBLISH_RESULT_FILE}")
  [[ "${result}" =~ ^([0-9]+\.[0-9]+-[0-9]{14})\ (ami-[a-f0-9]{8,17})$ ]] \
    || fail "publication result is invalid"
  version="${BASH_REMATCH[1]}"
  ami="${BASH_REMATCH[2]}"
  [[ "${version}" == "${MARKETPLACE_EXPECTED_OCP_VERSION}-"* && \
     "${ami}" == "${MARKETPLACE_EXPECTED_AMI_ID}" ]] \
    || fail "publication result does not match the approved release"
  command -v "${AWS_BIN}" >/dev/null 2>&1 || fail "AWS CLI is unavailable"
  command -v "${JQ_BIN}" >/dev/null 2>&1 || fail "jq is unavailable"
  prepare_credentials

  deadline=$(( $(date +%s) + 600 ))
  while (( $(date +%s) < deadline )); do
    if product=$(product_details) && "${JQ_BIN}" -e \
      --arg version "${version}" --arg ami "${ami}" '
      any(.Details | fromjson | .Versions[];
        .VersionTitle == $version and
        any(.Sources[]?; .Type == "AmazonMachineImage" and .Image == $ami))
    ' <<< "${product}" >/dev/null 2>&1; then
      log "CHECK PASS: Marketplace product readback contains the approved version and AMI"
      return 0
    fi
    sleep 30
  done
  fail "Marketplace product readback timed out"
}

main "$@"
