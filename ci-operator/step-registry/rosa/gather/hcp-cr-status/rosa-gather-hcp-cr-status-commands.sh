#!/bin/bash
set -o nounset
set -o pipefail
# Do NOT set -o errexit: this script must always exit 0 (best_effort).

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# ---- helpers ----------------------------------------------------------------

log() {
  echo "[hcp-cr-status] $(date '+%Y-%m-%d %H:%M:%S') $*"
}

# Always exit 0 so the step never blocks job completion.
cleanup() {
  if [[ -n "${BP_LOGIN_KUBECONFIG:-}" ]]; then
    rm -f -- "${BP_LOGIN_KUBECONFIG}"
  fi
  if [[ -n "${BP_KUBECONFIG:-}" ]]; then
    rm -f -- "${BP_KUBECONFIG}"
  fi
  if [[ -d "${CR_DIR:-}" ]]; then
    if [[ "${MC_DUMP_SUCCESS_COUNT:-0}" -gt 0 ]]; then
      log "CR status collection complete: ${DUMP_SUCCESS_COUNT:-0} successful dumps (${MC_DUMP_SUCCESS_COUNT} management-cluster)."
      printf 'success: %s CR dumps collected (%s management-cluster)\n' \
        "${DUMP_SUCCESS_COUNT:-0}" "${MC_DUMP_SUCCESS_COUNT}" \
        > "${CR_DIR}/collection-status.txt"
    else
      # Never let a best-effort success mask an empty collection (ROSAENG-75227).
      local reason="${COLLECTION_REASON}"
      if [[ -z "${reason}" ]]; then
        if [[ "${DUMP_SUCCESS_COUNT:-0}" -gt 0 ]]; then
          reason="all management-cluster dumps failed (guest-only collection)"
        else
          reason="all CR dumps failed (see error output in artifact files)"
        fi
      fi
      log "CR status collection INCOMPLETE: 0 management-cluster dumps (${reason})."
      printf 'incomplete: 0 management-cluster CR dumps (%s)\n' "${reason}" \
        > "${CR_DIR}/collection-status.txt"
    fi
    log "Output files:"
    ls -lh "${CR_DIR}" 2>/dev/null || true
  fi
  exit 0
}
trap cleanup EXIT

# >>> hcp correlation helpers
# Pure helpers: they read stdin and the environment and write stdout only, so
# hack/tests/rosa-gather-hcp-cr-status-commands_test.sh extracts this block and
# exercises them directly. Keep them free of step state.

# Reads a HostedCluster list on stdin and emits "<status>\t<name>\t<namespace>"
# for the HostedCluster whose name, spec.infraID or spec.clusterID equals
# CLUSTER_ID. Status is one of unique, ambiguous or not-found; an ambiguous
# match still reports the first candidate, which keeps the namespace used by
# the pre-existing dumps unchanged, while the HostedControlPlane lookup
# requires a unique one. Exits 2 on unusable input. The cluster ID is passed
# through the environment so it is never interpolated into the program text.
read_hostedcluster_match() {
  CLUSTER_ID="${CLUSTER_ID:-}" python3 -c '
import json, os, sys

cid = os.environ.get("CLUSTER_ID", "")
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(2)
if not isinstance(data, dict):
    sys.exit(2)

matches = []
for item in data.get("items") or []:
    if not isinstance(item, dict):
        continue
    meta = item.get("metadata") or {}
    spec = item.get("spec") or {}
    if not isinstance(meta, dict) or not isinstance(spec, dict):
        continue
    name = meta.get("name") or ""
    namespace = meta.get("namespace") or ""
    if not isinstance(name, str) or not isinstance(namespace, str):
        continue
    if not name or not namespace:
        continue
    identifiers = (name, spec.get("infraID") or "", spec.get("clusterID") or "")
    if cid and cid in identifiers and (namespace, name) not in matches:
        matches.append((namespace, name))

if len(matches) == 1:
    print("unique\t%s\t%s" % (matches[0][1], matches[0][0]))
elif matches:
    print("ambiguous\t%s\t%s" % (matches[0][1], matches[0][0]))
else:
    print("not-found\t\t")
'
}

# Reads a HostedControlPlane JSON object on stdin and prints the total
# condition count on the first line, followed by one tab-separated row per
# condition, capped at HCP_CONDITION_LIMIT. Only fixed structured fields are
# emitted, each restricted to a safe character set and truncated; the
# free-form condition message is never read. Exits 2 on unusable input.
sanitize_hcp_conditions() {
  HCP_CONDITION_LIMIT="${HCP_CONDITION_LIMIT:-64}" python3 -c '
import json, os, re, sys

try:
    limit = int(os.environ.get("HCP_CONDITION_LIMIT", "64"))
except ValueError:
    limit = 64
if limit < 0:
    limit = 0

# metav1.Condition validates reason as ^[A-Za-z]([A-Za-z0-9_,:]*[A-Za-z0-9_])?$
# and type as a qualified name, so each field is held to its own alphabet
# rather than to one permissive class.
reason_unsafe = re.compile(r"[^A-Za-z0-9_,:]")
name_unsafe = re.compile(r"[^A-Za-z0-9._/-]")
stamp_unsafe = re.compile(r"[^A-Za-z0-9.:+-]")
digit_unsafe = re.compile(r"[^0-9-]")

def clean(value, pattern, maxlen):
    if value is None or isinstance(value, (dict, list)):
        return "-"
    if isinstance(value, bool):
        value = "true" if value else "false"
    text = pattern.sub("_", str(value))[:maxlen]
    return text or "-"

try:
    obj = json.load(sys.stdin)
except ValueError:
    sys.exit(2)
if not isinstance(obj, dict):
    sys.exit(2)

status = obj.get("status")
conditions = status.get("conditions") if isinstance(status, dict) else None
if not isinstance(conditions, list):
    conditions = []

rows = []
for condition in conditions:
    if not isinstance(condition, dict):
        continue
    rows.append("\t".join([
        clean(condition.get("type"), name_unsafe, 64),
        clean(condition.get("status"), name_unsafe, 16),
        clean(condition.get("reason"), reason_unsafe, 64),
        clean(condition.get("observedGeneration"), digit_unsafe, 20),
        clean(condition.get("lastTransitionTime"), stamp_unsafe, 32),
    ]))

print(len(rows))
for row in rows[:limit]:
    print(row)
'
}
# <<< hcp correlation helpers

COLLECTION_REASON=""
DUMP_SUCCESS_COUNT=0
MC_DUMP_SUCCESS_COUNT=0
BP_LOGIN_KUBECONFIG=""
BP_KUBECONFIG=""

CR_DIR="${ARTIFACT_DIR}/cr-status"
mkdir -p "${CR_DIR}"

# ---- resolve cluster ID -----------------------------------------------------

CLUSTER_ID=""
if [[ -f "${SHARED_DIR}/cluster-id" ]]; then
  CLUSTER_ID="$(cat "${SHARED_DIR}/cluster-id" | tr -d '[:space:]')"
fi
if [[ -z "${CLUSTER_ID}" ]]; then
  log "WARNING: No cluster-id found in SHARED_DIR. Skipping CR collection."
  COLLECTION_REASON="skipped: no cluster-id in SHARED_DIR"
  exit 0
fi
log "Gathering HyperShift CR statuses for cluster ${CLUSTER_ID}"

# ---- prepare management-cluster access --------------------------------------

proxy_url="${BACKPLANE_PROXY_URL:-http://squid.corp.redhat.com:3128}"
elevate_reason="${BACKPLANE_ELEVATE_REASON:-https://issues.redhat.com/browse/ROSAENG-62717}"
bp_ver="${BACKPLANE_CLI_VERSION:-0.12.0}"

bin_dir="$(mktemp -d /tmp/backplane-bin.XXXXXX)"
export PATH="${bin_dir}:${PATH}"

# Both access paths need oc to collect diagnostics.
if ! command -v oc >/dev/null 2>&1; then
  log "oc not found, downloading openshift client..."
  oc_tar="$(mktemp /tmp/oc-client.XXXXXX.tar.gz)"
  if ! curl -sSL --fail --connect-timeout 30 --max-time 300 -o "${oc_tar}" \
    "https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/openshift-client-linux.tar.gz"; then
    log "ERROR: Failed to download oc client"
    rm -f "${oc_tar}"
    COLLECTION_REASON="oc client download failed"
    exit 0
  fi
  tar -xzf "${oc_tar}" -C "${bin_dir}" oc kubectl 2>/dev/null || true
  rm -f "${oc_tar}"
fi
if ! command -v oc >/dev/null 2>&1; then
  log "ERROR: oc client unavailable"
  COLLECTION_REASON="oc client unavailable"
  exit 0
fi

with_backplane_proxy() {
  HTTPS_PROXY="${proxy_url}" HTTP_PROXY="${proxy_url}" \
    https_proxy="${proxy_url}" http_proxy="${proxy_url}" "$@"
}

setup_backplane_access() {
  log "Installing ocm-backplane CLI v${bp_ver}..."
  bp_tar="$(mktemp /tmp/ocm-backplane.XXXXXX.tar.gz)"
  if ! curl -sSL --fail --connect-timeout 30 --max-time 300 -o "${bp_tar}" \
    "https://github.com/openshift/backplane-cli/releases/download/v${bp_ver}/ocm-backplane_${bp_ver}_Linux_x86_64.tar.gz"; then
    log "ERROR: Failed to download ocm-backplane CLI"
    rm -f "${bp_tar}"
    COLLECTION_REASON="ocm-backplane CLI download failed"
    return 1
  fi
  tar -xzf "${bp_tar}" -C "${bin_dir}" ocm-backplane 2>/dev/null || true
  chmod 0755 "${bin_dir}/ocm-backplane" 2>/dev/null || true
  rm -f "${bp_tar}"

  if [[ ! -x "${bin_dir}/ocm-backplane" ]]; then
    log "ERROR: ocm-backplane binary not found after extraction"
    COLLECTION_REASON="ocm-backplane binary missing after extraction"
    return 1
  fi

  # Disable tracing for credential handling.
  [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
  set +x

  load_ocm_credentials() {
    local cred_dir="$1"
    local ORG_MEMBER_TOKEN=""
    [[ -n "${cred_dir}" ]] || return 1

    SSO_CLIENT_ID=""
    SSO_CLIENT_SECRET=""
    OCM_TOKEN=""

    if [[ -s "${cred_dir}/backplane_client_id" && -s "${cred_dir}/backplane_client_secret" ]]; then
      SSO_CLIENT_ID="$(cat "${cred_dir}/backplane_client_id")"
      SSO_CLIENT_SECRET="$(cat "${cred_dir}/backplane_client_secret")"
    elif [[ -s "${cred_dir}/sso-client-id" && -s "${cred_dir}/sso-client-secret" ]]; then
      SSO_CLIENT_ID="$(cat "${cred_dir}/sso-client-id")"
      SSO_CLIENT_SECRET="$(cat "${cred_dir}/sso-client-secret")"
    fi
    [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]] && return 0

    if [[ -f "${cred_dir}/ocm-tokens" ]]; then
      # shellcheck disable=SC1091
      source "${cred_dir}/ocm-tokens" 2>/dev/null || true
      OCM_TOKEN="${OCM_TOKEN:-${ORG_MEMBER_TOKEN:-}}"
    fi
    if [[ -z "${OCM_TOKEN}" && -s "${cred_dir}/ocm_token" ]]; then
      OCM_TOKEN="$(cat "${cred_dir}/ocm_token")"
    fi
    if [[ -z "${OCM_TOKEN}" && -s "${cred_dir}/ocm-token" ]]; then
      OCM_TOKEN="$(cat "${cred_dir}/ocm-token")"
    fi
    [[ -n "${OCM_TOKEN}" ]]
  }

  local ocm_login=(ocm)
  if load_ocm_credentials "${CLUSTER_PROFILE_DIR:-}"; then
    log "Using OCM credentials from the cluster profile with the pod's existing network settings"
  elif load_ocm_credentials "/usr/local/cs-qe-credentials"; then
    log "Using OCM credentials from the mounted secret with the Backplane proxy"
    ocm_login=(with_backplane_proxy ocm)
  else
    $WAS_TRACING && set -x
    COLLECTION_REASON="no OCM credentials found in the cluster profile or mounted secret"
    return 1
  fi

  if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
    log "Logging into OCM (${OCM_LOGIN_ENV}) with SSO client credentials"
    if ! "${ocm_login[@]}" login --url "${OCM_LOGIN_ENV}" \
         --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}" 2>/dev/null; then
      log "ERROR: OCM login with SSO credentials failed"
      $WAS_TRACING && set -x
      COLLECTION_REASON="OCM login with SSO credentials failed"
      return 1
    fi
  else
    log "Logging into OCM (${OCM_LOGIN_ENV}) with offline token"
    if ! "${ocm_login[@]}" login --url "${OCM_LOGIN_ENV}" --token "${OCM_TOKEN}" 2>/dev/null; then
      log "ERROR: OCM login with token failed"
      $WAS_TRACING && set -x
      COLLECTION_REASON="OCM login with offline token failed"
      return 1
    fi
  fi
  $WAS_TRACING && set -x

  log "OCM login successful (${OCM_LOGIN_ENV})"

  mkdir -p "${HOME}/.config/backplane"
  printf '{"proxy-url":"%s"}\n' "${proxy_url}" > "${HOME}/.config/backplane/config.json"

  # Preserve the login context while elevation writes a separate kubeconfig.
  if ! BP_LOGIN_KUBECONFIG="$(mktemp /tmp/bp-login-kubeconfig.XXXXXX)" ||
     ! BP_KUBECONFIG="$(mktemp /tmp/bp-elevated-kubeconfig.XXXXXX)"; then
    COLLECTION_REASON="could not create temporary Backplane kubeconfigs"
    return 1
  fi

  log "Running Backplane login for the management cluster..."
  if ! KUBECONFIG="${BP_LOGIN_KUBECONFIG}" with_backplane_proxy ocm-backplane login --manager "${CLUSTER_ID}"; then
    COLLECTION_REASON="Backplane login failed"
    return 1
  fi

  log "Elevating Backplane access..."
  if ! KUBECONFIG="${BP_LOGIN_KUBECONFIG}" with_backplane_proxy ocm-backplane elevate "${elevate_reason}" \
       -- config view --raw --minify > "${BP_KUBECONFIG}" 2>/dev/null ||
     [[ ! -s "${BP_KUBECONFIG}" ]]; then
    COLLECTION_REASON="Backplane elevation failed"
    return 1
  fi

  export KUBECONFIG="${BP_KUBECONFIG}"
  export HTTPS_PROXY="${proxy_url}" HTTP_PROXY="${proxy_url}"
  export https_proxy="${proxy_url}" http_proxy="${proxy_url}"
}

if ! setup_backplane_access; then
  log "WARNING: ${COLLECTION_REASON}. Checking for a shared management-cluster kubeconfig."
  for candidate in "${SHARED_DIR}/hs-mc.kubeconfig" "${SHARED_DIR}/mc-kubeconfig"; do
    if [[ -s "${candidate}" ]] &&
       oc --kubeconfig="${candidate}" --request-timeout=15s \
         get hostedclusters.hypershift.openshift.io -A >/dev/null 2>&1; then
      export KUBECONFIG="${candidate}"
      COLLECTION_REASON=""
      log "Using shared management-cluster kubeconfig: ${candidate##*/}"
      break
    fi
  done
  if [[ -n "${COLLECTION_REASON}" ]]; then
    COLLECTION_REASON+="; no usable shared management-cluster kubeconfig"
    exit 0
  fi
fi

# ---- discover the HostedCluster on the management cluster -------------------

log "Discovering HostedCluster namespace on the management cluster..."
HC_NS=""
HC_NAME=""
HC_MATCH_STATUS="no-hostedcluster-listing"
HCP_NS=""
HCP_NAME=""

hc_json=$(oc get hostedclusters.hypershift.openshift.io -A -o json 2>/dev/null) || true
if [[ -n "${hc_json}" ]]; then
  if hc_match=$(read_hostedcluster_match <<<"${hc_json}" 2>/dev/null); then
    IFS=$'\t' read -r HC_MATCH_STATUS HC_NAME HC_NS <<<"${hc_match}"
  else
    HC_MATCH_STATUS="unparsable-hostedcluster-listing"
    HC_NAME=""
    HC_NS=""
  fi
fi

if [[ -n "${HC_NS}" ]]; then
  log "Found HC namespace: ${HC_NS}"
else
  log "WARNING: Could not determine HC namespace (${HC_MATCH_STATUS}) -- dumping CRs from all namespaces"
fi

if [[ "${HC_MATCH_STATUS}" == "unique" && -n "${HC_NS}" && -n "${HC_NAME}" ]]; then
  # HyperShift names the control-plane namespace after the HostedCluster's own
  # namespace and name, replacing dots in the name with dashes:
  # https://github.com/openshift/hypershift/blob/main/pkg/manifests/manifests.go
  # The HostedControlPlane in that namespace carries the HostedCluster's name.
  HCP_NS="${HC_NS}-${HC_NAME//./-}"
  HCP_NAME="${HC_NAME}"
  log "Derived HCP namespace: ${HCP_NS}"
else
  log "WARNING: No unique HostedCluster match (${HC_MATCH_STATUS}) -- no HCP target"
fi

# ---- helper: dump a CR to a file -------------------------------------------

# Count successful dumps, not output files: a failed oc get still writes its
# error text to the artifact, which is useful diagnostics but not a collection.
# dump_cr is used for management-cluster CRs only; those are the step's core
# output, so they get their own counter that gates the success status.
dump_cr() {
  local resource="$1"
  local filename="$2"
  local namespace="${3:-}"

  log "  Dumping ${resource}..."
  if [[ -n "${namespace}" ]]; then
    oc get "${resource}" -n "${namespace}" -o yaml > "${CR_DIR}/${filename}" 2>&1 \
      && DUMP_SUCCESS_COUNT=$((DUMP_SUCCESS_COUNT + 1)) \
      && MC_DUMP_SUCCESS_COUNT=$((MC_DUMP_SUCCESS_COUNT + 1)) || true
  else
    oc get "${resource}" -A -o yaml > "${CR_DIR}/${filename}" 2>&1 \
      && DUMP_SUCCESS_COUNT=$((DUMP_SUCCESS_COUNT + 1)) \
      && MC_DUMP_SUCCESS_COUNT=$((MC_DUMP_SUCCESS_COUNT + 1)) || true
  fi
}

# ---- helper: summarize the matched HostedControlPlane's conditions ---------

# Bounded, best-effort summary of the matched HostedControlPlane's conditions,
# written to hostedcontrolplane-conditions.txt. Only the fixed structured
# fields sanitize_hcp_conditions emits are recorded; free-form condition
# messages, the spec, any credential-bearing field and operator logs are
# deliberately excluded. This is additive diagnostics: it reads only the
# already-targeted HostedControlPlane, never a cluster-wide listing, and does
# not affect the dump counters that gate the collection status.
HCP_CONDITIONS_FILE="${CR_DIR}/hostedcontrolplane-conditions.txt"
# Neither knob is declared in the step's ref, so ci-operator cannot inject
# them; they are constants. HCP_CONDITION_LIMIT is the default built into
# sanitize_hcp_conditions as well, so the two stay in step.
HCP_CONDITION_LIMIT=64
HCP_LOOKUP_TIMEOUT="30s"

# Writes the fixed header of the summary file, truncating any earlier content.
# collect_hcp_condition_summary appends the condition table after it.
write_hcp_summary_header() {
  local status="$1" reason="$2" total="$3" emitted="$4"
  {
    printf 'status: %s\n' "${status}"
    printf 'reason: %s\n' "${reason}"
    printf 'namespace: %s\n' "${HCP_NS:--}"
    printf 'name: %s\n' "${HCP_NAME:--}"
    printf 'conditions: %s\n' "${total}"
    printf 'emitted: %s\n' "${emitted}"
  } > "${HCP_CONDITIONS_FILE}"
}

collect_hcp_condition_summary() {
  local hcp_json="" summary="" total="" rows="" emitted=0 rc=0

  if [[ -z "${HCP_NS}" || -z "${HCP_NAME}" ]]; then
    write_hcp_summary_header "missing-target" "${HC_MATCH_STATUS}" 0 0
    log "  HCP condition summary: missing target (${HC_MATCH_STATUS})"
    return 0
  fi

  log "  Summarizing HostedControlPlane conditions in ${HCP_NS}..."
  hcp_json=$(oc get hostedcontrolplanes.hypershift.openshift.io "${HCP_NAME}" \
    -n "${HCP_NS}" --request-timeout="${HCP_LOOKUP_TIMEOUT}" --ignore-not-found -o json 2>/dev/null) || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    # Covers denied access, request timeouts and other API errors. The error
    # text is not copied into the artifact.
    write_hcp_summary_header "lookup-failed" "hostedcontrolplane-lookup-failed" 0 0
    log "  HCP condition summary: lookup failed"
    return 0
  fi
  # --ignore-not-found reports a missing object as empty output with exit 0.
  if [[ -z "${hcp_json//[[:space:]]/}" ]]; then
    write_hcp_summary_header "not-found" "no-hostedcontrolplane-in-namespace" 0 0
    log "  HCP condition summary: no HostedControlPlane ${HCP_NAME} in ${HCP_NS}"
    return 0
  fi

  if ! summary=$(sanitize_hcp_conditions <<<"${hcp_json}" 2>/dev/null); then
    write_hcp_summary_header "lookup-failed" "unparsable-hostedcontrolplane-response" 0 0
    log "  HCP condition summary: unparsable response"
    return 0
  fi

  # The first line is the total condition count; the rest are the rows kept
  # under HCP_CONDITION_LIMIT. An empty condition list is reported only when
  # the total is zero, so a truncated-away table is never mistaken for one.
  total="${summary%%$'\n'*}"
  rows="$(tail -n +2 <<<"${summary}")"
  if [[ "${total}" == "0" ]]; then
    write_hcp_summary_header "empty" "no-conditions-reported" 0 0
    log "  HCP condition summary: no conditions reported"
    return 0
  fi

  emitted=0
  [[ -z "${rows}" ]] || emitted="$(wc -l <<<"${rows}" | tr -d '[:space:]')"
  write_hcp_summary_header "ok" "collected" "${total}" "${emitted}"
  if [[ -n "${rows}" ]]; then
    {
      printf 'TYPE\tSTATUS\tREASON\tOBSERVEDGENERATION\tLASTTRANSITIONTIME\n'
      printf '%s\n' "${rows}"
    } >> "${HCP_CONDITIONS_FILE}"
  fi
  log "  HCP condition summary: ${emitted} of ${total} conditions"
}

# ---- MC-level HyperShift CRs -----------------------------------------------

log "--- Management Cluster HyperShift CR collection ---"

dump_cr "hostedclusters.hypershift.openshift.io" "hostedclusters.yaml" "${HC_NS}"
# Deliberately still the HostedCluster namespace. HostedControlPlanes live in
# the derived control-plane namespace, but retargeting this raw `-o yaml` dump
# there would start exporting the whole object -- spec, free-form condition
# messages and secret references -- into a publicly retained artifact. The
# control plane's state is published through the bounded, sanitized summary in
# collect_hcp_condition_summary instead. Keeping the target also keeps this
# long-standing artifact's contents unchanged for anyone reading it.
dump_cr "hostedcontrolplanes.hypershift.openshift.io" "hostedcontrolplanes.yaml" "${HC_NS}"
dump_cr "nodepools.hypershift.openshift.io" "nodepools.yaml" "${HC_NS}"
dump_cr "machines.cluster.x-k8s.io" "machines.yaml" "${HC_NS}"
dump_cr "machinedeployments.cluster.x-k8s.io" "machinedeployments.yaml" "${HC_NS}"
dump_cr "machinehealthchecks.cluster.x-k8s.io" "machinehealthchecks.yaml" "${HC_NS}"

log "--- HostedControlPlane condition summary ---"
collect_hcp_condition_summary

# ---- Backup / Velero CRs ---------------------------------------------------

log "--- Backup / Velero CR collection ---"

dump_cr "backups.velero.io" "backups.yaml" ""
dump_cr "restores.velero.io" "restores.yaml" ""
dump_cr "volumesnapshots" "volumesnapshots.yaml" ""

# ---- Guest cluster CRs (if kubeconfig is available) -------------------------

GUEST_KUBECONFIG="${SHARED_DIR}/guest-kubeconfig"
# Some workflows write the guest kubeconfig as nested-kubeconfig.
if [[ ! -f "${GUEST_KUBECONFIG}" && -f "${SHARED_DIR}/nested-kubeconfig" ]]; then
  GUEST_KUBECONFIG="${SHARED_DIR}/nested-kubeconfig"
fi

if [[ -f "${GUEST_KUBECONFIG}" ]]; then
  log "--- Guest cluster CR collection (kubeconfig: ${GUEST_KUBECONFIG}) ---"

  log "  Dumping nodes..."
  oc --kubeconfig="${GUEST_KUBECONFIG}" get nodes -o yaml \
    > "${CR_DIR}/guest-nodes.yaml" 2>&1 \
    && DUMP_SUCCESS_COUNT=$((DUMP_SUCCESS_COUNT + 1)) || true

  log "  Dumping certificatesigningrequests..."
  oc --kubeconfig="${GUEST_KUBECONFIG}" get certificatesigningrequests -o yaml \
    > "${CR_DIR}/guest-csrs.yaml" 2>&1 \
    && DUMP_SUCCESS_COUNT=$((DUMP_SUCCESS_COUNT + 1)) || true
else
  log "No guest cluster kubeconfig found in SHARED_DIR -- skipping guest CR collection"
fi

# ---- summary (handled by cleanup trap) --------------------------------------
