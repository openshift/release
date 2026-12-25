#!/bin/bash

# Publishes a small, bounded, structured projection of LoadBalancer Service
# reconciliation/readiness and aggregated API discovery readiness from the ROSA
# HCP *guest* cluster, so a failed conformance run has machine-readable evidence
# for the two failure modes that most often produce mass Services/aggregated-API
# test failures.
#
# Privacy contract (see the ref documentation for the full statement):
#   - Only fixed category keys and non-negative integer counts are written.
#   - The only string values ever written are the tri-state words
#     (observed/missing/unavailable) and condition statuses (True/False/Unknown).
#   - No object names, namespaces, hostnames, IPs, ARNs, cluster or account
#     identifiers, event messages, condition messages or raw API objects are
#     written to the artifact or to the step log.
#   - A privacy guard re-validates the artifact before the step exits and
#     replaces it with a status-only document if validation fails.

set -o nounset
set -o pipefail
# Deliberately no `errexit`: this step must always exit 0. `best_effort: true`
# is inert unless the consuming test sets `allow_best_effort_post_steps`, which
# rosa-aws-hcp-conformance does not, so exiting 0 is the only guarantee that
# this diagnostic can never change the conformance result.

SCHEMA="rosa-hcp-lb-readiness/v1"
SCOPE_NOTE="Single snapshot taken after the conformance suite finished. It counts only objects that still existed at that moment; it recovers neither objects already deleted nor events emitted while the suite was running, and it is not a time series. The LoadBalancer Services that conformance creates in per-test namespaces are normally deleted by the test framework before this point, so any non_platform count here is a leftover, such as a namespace still terminating or a Service still held by its cloud-provider finalizer."

OUT_FILE=""

log() {
  echo "[hcp-lb-readiness] $*"
}

# Installed before anything that could fail, so that even an unset ARTIFACT_DIR
# under `nounset` leaves this step exiting 0.
finish() {
  # Never publish an empty file: every writer below truncates before it writes,
  # so if the last one failed (for example jq is missing from the image) the
  # artifact would be zero bytes, which a consumer would read as malformed
  # JSON rather than as "no data".
  if [[ -n "${OUT_FILE}" && -f "${OUT_FILE}" && ! -s "${OUT_FILE}" ]]; then
    rm -f -- "${OUT_FILE}"
  fi
  if [[ -n "${OUT_FILE}" && -s "${OUT_FILE}" ]]; then
    log "Wrote ${OUT_FILE##*/}"
  else
    log "No projection artifact was written."
  fi
  exit 0
}
trap finish EXIT

if [[ -z "${ARTIFACT_DIR:-}" ]]; then
  log "ERROR: ARTIFACT_DIR is not set; nothing will be published."
  exit 0
fi
OUT_DIR="${ARTIFACT_DIR}/lb-readiness"
if ! mkdir -p "${OUT_DIR}" 2>/dev/null; then
  log "ERROR: could not create the output directory; nothing will be published."
  exit 0
fi
OUT_FILE="${OUT_DIR}/hcp-lb-readiness.json"

# ---- guest cluster access ---------------------------------------------------
#
# Never rely on the ambient ${KUBECONFIG}. ci-operator points it at a copy of
# ${SHARED_DIR}/kubeconfig, but when that file is absent `oc` falls back to the
# in-cluster CI service account, so the queries would be aimed at the build
# farm rather than at the cluster under test. Pinning the guest kubeconfig
# keeps the step on the intended cluster and keeps a missing kubeconfig
# classified as "unavailable" instead of silently answering about something
# else.
GUEST_KUBECONFIG=""
for candidate in "${SHARED_DIR:-}/kubeconfig" "${SHARED_DIR:-}/guest-kubeconfig"; do
  if [[ -s "${candidate}" ]]; then
    GUEST_KUBECONFIG="${candidate}"
    break
  fi
done

REQUEST_TIMEOUT="${LB_READINESS_REQUEST_TIMEOUT:-30s}"

# fetch <destination-file> <oc get arguments...>
# Prints exactly one of: observed | missing | unavailable
#   observed    - the query succeeded; the destination file holds the response.
#   missing     - the server answered, but the resource type or object is absent.
#   unavailable - the query could not be completed (no kubeconfig, no oc,
#                 API unreachable, timeout, forbidden, ...).
fetch() {
  local dest="$1"
  shift
  local errfile
  if [[ -z "${GUEST_KUBECONFIG}" ]] || ! command -v oc >/dev/null 2>&1; then
    printf 'unavailable'
    return 0
  fi
  errfile="$(mktemp)" || { printf 'unavailable'; return 0; }
  if oc --kubeconfig="${GUEST_KUBECONFIG}" --request-timeout="${REQUEST_TIMEOUT}" \
       get "$@" -o json >"${dest}" 2>"${errfile}"; then
    rm -f -- "${errfile}"
    printf 'observed'
    return 0
  fi
  # Classify from the error text only; the text itself is never published.
  if grep -qiE 'not found|doesn.t have a resource type|could not find the requested resource' "${errfile}"; then
    rm -f -- "${errfile}"
    printf 'missing'
    return 0
  fi
  rm -f -- "${errfile}"
  printf 'unavailable'
}

LB_PROJECTION_JQ='
def ns_scope($ns):
  if $ns == "default" or ($ns | startswith("openshift-")) or ($ns | startswith("kube-"))
  then "platform" else "non_platform" end;
def addr_kind($ing):
  if ($ing | length) == 0 then "none"
  elif any($ing[]; (.hostname // "") != "") then "hostname"
  elif any($ing[]; (.ip // "") != "") then "ip"
  else "unspecified" end;
def etp($v):
  if $v == "Cluster" or $v == "Local" then $v else "unset" end;
[ (.items // [])[]
  | select(.spec.type == "LoadBalancer")
  | { scope: ns_scope(.metadata.namespace // ""),
      ready: (((.status.loadBalancer.ingress // []) | length) > 0),
      addr:  addr_kind(.status.loadBalancer.ingress // []),
      etp:   etp(.spec.externalTrafficPolicy // "") }
] as $lb
| {
    status: "observed",
    total: ($lb | length),
    by_readiness: {
      provisioned: ([ $lb[] | select(.ready) ] | length),
      pending:     ([ $lb[] | select(.ready | not) ] | length)
    },
    by_namespace_scope: {
      platform:     ([ $lb[] | select(.scope == "platform") ] | length),
      non_platform: ([ $lb[] | select(.scope == "non_platform") ] | length)
    },
    pending_by_namespace_scope: {
      platform:     ([ $lb[] | select((.ready | not) and .scope == "platform") ] | length),
      non_platform: ([ $lb[] | select((.ready | not) and .scope == "non_platform") ] | length)
    },
    by_ingress_address_kind: {
      hostname:    ([ $lb[] | select(.addr == "hostname") ] | length),
      ip:          ([ $lb[] | select(.addr == "ip") ] | length),
      unspecified: ([ $lb[] | select(.addr == "unspecified") ] | length),
      none:        ([ $lb[] | select(.addr == "none") ] | length)
    },
    by_external_traffic_policy: {
      Cluster: ([ $lb[] | select(.etp == "Cluster") ] | length),
      Local:   ([ $lb[] | select(.etp == "Local") ] | length),
      unset:   ([ $lb[] | select(.etp == "unset") ] | length)
    }
  }
'

CO_PROJECTION_JQ='
def cstatus($t):
  ( [ (.status.conditions // [])[] | select(.type == $t) | .status ] | first ) // "Unknown"
  | if . == "True" or . == "False" then . else "Unknown" end;
{
  status: "observed",
  conditions: {
    Available:   cstatus("Available"),
    Progressing: cstatus("Progressing"),
    Degraded:    cstatus("Degraded"),
    Upgradeable: cstatus("Upgradeable")
  }
}
'

# The reason allowlist mirrors every Available-condition reason set by
# kube-aggregator (staging/src/k8s.io/kube-aggregator/pkg/controllers/status/
# {local/local_available_controller.go,remote/remote_available_controller.go}
# and pkg/apis/apiregistration/v1/helper/helpers.go). Anything else, including
# reasons added by future releases, is counted as "other" and never written
# through verbatim.
API_PROJECTION_JQ='
def known_reasons:
  ["Local","Passed","ServiceNotFound","ServiceAccessError","ServicePortError",
   "EndpointsAccessError","EndpointsNotFound","MissingEndpoints","FailedDiscoveryCheck"];
def reason_keys: known_reasons + ["other"];
def bucket($r):
  if (known_reasons | index($r)) != null then $r else "other" end;
def avail($s):
  if $s == "True" or $s == "False" then $s else "Unknown" end;
def cond_field($f):
  ( [ (.status.conditions // [])[] | select(.type == "Available") | .[$f] ] | first );
[ (.items // [])[] ] as $all
| [ $all[] | select((.spec.service // null) != null) ] as $agg
| [ $agg[]
    | { a: avail( cond_field("status") // "Unknown" ),
        r: bucket( cond_field("reason") // "other" ) }
  ] as $rows
| {
    status: "observed",
    total: ($all | length),
    local: (($all | length) - ($agg | length)),
    aggregated: ($agg | length),
    aggregated_by_availability: {
      "True":    ([ $rows[] | select(.a == "True") ] | length),
      "False":   ([ $rows[] | select(.a == "False") ] | length),
      "Unknown": ([ $rows[] | select(.a == "Unknown") ] | length)
    },
    aggregated_unavailable_by_reason:
      ( reduce ( $rows[] | select(.a != "True") | .r ) as $r
          ( (reason_keys | map({key: ., value: 0}) | from_entries); .[$r] += 1 ) )
  }
'

# BEGIN privacy-guard-jq (extracted verbatim by
# hack/tests/rosa-gather-hcp-lb-readiness_test.sh -- keep the sentinels)
PRIVACY_GUARD_JQ='
def allowed_keys:
  ["schema","scope_note","load_balancer_services","ingress_cluster_operator",
   "aggregated_api_discovery","status","total","by_readiness","provisioned",
   "pending","by_namespace_scope","platform","non_platform",
   "pending_by_namespace_scope","by_ingress_address_kind","hostname","ip",
   "unspecified","none","by_external_traffic_policy","Cluster","Local","unset",
   "conditions","Available","Progressing","Degraded","Upgradeable","local",
   "aggregated","aggregated_by_availability","True","False","Unknown",
   "aggregated_unavailable_by_reason","Passed","ServiceNotFound",
   "ServiceAccessError","ServicePortError","EndpointsAccessError",
   "EndpointsNotFound","MissingEndpoints","FailedDiscoveryCheck","other"];
def allowed_strings:
  ["observed","missing","unavailable","True","False","Unknown"];
# Paths are compared with explicit equality and every index() argument is
# bound to a variable first: jq index() treats an array argument as a
# subsequence to find, and inside `allowed_keys | index(.)` the `.` would be
# allowed_keys itself rather than the key under test.
def is_exempt($p): $p == ["schema"] or $p == ["scope_note"];
# paths(scalars) drops null and false leaves, so select on the type instead.
def leaf_paths: [paths(type != "object" and type != "array")];
. as $root
| (.schema == $schema)
  and (.scope_note == $note)
  and ( all( ([paths] | flatten | map(select(type == "string")) | unique)[];
             . as $k | (allowed_keys | index($k)) != null ) )
  and ( all( leaf_paths[];
             . as $p
             | if is_exempt($p) then true
               else ($root | getpath($p)) as $v
                 | if ($v | type) == "number"
                   then (($v | floor) == $v) and ($v >= 0)
                   elif ($v | type) == "string"
                   then (allowed_strings | index($v)) != null
                   else false
                   end
               end ) )
'
# END privacy-guard-jq

# section <projection-jq> <status> <raw-json-file>
# Emits the section object. Non-observed sections carry only their status so a
# reader can never mistake "could not look" or "does not exist" for "zero".
section() {
  local program="$1" status="$2" raw="$3"
  if [[ "${status}" != "observed" ]]; then
    jq -n --arg s "${status}" '{status: $s}'
    return 0
  fi
  if ! jq -e "${program}" "${raw}" 2>/dev/null; then
    jq -n '{status: "unavailable"}'
  fi
}

if [[ -z "${GUEST_KUBECONFIG}" ]]; then
  log "No guest cluster kubeconfig in SHARED_DIR; every section is reported as unavailable."
else
  log "Projecting guest cluster LoadBalancer and aggregated API readiness."
fi

# Responses are staged in a private scratch directory, never under
# ${ARTIFACT_DIR}: they are raw API objects and must not be published. If the
# scratch directory cannot be created, report every section as unavailable
# rather than falling back to a shared path such as /tmp, which a later
# `rm -rf` would then wipe along with ${SHARED_DIR} and ${ARTIFACT_DIR}.
WORK_DIR=""
SVC_RAW=""
CO_RAW=""
API_RAW=""
SVC_STATUS="unavailable"
CO_STATUS="unavailable"
API_STATUS="unavailable"

if WORK_DIR="$(mktemp -d /tmp/hcp-lb-readiness.XXXXXX)" && [[ -d "${WORK_DIR}" ]]; then
  SVC_RAW="${WORK_DIR}/services.json"
  CO_RAW="${WORK_DIR}/ingress-co.json"
  API_RAW="${WORK_DIR}/apiservices.json"

  SVC_STATUS="$(fetch "${SVC_RAW}" services --all-namespaces)"
  CO_STATUS="$(fetch "${CO_RAW}" clusteroperators.config.openshift.io ingress)"
  API_STATUS="$(fetch "${API_RAW}" apiservices.apiregistration.k8s.io)"
else
  WORK_DIR=""
  log "ERROR: could not create a scratch directory; every section is unavailable."
fi

log "Query results: services=${SVC_STATUS} ingress-clusteroperator=${CO_STATUS} apiservices=${API_STATUS}"

UNAVAILABLE_SECTION='{"status":"unavailable"}'
LB_SECTION="$(section "${LB_PROJECTION_JQ}" "${SVC_STATUS}" "${SVC_RAW}")"
CO_SECTION="$(section "${CO_PROJECTION_JQ}" "${CO_STATUS}" "${CO_RAW}")"
API_SECTION="$(section "${API_PROJECTION_JQ}" "${API_STATUS}" "${API_RAW}")"
# An empty value means jq itself could not run; fall back rather than emit "".
[[ -n "${LB_SECTION}" ]] || LB_SECTION="${UNAVAILABLE_SECTION}"
[[ -n "${CO_SECTION}" ]] || CO_SECTION="${UNAVAILABLE_SECTION}"
[[ -n "${API_SECTION}" ]] || API_SECTION="${UNAVAILABLE_SECTION}"

if [[ -n "${WORK_DIR}" ]]; then
  rm -rf -- "${WORK_DIR}"
fi

if ! jq -n \
    --arg schema "${SCHEMA}" \
    --arg note "${SCOPE_NOTE}" \
    --argjson lb "${LB_SECTION}" \
    --argjson co "${CO_SECTION}" \
    --argjson api "${API_SECTION}" \
    '{schema: $schema,
      scope_note: $note,
      load_balancer_services: $lb,
      ingress_cluster_operator: $co,
      aggregated_api_discovery: $api}' >"${OUT_FILE}" 2>/dev/null; then
  log "ERROR: could not compose the projection; writing a status-only document."
  jq -n --arg schema "${SCHEMA}" --arg note "${SCOPE_NOTE}" \
    '{schema: $schema,
      scope_note: $note,
      load_balancer_services: {status: "unavailable"},
      ingress_cluster_operator: {status: "unavailable"},
      aggregated_api_discovery: {status: "unavailable"}}' >"${OUT_FILE}" 2>/dev/null || true
fi

# ---- privacy guard ----------------------------------------------------------
# Defence in depth: the projections above emit only counts and fixed words, so
# this should never fire. If a future edit lets anything else through, suppress
# the artifact rather than publish it.
if ! jq -e --arg schema "${SCHEMA}" --arg note "${SCOPE_NOTE}" \
     "${PRIVACY_GUARD_JQ}" "${OUT_FILE}" >/dev/null 2>&1; then
  log "ERROR: privacy guard rejected the projection; suppressing its contents."
  jq -n --arg schema "${SCHEMA}" --arg note "${SCOPE_NOTE}" \
    '{schema: $schema,
      scope_note: $note,
      load_balancer_services: {status: "unavailable"},
      ingress_cluster_operator: {status: "unavailable"},
      aggregated_api_discovery: {status: "unavailable"}}' >"${OUT_FILE}" 2>/dev/null || true
fi

chmod 0644 "${OUT_FILE}" 2>/dev/null || true
