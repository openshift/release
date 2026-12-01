#!/bin/bash

# Best-effort evidence collector for ROSA HCP conformance runs.
#
# Conformance cases that assert on the guest cluster's VPC tags expect a
# "kubernetes.io/cluster/<guest Infrastructure name>" tag with the value
# "owned", while CI provisioning tags the job-provisioned VPC with
# "kubernetes.io/cluster/<CI infrastructure identifier>" = "shared" using the
# identifier handed off in ${SHARED_DIR}/infra_id. When those two names are not
# the same string the expected "owned" tag is not the tag CI wrote, and the
# runtime tag state is gone by the time the job artifacts are inspected because
# the VPC is deleted during teardown.
#
# This step records that state while the VPC still exists. It is purely
# observational:
#   * It never fails the job. Every failure path degrades to "unavailable" and
#     the step always exits 0, so the conformance verdict and every later
#     teardown/cleanup step are unaffected.
#   * It never mutates cluster or cloud state. It performs at most one
#     read-only guest API read and at most one read-only describe of the single
#     VPC whose id the job already recorded in ${SHARED_DIR}/vpc_id. There is no
#     discovery, listing or fallback lookup of any other resource, and it adds
#     no new credential or mount: it reads the same cluster-profile credential
#     the job already uses for this VPC.
#   * It does need the ec2:DescribeTags action. The job's existing
#     ec2:CreateTags use on this VPC does not by itself grant that action, so
#     if the cluster-profile policy omits it the call is simply denied, both
#     tag states stay "unavailable", and nothing else changes.
#
# Alongside those tag verdicts it records whether the subnets the cluster was
# actually created with were known at this point in the job. That part is a
# purely local read of handoffs the job already produced: it adds no API call,
# no credential and no permission. The subnet sections below name the exact
# files, their format and the consumer that reads them.
#
# What the result does and does not prove. The tag verdicts come from one
# describe-tags query scoped to the single VPC in ${SHARED_DIR}/vpc_id and to
# at most the two expected "kubernetes.io/cluster/<name>" keys, and each key is
# then matched together with its expected value. "absent" therefore means that
# key/value pair was not on that VPC; the key may still be present carrying a
# different value. It is not evidence that the VPC carries no tags, and the tag
# state of the subnets is never read at all. The subnet evidence is about which
# identifiers were handed off, not about how those subnets are tagged. The two
# kinds of evidence are gathered independently, so each stays usable when the
# other is unavailable; only the vpc_info.json cross-check additionally needs
# the ${SHARED_DIR}/vpc_id handoff that the tag query uses.
#
# Only fixed states from a closed set, plus one bounded count, are emitted.
# Identifiers, tag keys, tag values, command stderr and raw API output never
# reach the log or the artifact; "unavailable" (could not be determined) is
# reported distinctly from "absent" (determined to be missing).

set -o nounset
set -o pipefail

# Bound every external call so a hung API cannot delay teardown. KILL_AFTER
# escalates to SIGKILL so the bound holds even if a client ignores SIGTERM.
readonly KILL_AFTER=10
readonly OC_TIMEOUT=60
readonly OC_REQUEST_TIMEOUT=30s
readonly AWS_TIMEOUT=60
readonly AWS_CONNECT_TIMEOUT=10
readonly AWS_READ_TIMEOUT=30
export AWS_MAX_ATTEMPTS=2
export AWS_RETRY_MODE=standard

readonly TAG_PREFIX="kubernetes.io/cluster/"
readonly GUEST_TAG_VALUE="owned"
readonly CI_TAG_VALUE="shared"

work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT

# Final redaction guard: only members of the closed state set can ever be
# printed or written, so no identifier or API text can escape through a state
# variable even if an upstream step behaves unexpectedly.
sanitize_state() {
  case "${1:-}" in
    available | unavailable | match | differ | present | absent) printf '%s' "${1}" ;;
    *) printf '%s' "unavailable" ;;
  esac
}

# The count companion of sanitize_state: the only non-state value emitted is a
# small cardinality, so anything that is not a short decimal number is replaced
# by 0 rather than printed. An identifier can therefore never escape through
# the count either, and the count is always valid JSON.
sanitize_count() {
  case "${1:-}" in
    "" | *[!0-9]*) printf '%s' "0" ;;
    *) [[ "${#1}" -le 3 ]] && printf '%s' "$((10#${1}))" || printf '%s' "0" ;;
  esac
}

# Echoes nothing when the file is missing, empty or unreadable.
read_handoff() {
  local path="${1}"
  [[ -s "${path}" ]] || return 0
  head -n 1 "${path}" 2>/dev/null | tr -d '[:space:]'
}

# Reject anything that is not a plausible identifier before it is used to build
# an AWS filter, so malformed handoff content is reported as unavailable rather
# than being sent to the API.
valid_name() {
  [[ "${1:-}" =~ ^[a-zA-Z0-9][-a-zA-Z0-9]{0,62}$ ]]
}

valid_vpc_id() {
  [[ "${1:-}" =~ ^vpc-[0-9a-f]{8,17}$ ]]
}

valid_subnet_id() {
  [[ "${1:-}" =~ ^subnet-[0-9a-f]{8,17}$ ]]
}

shared_dir="${SHARED_DIR:-}"

# --- CI infrastructure identifier handoff -----------------------------------
ci_infra_id="$(read_handoff "${shared_dir}/infra_id")"
valid_name "${ci_infra_id}" || ci_infra_id=""
ci_infra_id_state="unavailable"
[[ -n "${ci_infra_id}" ]] && ci_infra_id_state="available"

# --- Guest cluster Infrastructure name --------------------------------------
guest_infra_name=""
guest_kubeconfig="${shared_dir}/kubeconfig"
if [[ -s "${guest_kubeconfig}" ]]; then
  guest_infra_name="$(timeout -k "${KILL_AFTER}" "${OC_TIMEOUT}" oc \
    --kubeconfig="${guest_kubeconfig}" \
    --request-timeout="${OC_REQUEST_TIMEOUT}" \
    get infrastructure cluster \
    -o jsonpath='{.status.infrastructureName}' 2>/dev/null | tr -d '[:space:]')" ||
    guest_infra_name=""
fi
valid_name "${guest_infra_name}" || guest_infra_name=""
guest_infra_name_state="unavailable"
[[ -n "${guest_infra_name}" ]] && guest_infra_name_state="available"

# --- Equality of the two names ----------------------------------------------
infra_name_match="unavailable"
if [[ -n "${guest_infra_name}" && -n "${ci_infra_id}" ]]; then
  if [[ "${guest_infra_name}" == "${ci_infra_id}" ]]; then
    infra_name_match="match"
  else
    infra_name_match="differ"
  fi
fi

# --- Tags on the known job-provisioned VPC ----------------------------------
vpc_id="$(read_handoff "${shared_dir}/vpc_id")"
valid_vpc_id "${vpc_id}" || vpc_id=""
vpc_id_state="unavailable"
[[ -n "${vpc_id}" ]] && vpc_id_state="available"

guest_owned_tag="unavailable"
ci_shared_tag="unavailable"

guest_tag_key=""
ci_tag_key=""
[[ -n "${guest_infra_name}" ]] && guest_tag_key="${TAG_PREFIX}${guest_infra_name}"
[[ -n "${ci_infra_id}" ]] && ci_tag_key="${TAG_PREFIX}${ci_infra_id}"

tag_key_filter=""
if [[ -n "${guest_tag_key}" && -n "${ci_tag_key}" && "${guest_tag_key}" != "${ci_tag_key}" ]]; then
  tag_key_filter="${guest_tag_key},${ci_tag_key}"
else
  tag_key_filter="${guest_tag_key:-${ci_tag_key}}"
fi

# Accepts the response only if it is exactly one complete JSON document whose
# .Tags is an array of well-formed {Key,Value} string entries.
#
# This gate has to exist separately from the match below: a valid JSON document
# of the wrong shape ({}, {"Tags":null}, {"Tags":"x"}, an entry with no Value)
# makes the match simply find nothing, which is indistinguishable from a real
# miss. Without the gate every one of those shapes would be reported as a tag
# that is genuinely absent.
#
# A response carrying NextToken is truncated: a tag that is not on this page
# has not been shown to be missing, so it is rejected for the same reason. The
# query is scoped to one VPC and at most two keys and runs with --no-paginate,
# so a complete answer always fits one page in practice.
#
# Entries may carry extra fields (ResourceId, ResourceType) and the document
# may carry other top-level fields; only the parts that are relied on are
# constrained, so real responses are not rejected. An empty .Tags array is well
# formed and deliberately accepted, because that is what a VPC carrying neither
# tag actually returns.
response_is_well_formed() {
  [[ -s "${work_dir}/tags.json" ]] || return 1
  # -s collects the whole stream into one array, so its length is the number of
  # JSON documents the response contained.
  jq -e -s '
    length == 1
    and (.[0] | type) == "object"
    and (.[0] | has("NextToken") | not)
    and (.[0].Tags | type) == "array"
    and (.[0].Tags | all(
          (type) == "object"
          and (.Key | type) == "string"
          and (.Value | type) == "string"))' \
    "${work_dir}/tags.json" >/dev/null 2>&1
}

# Reports present/absent for one expected key/value pair without ever emitting
# the key, the value or any part of the API response. Only called once the
# response has been accepted as well-formed, so .Tags is known to be an array
# and non-optional iteration is safe.
#
# Only jq's "predicate was false" status may be reported as "absent". Any other
# failure (jq missing from the image, an unexpected runtime error) means
# nothing was determined and must stay "unavailable", so a lookup that did not
# happen is never recorded as a tag that is missing.
tag_state() {
  local key="${1}" value="${2}" status=0
  jq -e --arg k "${key}" --arg v "${value}" \
    'any(.Tags[]; .Key == $k and .Value == $v)' \
    "${work_dir}/tags.json" >/dev/null 2>&1 || status=$?
  case "${status}" in
    0) printf '%s' "present" ;;
    1) printf '%s' "absent" ;;
    *) printf '%s' "unavailable" ;;
  esac
}

if [[ -n "${vpc_id}" && -n "${tag_key_filter}" ]]; then
  export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR:-}/.awscred"
  region="${REGION:-${LEASED_RESOURCE:-}}"

  # One read-only CLI invocation, scoped to this VPC and to the two expected
  # tag keys. describe-tags is a paginated operation that the CLI would
  # otherwise walk to completion, so --no-paginate holds the invocation to a
  # single scoped request; a truncated answer is then rejected above rather
  # than mistaken for a complete one. The client may still retry that same
  # request up to AWS_MAX_ATTEMPTS times, and the timeout bounds the
  # invocation regardless. stderr is discarded so credential or endpoint
  # detail cannot land in the build log.
  if [[ -n "${region}" ]] && timeout -k "${KILL_AFTER}" "${AWS_TIMEOUT}" aws \
    --region "${region}" \
    --cli-connect-timeout "${AWS_CONNECT_TIMEOUT}" \
    --cli-read-timeout "${AWS_READ_TIMEOUT}" \
    ec2 describe-tags \
    --filters "Name=resource-id,Values=${vpc_id}" "Name=key,Values=${tag_key_filter}" \
    --no-paginate --output json >"${work_dir}/tags.json" 2>/dev/null &&
    response_is_well_formed; then
    [[ -n "${guest_tag_key}" ]] && guest_owned_tag="$(tag_state "${guest_tag_key}" "${GUEST_TAG_VALUE}")"
    [[ -n "${ci_tag_key}" ]] && ci_shared_tag="$(tag_state "${ci_tag_key}" "${CI_TAG_VALUE}")"
  fi
fi

# --- Subnet identifiers the cluster was created with ------------------------
#
# With ENABLE_BYOVPC=true, which rosa-aws-sts-hcp-provision-nightly sets for
# this workflow, rosa-cluster-provision builds the cluster's "--subnet-ids"
# argument from the two handoffs this workflow's VPC provisioning step
# (aws-provision-vpc-shared) writes: ${SHARED_DIR}/public_subnet_ids and
# ${SHARED_DIR}/private_subnet_ids. Each holds one bracketed, single-quoted
# list on a single line, for example
#   ['subnet-0aaaaaaaaaaaaaaaa','subnet-0bbbbbbbbbbbbbbbb']
# which the consumer flattens with tr -d "[']" before passing it to the CLI.
#
# Which of the two lists is passed depends on rosa-cluster-provision's internal
# PRIVATE_SUBNET_ONLY, which is not a step parameter: it is turned on only by
# PRIVATE_LINK or PRIVATE_DEFAULT_INGRESS. Neither is set anywhere in this
# workflow, so both lists are passed and the cluster's subnet set is their
# union. A job that set either one would narrow the cluster to the private
# list, and the union recorded here would then be a superset.
#
# Recording that the set was known, together with the tag verdicts above,
# separates "the subnets the cluster was created with were known here and the
# expected guest "owned" tag was not on the VPC" from "the subnets were never
# established in the first place". Only presence and a count leave this step;
# the identifiers themselves are read and compared internally and are never
# logged or written.

# Parses one subnet-list handoff into newline-separated identifiers on stdout.
#
# Returns non-zero, having printed nothing, when the file is missing, empty, or
# holds any token that is not a well-formed subnet identifier. A list that is
# only partly understood is not the handed-off set, so it is reported as
# undetermined instead of as a smaller set than the cluster actually received.
parse_subnet_handoff() {
  local path="${1}" raw token
  [[ -s "${path}" ]] || return 1
  # Redirected because an unreadable file would otherwise put the handoff path
  # into the build log, which the redaction contract above rules out.
  { raw="$(<"${path}")"; } 2>/dev/null || return 1
  # Strip the list punctuation the producer writes: the same "[", "]" and "'"
  # the consumer removes, plus whitespace and double quotes, leaving a bare
  # comma-separated sequence.
  raw="${raw//[[:space:]]/}"
  raw="${raw//\[/}"
  raw="${raw//\]/}"
  raw="${raw//\'/}"
  raw="${raw//\"/}"
  [[ -n "${raw}" ]] || return 1
  # An empty field anywhere means the list was not written as expected.
  [[ "${raw}" == ,* || "${raw}" == *, || "${raw}" == *,,* ]] && return 1
  local -a ids=()
  IFS=',' read -r -a ids <<<"${raw}" || return 1
  for token in "${ids[@]}"; do
    valid_subnet_id "${token}" || return 1
  done
  printf '%s\n' "${ids[@]}"
}

public_subnet_ids=""
public_subnet_handoff="unavailable"
if public_subnet_ids="$(parse_subnet_handoff "${shared_dir}/public_subnet_ids")"; then
  public_subnet_handoff="available"
else
  public_subnet_ids=""
fi

private_subnet_ids=""
private_subnet_handoff="unavailable"
if private_subnet_ids="$(parse_subnet_handoff "${shared_dir}/private_subnet_ids")"; then
  private_subnet_handoff="available"
else
  private_subnet_ids=""
fi

# The identifiers reach "--subnet-ids" as one list. The two lists are disjoint
# as aws-provision-vpc-shared writes them, but the evidence is the deduplicated
# union so that a repeated identifier could not inflate the count.
cluster_subnet_ids="$(printf '%s\n%s\n' "${public_subnet_ids}" "${private_subnet_ids}" |
  sed '/^$/d' | sort -u)"

cluster_subnet_count=0
if [[ -n "${cluster_subnet_ids}" ]]; then
  cluster_subnet_count="$(printf '%s\n' "${cluster_subnet_ids}" | wc -l | tr -d '[:space:]')"
fi
# Sanitized here rather than only at the emit step, so the state below is
# derived from the same number that is reported: a count the guard rejects
# leaves the set undetermined instead of pairing "available" with "0".
cluster_subnet_count="$(sanitize_count "${cluster_subnet_count}")"

# "available" means the complete set is known: both handoffs were accepted and
# the union is non-empty. When either handoff was rejected the count still
# reports what was resolved, but it is a lower bound rather than the set.
cluster_subnet_handoff="unavailable"
if [[ "${public_subnet_handoff}" == "available" &&
  "${private_subnet_handoff}" == "available" &&
  "${cluster_subnet_count}" -gt 0 ]]; then
  cluster_subnet_handoff="available"
fi

# --- Cross-check against the VPC metadata handoff ---------------------------
#
# aws-provision-vpc-shared also writes ${SHARED_DIR}/vpc_info.json, its own
# record of the VPC it created and of that VPC's subnets, in the shape
#   {"vpc_id": "vpc-...",
#    "subnets": [{"az": "...", "ids": [{"private": "subnet-...",
#                                       "public": "subnet-..."}]}]}
# Because the step that created these resources writes it when it completes,
# the handed-off subnets can be checked against the job's VPC locally, with no
# lookup of any kind. It is written after the subnet handoffs, so a
# provisioning failure in between can leave the handoffs present and this file
# absent; that is reported as "unavailable" like any other missing input. The
# check only confirms what provisioning recorded; it is not an observation of
# live cloud state, and "match" means every handed-off identifier is one of
# that VPC's subnets, not that the two sets are equal.
vpc_info_is_well_formed() {
  # -s collects the whole file into one array, so its length is the number of
  # JSON documents it contained. Only the parts relied on below are
  # constrained, so extra fields do not cause a rejection.
  jq -e -s '
    length == 1
    and (.[0] | type) == "object"
    and (.[0].vpc_id | type) == "string"
    and (.[0].subnets | type) == "array"
    and (.[0].subnets | all(
          (type) == "object"
          and (.ids | type) == "array"
          and (.ids | all(
                (type) == "object"
                and ([.[]] | all((type) == "string"))))))' \
    "${1}" >/dev/null 2>&1
}

vpc_metadata_identifier_match="unavailable"
cluster_subnets_in_job_vpc="unavailable"

vpc_info_path="${shared_dir}/vpc_info.json"
if [[ -s "${vpc_info_path}" ]] && vpc_info_is_well_formed "${vpc_info_path}"; then
  # -s here too, so the gate's "exactly one document" clause is what decides
  # whether this file is read at all, rather than the first document of a
  # multi-document file being silently used.
  metadata_vpc_id="$(jq -r -s '.[0].vpc_id' "${vpc_info_path}" 2>/dev/null | tr -d '[:space:]')"
  valid_vpc_id "${metadata_vpc_id}" || metadata_vpc_id=""

  if [[ -n "${metadata_vpc_id}" && -n "${vpc_id}" ]]; then
    if [[ "${metadata_vpc_id}" == "${vpc_id}" ]]; then
      vpc_metadata_identifier_match="match"
    else
      vpc_metadata_identifier_match="differ"
    fi
  fi

  # Membership is only meaningful when the metadata describes the same VPC the
  # tag query was scoped to and the full handed-off set is known. If the two
  # handoffs name different VPCs the metadata cannot confirm or refute
  # membership, so the verdict stays "unavailable" and the disagreement is
  # reported through vpc_metadata_identifier_match instead.
  if [[ "${vpc_metadata_identifier_match}" == "match" &&
    "${cluster_subnet_handoff}" == "available" ]]; then
    metadata_subnet_ids="$(jq -r -s '[.[0].subnets[].ids[] | .[]] | .[]' \
      "${vpc_info_path}" 2>/dev/null)"
    metadata_expected_count="$(jq -r -s '[.[0].subnets[].ids[] | .[]] | length' \
      "${vpc_info_path}" 2>/dev/null)"
    metadata_usable=1
    [[ -n "${metadata_subnet_ids}" ]] || metadata_usable=0
    while IFS= read -r subnet_id; do
      [[ -n "${subnet_id}" ]] || continue
      valid_subnet_id "${subnet_id}" || {
        metadata_usable=0
        break
      }
    done <<<"${metadata_subnet_ids}"
    # The gate constrains the entries' types, not their contents, so a value
    # holding an embedded newline would arrive here as two lines that both look
    # like identifiers. Requiring the line count to equal the entry count rules
    # that out, and makes the line-oriented comparison below sound.
    if [[ "${metadata_usable}" -eq 1 ]] &&
      [[ "$(printf '%s\n' "${metadata_subnet_ids}" | wc -l | tr -d '[:space:]')" != "${metadata_expected_count}" ]]; then
      metadata_usable=0
    fi

    if [[ "${metadata_usable}" -eq 1 ]]; then
      cluster_subnets_in_job_vpc="match"
      while IFS= read -r subnet_id; do
        grep -Fqx -- "${subnet_id}" <<<"${metadata_subnet_ids}" || {
          cluster_subnets_in_job_vpc="differ"
          break
        }
      done <<<"${cluster_subnet_ids}"
    fi
  fi
fi

# --- Emit fixed states only --------------------------------------------------
guest_infra_name_state="$(sanitize_state "${guest_infra_name_state}")"
ci_infra_id_state="$(sanitize_state "${ci_infra_id_state}")"
vpc_id_state="$(sanitize_state "${vpc_id_state}")"
infra_name_match="$(sanitize_state "${infra_name_match}")"
guest_owned_tag="$(sanitize_state "${guest_owned_tag}")"
ci_shared_tag="$(sanitize_state "${ci_shared_tag}")"
public_subnet_handoff="$(sanitize_state "${public_subnet_handoff}")"
private_subnet_handoff="$(sanitize_state "${private_subnet_handoff}")"
cluster_subnet_handoff="$(sanitize_state "${cluster_subnet_handoff}")"
cluster_subnet_count="$(sanitize_count "${cluster_subnet_count}")"
vpc_metadata_identifier_match="$(sanitize_state "${vpc_metadata_identifier_match}")"
cluster_subnets_in_job_vpc="$(sanitize_state "${cluster_subnets_in_job_vpc}")"

echo "guest_infrastructure_name: ${guest_infra_name_state}"
echo "ci_infrastructure_identifier: ${ci_infra_id_state}"
echo "vpc_identifier: ${vpc_id_state}"
echo "infrastructure_name_match: ${infra_name_match}"
echo "guest_owned_cluster_tag: ${guest_owned_tag}"
echo "ci_shared_cluster_tag: ${ci_shared_tag}"
echo "public_subnet_handoff: ${public_subnet_handoff}"
echo "private_subnet_handoff: ${private_subnet_handoff}"
echo "cluster_subnet_handoff: ${cluster_subnet_handoff}"
echo "cluster_subnet_count: ${cluster_subnet_count}"
echo "vpc_metadata_identifier_match: ${vpc_metadata_identifier_match}"
echo "cluster_subnets_in_job_vpc: ${cluster_subnets_in_job_vpc}"

if [[ -n "${ARTIFACT_DIR:-}" && -d "${ARTIFACT_DIR}" ]]; then
  cat >"${ARTIFACT_DIR}/hcp-vpc-tag-evidence.json" <<EOF
{
  "schema_version": 1,
  "guest_infrastructure_name": "${guest_infra_name_state}",
  "ci_infrastructure_identifier": "${ci_infra_id_state}",
  "vpc_identifier": "${vpc_id_state}",
  "infrastructure_name_match": "${infra_name_match}",
  "guest_owned_cluster_tag": "${guest_owned_tag}",
  "ci_shared_cluster_tag": "${ci_shared_tag}",
  "public_subnet_handoff": "${public_subnet_handoff}",
  "private_subnet_handoff": "${private_subnet_handoff}",
  "cluster_subnet_handoff": "${cluster_subnet_handoff}",
  "cluster_subnet_count": ${cluster_subnet_count},
  "vpc_metadata_identifier_match": "${vpc_metadata_identifier_match}",
  "cluster_subnets_in_job_vpc": "${cluster_subnets_in_job_vpc}"
}
EOF
fi

# Always succeed: this step is observational and must not influence the
# conformance verdict or block teardown.
exit 0
