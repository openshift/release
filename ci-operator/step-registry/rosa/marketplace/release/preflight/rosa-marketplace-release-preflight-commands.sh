#!/bin/bash

set +x
set -euo pipefail

readonly SHARED_DIR="${SHARED_DIR:-/tmp}"
readonly MARKETPLACE_ENVIRONMENT="${MARKETPLACE_ENVIRONMENT:-staging}"
readonly MARKETPLACE_DRY_RUN="${MARKETPLACE_DRY_RUN:-true}"
readonly MARKETPLACE_EXPECTED_OCP_VERSION="${MARKETPLACE_EXPECTED_OCP_VERSION:-}"
readonly MARKETPLACE_RHCOS_VERSION="${MARKETPLACE_RHCOS_VERSION:-}"
readonly MARKETPLACE_EXPECTED_AMI_ID="${MARKETPLACE_EXPECTED_AMI_ID:-}"
readonly CREDENTIALS_DIR="${MARKETPLACE_AWS_CREDENTIALS_DIR:-/etc/rosa-marketplace-stage}"
readonly AWS_BIN="${AWS_BIN:-aws}"
readonly JQ_BIN="${JQ_BIN:-jq}"
readonly STAGING_PRODUCT_CODE="5316afb0-9ac2-4c40-8c8d-8fd2a6f56856"
readonly STATE_FILE="${SHARED_DIR}/rosa-marketplace-release-state"
readonly OCP_VERSION_FILE="${SHARED_DIR}/rosa-marketplace-ocp-version"
readonly PREFLIGHT_FILE="${SHARED_DIR}/rosa-marketplace-preflight-passed"
readonly CANDIDATE_FILE="${SHARED_DIR}/rosa-marketplace-dry-run-candidate"

TEMP_CREDENTIALS_FILE=""
cleanup() {
  [[ -z "${TEMP_CREDENTIALS_FILE}" ]] || rm -f -- "${TEMP_CREDENTIALS_FILE}"
}
trap cleanup EXIT

log() { printf '[rosa-marketplace-release-preflight] %s\n' "$*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

read_required_value() {
  local value
  [[ -s "$1" ]] || fail "required detector output is missing or empty"
  value=$(<"$1")
  [[ "${value}" != *$'\n'* ]] || fail "detector output must contain one line"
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

aws_read() {
  "${AWS_BIN}" --profile stage-release --region us-east-1 \
    --cli-connect-timeout 10 --cli-read-timeout 30 "$@" --output json 2>/dev/null
}

main() {
  local ocp_version identity images product candidate candidate_ami rhcos_version
  local staging_account_id staging_user_arn
  [[ "${MARKETPLACE_ENVIRONMENT}" == staging ]] || fail "only staging Marketplace is allowed"
  [[ "${MARKETPLACE_DRY_RUN}" == true || "${MARKETPLACE_DRY_RUN}" == false ]] \
    || fail "MARKETPLACE_DRY_RUN must be true or false"
  rm -f -- "${PREFLIGHT_FILE}" "${CANDIDATE_FILE}"

  case "$(read_required_value "${STATE_FILE}")" in
    wait:*) log "No action: detector is waiting"; return 0 ;;
    ready) ocp_version=$(read_required_value "${OCP_VERSION_FILE}") ;;
    *) fail "unexpected detector state" ;;
  esac

  [[ "${ocp_version}" =~ ^[0-9]+\.[0-9]+$ ]] || fail "detector OCP version is invalid"
  if [[ -n "${MARKETPLACE_EXPECTED_OCP_VERSION}" ]]; then
    [[ "${ocp_version}" == "${MARKETPLACE_EXPECTED_OCP_VERSION}" ]] \
      || fail "detected version does not match expected version"
  fi
  [[ -z "${MARKETPLACE_RHCOS_VERSION}" || "${MARKETPLACE_RHCOS_VERSION}" =~ ^[A-Za-z0-9._-]+$ ]] \
    || fail "RHCOS version is invalid"
  [[ -z "${MARKETPLACE_EXPECTED_AMI_ID}" || "${MARKETPLACE_EXPECTED_AMI_ID}" =~ ^ami-[a-f0-9]{8,17}$ ]] \
    || fail "approved AMI ID is invalid"
  if [[ "${MARKETPLACE_DRY_RUN}" == false ]]; then
    [[ "${ocp_version}" == "${MARKETPLACE_EXPECTED_OCP_VERSION}" &&
       -n "${MARKETPLACE_RHCOS_VERSION}" && -n "${MARKETPLACE_EXPECTED_AMI_ID}" ]] \
      || fail "live publication requires approved OCP version, RHCOS version, and AMI"
  fi
  command -v "${AWS_BIN}" >/dev/null 2>&1 || fail "AWS CLI is unavailable"
  command -v "${JQ_BIN}" >/dev/null 2>&1 || fail "jq is unavailable"
  [[ -s "${CREDENTIALS_DIR}/aws_account_id" ]] || fail "staging AWS account ID is missing"
  staging_account_id=$(<"${CREDENTIALS_DIR}/aws_account_id")
  [[ "${staging_account_id}" =~ ^[0-9]{12}$ ]] || fail "staging AWS account ID is invalid"
  staging_user_arn="arn:aws:iam::${staging_account_id}:user/rosa-marketplace-release-generator-ci"
  prepare_credentials

  identity=$(aws_read sts get-caller-identity) || fail "CHECK FAIL: STS identity lookup failed"
  "${JQ_BIN}" -e --arg account "${staging_account_id}" \
    '.Account == $account' <<< "${identity}" >/dev/null 2>&1 \
    || fail "CHECK FAIL: AWS account does not match staging"
  log "CHECK PASS: AWS account matches staging"
  "${JQ_BIN}" -e --arg principal "${staging_user_arn}" \
    '.Arn == $principal' <<< "${identity}" >/dev/null 2>&1 \
    || fail "CHECK FAIL: AWS principal does not match the release CI user"
  log "CHECK PASS: AWS principal matches the release CI user"

  images=$(aws_read ec2 describe-images --owners self) \
    || fail "CHECK FAIL: EC2 DescribeImages read failed"
  log "CHECK PASS: EC2 DescribeImages read permitted"
  candidate_ami="${MARKETPLACE_EXPECTED_AMI_ID}"
  if [[ "${MARKETPLACE_DRY_RUN}" == true && -z "${MARKETPLACE_RHCOS_VERSION}" ]]; then
    [[ "${ocp_version}" =~ ^5\.([0-9]+)$ ]] \
      || fail "automatic RHCOS selection supports OCP 5.x only; pin other streams"
    candidate=$("${JQ_BIN}" -er --arg minor "${BASH_REMATCH[1]}" '
      [.Images[] | select(.State == "available" and .Architecture == "x86_64") |
        . as $image |
        (.Name // "" | capture("^rhcos-(?<version>10\\." + $minor + "\\.[0-9]{8}-[0-9]+)(?:-|$)")? | .version) as $version |
        {version: $version, ami: $image.ImageId,
         date: ($version | capture("\\.(?<date>[0-9]{8})-").date),
         release: ($version | split("-")[-1] | tonumber)}] as $matches |
      ($matches | max_by([.date, .release]) | [.date, .release]) as $newest |
      [$matches[] | select([.date, .release] == $newest)] | select(length == 1) |
      .[0].version + " " + .[0].ami
    ' <<< "${images}") || fail "CHECK FAIL: exactly one latest OCP 5.x staging AMI is required"
    [[ "${candidate}" =~ ^(10\.[0-9]+\.[0-9]{8}-[0-9]+)\ (ami-[a-f0-9]{8,17})$ ]] \
      || fail "automatic staging candidate is invalid"
    rhcos_version="${BASH_REMATCH[1]}"
    candidate_ami="${BASH_REMATCH[2]}"
    printf '%s %s\n' "${rhcos_version}" "${candidate_ami}" > "${CANDIDATE_FILE}"
    log "Selected dry-run RHCOS ${rhcos_version} and AMI ${candidate_ami}"
  fi
  if [[ -n "${MARKETPLACE_EXPECTED_AMI_ID}" ]]; then
    [[ -n "${MARKETPLACE_RHCOS_VERSION}" ]] || fail "approved AMI requires a RHCOS version"
    "${JQ_BIN}" -e --arg rhcos "${MARKETPLACE_RHCOS_VERSION}" --arg ami "${MARKETPLACE_EXPECTED_AMI_ID}" '
      [.Images[] | select((.Name // "") | contains("rhcos-" + $rhcos))] as $matches |
      ($matches | length) == 1 and $matches[0].ImageId == $ami
    ' <<< "${images}" >/dev/null 2>&1 \
      || fail "CHECK FAIL: RHCOS version must select exactly the approved AMI"
    log "CHECK PASS: RHCOS version selects exactly the approved AMI"
  fi

  product=$(aws_read marketplace-catalog describe-entity \
    --catalog AWSMarketplace --entity-id "${STAGING_PRODUCT_CODE}") \
    || fail "CHECK FAIL: Marketplace DescribeEntity read failed"
  "${JQ_BIN}" -e '.Details | fromjson | .Versions | type == "array"' \
    <<< "${product}" >/dev/null 2>&1 \
    || fail "CHECK FAIL: Marketplace product response invalid"
  log "CHECK PASS: Marketplace DescribeEntity read permitted"
  "${JQ_BIN}" -e --arg ocp "${ocp_version}" --arg ami "${candidate_ami}" '
    [.Details | fromjson | .Versions[] |
      select(.VersionTitle == $ocp or (.VersionTitle | startswith($ocp + "-")) or
        ($ami != "" and any(.Sources[]?; .Type == "AmazonMachineImage" and .Image == $ami)))] |
    length == 0
  ' <<< "${product}" >/dev/null 2>&1 \
    || fail "CHECK FAIL: OCP stream or candidate AMI already exists in Marketplace product"
  log "CHECK PASS: OCP stream is absent from staging product"
  if [[ -n "${candidate_ami}" ]]; then
    log "CHECK PASS: candidate AMI is absent from staging product"
  fi
  if [[ -n "${MARKETPLACE_EXPECTED_AMI_ID}" ]]; then
    printf '%s %s %s\n' "${ocp_version}" "${MARKETPLACE_RHCOS_VERSION}" \
      "${MARKETPLACE_EXPECTED_AMI_ID}" > "${PREFLIGHT_FILE}"
  fi
}

main "$@"
