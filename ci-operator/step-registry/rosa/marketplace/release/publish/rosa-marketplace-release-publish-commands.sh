#!/bin/bash

set +x
set -euo pipefail

readonly SHARED_DIR="${SHARED_DIR:-/tmp}"
readonly MARKETPLACE_ENVIRONMENT="${MARKETPLACE_ENVIRONMENT:-staging}"
readonly MARKETPLACE_DRY_RUN="${MARKETPLACE_DRY_RUN:-true}"
readonly CREDENTIALS_DIR="${MARKETPLACE_AWS_CREDENTIALS_DIR:-/etc/rosa-marketplace-stage}"
readonly GENERATOR_BIN="${MARKETPLACE_GENERATOR_BIN:-./build/marketplace-release-generator}"
readonly STATE_FILE="${SHARED_DIR}/rosa-marketplace-release-state"
readonly OCP_VERSION_FILE="${SHARED_DIR}/rosa-marketplace-ocp-version"
readonly SELECTED_AMI_FILE="${SHARED_DIR}/rosa-marketplace-selected-ami"
readonly PRODUCT_VERSION_FILE="${SHARED_DIR}/rosa-marketplace-product-version"
readonly CHANGESET_RESULT_FILE="${SHARED_DIR}/rosa-marketplace-changeset-result"
readonly CANDIDATE_FILE="${SHARED_DIR}/rosa-marketplace-candidate"

TEMP_CREDENTIALS_FILE=""

cleanup() {
  if [[ -n "${TEMP_CREDENTIALS_FILE}" ]]; then
    rm -f -- "${TEMP_CREDENTIALS_FILE}"
  fi
  rm -f -- "${SELECTED_AMI_FILE}" "${PRODUCT_VERSION_FILE}" "${CHANGESET_RESULT_FILE}"
}
trap cleanup EXIT

log() {
  printf '[rosa-marketplace-release-publish] %s (elapsed %ss)\n' "$*" "${SECONDS}"
}

fail() {
  log "ERROR: $*" >&2
  exit 1
}

read_required_value() {
  local path="$1"
  local value

  [[ -s "${path}" ]] || fail "required handoff output is missing or empty"
  value=$(<"${path}")
  [[ "${value}" != *$'\n'* ]] || fail "handoff output must contain one line"
  printf '%s' "${value}"
}

prepare_credentials() {
  local field
  local -a missing_fields=()

  for field in aws_access_key_id aws_secret_access_key aws_account_id marketplace_account_id marketplace_product_code; do
    if [[ ! -r "${CREDENTIALS_DIR}/${field}" || ! -s "${CREDENTIALS_DIR}/${field}" ]]; then
      missing_fields+=("${field}")
    fi
  done
  (( ${#missing_fields[@]} == 0 )) \
    || fail "GSM rosa-marketplace-release-generator/rosa-marketplace-stage fields missing, empty, or unreadable: ${missing_fields[*]}"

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
  log "CHECK PASS: staging credential files are mounted"
}

filter_generator_output() {
  local line error_code
  local status_pattern='changeset status is (PREPARING|APPLYING)("|$)'
  local failure_pattern='publish failed: code: (CLIENT_ERROR|SERVER_FAULT)(,|$)'
  local api_error_pattern='(AccessDeniedException|AccessDenied|UnauthorizedOperation|ResourceInUseException|ValidationException|ThrottlingException|UnrecognizedClientException|InvalidSignatureException|ExpiredTokenException|ResourceNotFoundException|InternalServiceException)([^[:alnum:]_]|$)'

  while IFS= read -r line; do
    if [[ "${line}" =~ AWS\ AMI:\ (ami-[a-f0-9]{8,17}) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}" > "${SELECTED_AMI_FILE}"
      log "Selected AMI: ${BASH_REMATCH[1]}"
    elif [[ "${line}" =~ AWS\ AMI\ RHCOS\ Version:\ ([0-9][A-Za-z0-9._-]*) ]]; then
      log "Selected RHCOS version: ${BASH_REMATCH[1]}"
    elif [[ "${line}" =~ Marketplace\ Product\ Version:\ ([0-9]+\.[0-9]+-[0-9]{14}) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}" > "${PRODUCT_VERSION_FILE}"
      log "Marketplace product version: ${BASH_REMATCH[1]}"
    elif [[ "${line}" == *"changeset has been successfully applied"* ]]; then
      printf 'succeeded\n' > "${CHANGESET_RESULT_FILE}"
      log "Marketplace change set succeeded"
    elif [[ "${line}" =~ Submitted\ AMI\ ami-[a-f0-9]+\.\ Waiting\ for\ scan ]]; then
      log "CHECK PASS: Marketplace accepted the change set; waiting for AMI processing (poll interval 30s, using the generator's default timeout)"
    elif [[ "${line}" =~ ${status_pattern} ]]; then
      log "Marketplace change set status: ${BASH_REMATCH[1]}"
    elif [[ "${line}" == *"failed to describe change set "* ]]; then
      log "WARNING: Marketplace DescribeChangeSet failed; retrying in 30s. The generator did not provide the underlying error"
    elif [[ "${line}" == *"timed out waiting for image to be published"* ]]; then
      log "ERROR: Marketplace publication was not confirmed before the generator timed out. The AWS change set may continue; check its status before retrying"
    elif [[ "${line}" == *"failed to start change set:"* ]]; then
      error_code="unclassified"
      if [[ "${line}" =~ ${api_error_pattern} ]]; then
        error_code="${BASH_REMATCH[1]}"
      fi
      log "ERROR: Marketplace StartChangeSet failed (AWS error code: ${error_code})"
    elif [[ "${line}" =~ ${failure_pattern} ]]; then
      log "ERROR: Marketplace change set failed (${BASH_REMATCH[1]}). Check its failure details in AWS Marketplace"
    elif [[ "${line}" == *"Marketplace release failed:"* ]]; then
      log "ERROR: Marketplace publication failed; no successful completion was confirmed"
    fi
  done
}

run_generator() {
  rm -f -- "${SELECTED_AMI_FILE}" "${PRODUCT_VERSION_FILE}" "${CHANGESET_RESULT_FILE}"
  if ! "${GENERATOR_BIN}" "$@" 2>&1 | filter_generator_output; then
    fail "Marketplace generator failed; raw output was withheld to protect credentials"
  fi
}

main() {
  local state
  local ocp_version
  local product_version
  local rhcos_version
  local expected_ami
  local candidate
  local account_id marketplace_account_id product_code access_role_arn
  local -a generator_args

  [[ "${MARKETPLACE_ENVIRONMENT}" == "staging" ]] || fail "only staging Marketplace is allowed"
  [[ "${MARKETPLACE_DRY_RUN}" == "true" || "${MARKETPLACE_DRY_RUN}" == "false" ]] \
    || fail "MARKETPLACE_DRY_RUN must be true or false"
  state=$(read_required_value "${STATE_FILE}")
  case "${state}" in
    wait:*)
      log "No action: detector state is ${state}"
      return 0
      ;;
    ready)
      ;;
    *)
      fail "unexpected detector state"
      ;;
  esac
  ocp_version=$(read_required_value "${OCP_VERSION_FILE}")
  [[ "${ocp_version}" =~ ^[0-9]+\.[0-9]+$ ]] || fail "detector OCP version is invalid"
  candidate=$(read_required_value "${CANDIDATE_FILE}")
  [[ "${candidate}" =~ ^([0-9][A-Za-z0-9._-]*)\ (ami-([a-f0-9]{8}|[a-f0-9]{17}))$ ]] \
    || fail "detector candidate is invalid"
  rhcos_version="${BASH_REMATCH[1]}"
  expected_ami="${BASH_REMATCH[2]}"
  prepare_credentials
  account_id=$(read_required_value "${CREDENTIALS_DIR}/aws_account_id")
  [[ "${account_id}" =~ ^[0-9]{12}$ ]] || fail "staging AWS account ID is invalid"
  marketplace_account_id=$(read_required_value "${CREDENTIALS_DIR}/marketplace_account_id")
  [[ "${marketplace_account_id}" =~ ^[0-9]{12}$ ]] || fail "staging Marketplace account ID is invalid"
  [[ "${account_id}" == "${marketplace_account_id}" ]] || fail "staging AWS and Marketplace account IDs must match"
  product_code=$(read_required_value "${CREDENTIALS_DIR}/marketplace_product_code")
  [[ "${product_code}" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || fail "staging Marketplace product code is invalid"
  # Use the established ingestion role in the Marketplace account supplied by GSM.
  access_role_arn="arn:aws:iam::${marketplace_account_id}:role/marketplace-ami-ingestion"

  generator_args=(release --environment staging --ocp-version "${ocp_version}"
    --aws-profile stage-release --copy-if-duplicate=false
    --rhcos-version "${rhcos_version}" --marketplace-product-code "${product_code}"
    --access-role-arn "${access_role_arn}")

  log "Checking the detected staging release candidate with the generator"
  run_generator "${generator_args[@]}" --dry-run
  [[ "$(read_required_value "${SELECTED_AMI_FILE}")" == "${expected_ami}" ]] \
    || fail "generator dry-run selected a different AMI"
  log "CHECK PASS: generator selected the detector AMI"
  if [[ "${MARKETPLACE_DRY_RUN}" == "true" ]]; then
    log "CHECK NOT RUN: Marketplace StartChangeSet and iam:PassRole require a live publication"
    log "Generator rehearsal completed without Marketplace writes"
  else
    log "Starting staging publication for detected OCP ${ocp_version}"
    run_generator "${generator_args[@]}"
    [[ "$(read_required_value "${SELECTED_AMI_FILE}")" == "${expected_ami}" ]] \
      || fail "live generator selected a different AMI"
    [[ "$(read_required_value "${CHANGESET_RESULT_FILE}")" == "succeeded" ]] \
      || fail "Marketplace change set did not report success"
    log "CHECK PASS: Marketplace write change set applied"
    product_version=$(read_required_value "${PRODUCT_VERSION_FILE}")
    [[ "${product_version}" == "${ocp_version}-"* ]] \
      || fail "Marketplace product version does not match detected OCP version"
  fi
}

main "$@"
