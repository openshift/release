#!/bin/bash

set +x
set -euo pipefail

readonly SHARED_DIR="${SHARED_DIR:-/tmp}"
readonly MARKETPLACE_ENVIRONMENT="${MARKETPLACE_ENVIRONMENT:-staging}"
readonly MARKETPLACE_DRY_RUN="${MARKETPLACE_DRY_RUN:-true}"
readonly MARKETPLACE_RHCOS_VERSION="${MARKETPLACE_RHCOS_VERSION:-}"
readonly MARKETPLACE_EXPECTED_OCP_VERSION="${MARKETPLACE_EXPECTED_OCP_VERSION:-}"
readonly MARKETPLACE_EXPECTED_AMI_ID="${MARKETPLACE_EXPECTED_AMI_ID:-}"
readonly CREDENTIALS_DIR="${MARKETPLACE_AWS_CREDENTIALS_DIR:-/etc/rosa-marketplace-stage}"
readonly GENERATOR_BIN="${MARKETPLACE_GENERATOR_BIN:-./build/marketplace-release-generator}"
readonly STATE_FILE="${SHARED_DIR}/rosa-marketplace-release-state"
readonly OCP_VERSION_FILE="${SHARED_DIR}/rosa-marketplace-ocp-version"
readonly SELECTED_AMI_FILE="${SHARED_DIR}/rosa-marketplace-selected-ami"
readonly PRODUCT_VERSION_FILE="${SHARED_DIR}/rosa-marketplace-product-version"
readonly CHANGESET_RESULT_FILE="${SHARED_DIR}/rosa-marketplace-changeset-result"
readonly PREFLIGHT_FILE="${SHARED_DIR}/rosa-marketplace-preflight-passed"
readonly CANDIDATE_FILE="${SHARED_DIR}/rosa-marketplace-dry-run-candidate"
readonly PUBLISH_RESULT_FILE="${SHARED_DIR}/rosa-marketplace-publish-result"

TEMP_CREDENTIALS_FILE=""

cleanup() {
  if [[ -n "${TEMP_CREDENTIALS_FILE}" ]]; then
    rm -f -- "${TEMP_CREDENTIALS_FILE}"
  fi
  rm -f -- "${SELECTED_AMI_FILE}" "${PRODUCT_VERSION_FILE}" "${CHANGESET_RESULT_FILE}"
}
trap cleanup EXIT

log() {
  printf '[rosa-marketplace-release-publish] %s\n' "$*"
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
  log "CHECK PASS: staging credential files are mounted"
}

filter_generator_output() {
  local line

  while IFS= read -r line; do
    if [[ "${line}" =~ AWS\ AMI:\ (ami-[a-f0-9]{8,17}) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}" > "${SELECTED_AMI_FILE}"
      log "Selected AMI: ${BASH_REMATCH[1]}"
    elif [[ "${line}" =~ AWS\ AMI\ RHCOS\ Version:\ ([A-Za-z0-9._-]+) ]]; then
      log "Selected RHCOS version: ${BASH_REMATCH[1]}"
    elif [[ "${line}" =~ Marketplace\ Product\ Version:\ ([0-9]+\.[0-9]+-[0-9]{14}) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}" > "${PRODUCT_VERSION_FILE}"
      log "Marketplace product version: ${BASH_REMATCH[1]}"
    elif [[ "${line}" == *"changeset has been successfully applied"* ]]; then
      printf 'succeeded\n' > "${CHANGESET_RESULT_FILE}"
      log "Marketplace change set succeeded"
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
  local rhcos_version="${MARKETPLACE_RHCOS_VERSION}"
  local expected_ami="${MARKETPLACE_EXPECTED_AMI_ID}"
  local candidate
  local -a generator_args

  [[ "${MARKETPLACE_ENVIRONMENT}" == "staging" ]] || fail "only staging Marketplace is allowed"
  [[ "${MARKETPLACE_DRY_RUN}" == "true" || "${MARKETPLACE_DRY_RUN}" == "false" ]] \
    || fail "MARKETPLACE_DRY_RUN must be true or false"
  rm -f -- "${PUBLISH_RESULT_FILE}"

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
  if [[ -n "${MARKETPLACE_EXPECTED_OCP_VERSION}" ]]; then
    [[ "${MARKETPLACE_EXPECTED_OCP_VERSION}" == "${ocp_version}" ]] \
      || fail "detected version does not match the expected version"
  fi
  if [[ "${MARKETPLACE_DRY_RUN}" == true && -z "${rhcos_version}" ]]; then
    candidate=$(read_required_value "${CANDIDATE_FILE}")
    [[ "${candidate}" =~ ^(10\.[0-9]+\.[0-9]{8}-[0-9]+)\ (ami-[a-f0-9]{8,17})$ ]] \
      || fail "preflight dry-run candidate is invalid"
    rhcos_version="${BASH_REMATCH[1]}"
    expected_ami="${BASH_REMATCH[2]}"
  fi
  [[ "${rhcos_version}" =~ ^[A-Za-z0-9._-]+$ ]] \
    || fail "RHCOS version contains unsupported characters"

  generator_args=(release --environment staging --ocp-version "${ocp_version}"
    --aws-profile stage-release --copy-if-duplicate=false)
  if [[ -n "${rhcos_version}" ]]; then
    generator_args+=(--rhcos-version "${rhcos_version}")
  fi

  if [[ "${MARKETPLACE_DRY_RUN}" == "true" ]]; then
    log "Checking the staging release candidate with the generator"
  else
    [[ "${MARKETPLACE_EXPECTED_OCP_VERSION}" == "${ocp_version}" ]] \
      || fail "detected version does not match the approved version"
    [[ -n "${MARKETPLACE_RHCOS_VERSION}" ]] \
      || fail "live publication requires an approved RHCOS version"
    [[ "${MARKETPLACE_EXPECTED_AMI_ID}" =~ ^ami-[a-f0-9]{8,17}$ ]] \
      || fail "live publication requires an approved AMI ID"
  fi

  if [[ "${MARKETPLACE_DRY_RUN}" == "false" || -n "${MARKETPLACE_EXPECTED_AMI_ID}" ]]; then
    [[ "$(read_required_value "${PREFLIGHT_FILE}")" == \
      "${ocp_version} ${MARKETPLACE_RHCOS_VERSION} ${MARKETPLACE_EXPECTED_AMI_ID}" ]] \
      || fail "staging preflight did not approve the expected release tuple"
  fi

  prepare_credentials
  if [[ "${MARKETPLACE_DRY_RUN}" == "true" ]]; then
    run_generator "${generator_args[@]}" --dry-run
    if [[ -n "${expected_ami}" ]]; then
      [[ "$(read_required_value "${SELECTED_AMI_FILE}")" == "${expected_ami}" ]] \
        || fail "generator dry-run selected a different AMI"
      log "CHECK PASS: generator selected the preflight AMI"
      if [[ -n "${MARKETPLACE_EXPECTED_AMI_ID}" ]]; then
        log "CHECK PASS: staging preflight approved the release tuple"
      fi
    fi
    log "CHECK NOT RUN: Marketplace StartChangeSet and iam:PassRole require a live publication"
    log "Generator rehearsal completed without Marketplace writes"
  else
    run_generator "${generator_args[@]}" --dry-run
    [[ "$(read_required_value "${SELECTED_AMI_FILE}")" == "${MARKETPLACE_EXPECTED_AMI_ID}" ]] \
      || fail "generator dry-run selected a different AMI"
    log "CHECK PASS: generator selected the approved AMI"
    log "CHECK PASS: staging preflight approved the release tuple"
    log "Starting the approved staging publication for OCP ${ocp_version}"
    run_generator "${generator_args[@]}"
    [[ "$(read_required_value "${SELECTED_AMI_FILE}")" == "${MARKETPLACE_EXPECTED_AMI_ID}" ]] \
      || fail "live generator selected a different AMI"
    [[ "$(read_required_value "${CHANGESET_RESULT_FILE}")" == "succeeded" ]] \
      || fail "Marketplace change set did not report success"
    log "CHECK PASS: Marketplace write change set applied"
    product_version=$(read_required_value "${PRODUCT_VERSION_FILE}")
    [[ "${product_version}" == "${ocp_version}-"* ]] \
      || fail "Marketplace product version does not match approved OCP version"
    printf '%s %s\n' "${product_version}" "${MARKETPLACE_EXPECTED_AMI_ID}" > "${PUBLISH_RESULT_FILE}"
  fi
}

main "$@"
