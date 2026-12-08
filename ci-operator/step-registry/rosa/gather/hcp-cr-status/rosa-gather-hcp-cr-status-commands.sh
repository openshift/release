#!/bin/bash
set -o nounset
set -o pipefail
# Do NOT set -o errexit: this script must always exit 0 (best_effort).

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

# ---- helpers ----------------------------------------------------------------

log() {
  echo "[hcp-cr-status] $(date '+%Y-%m-%d %H:%M:%S') $*"
}

# Both backplane kubeconfigs are cluster credentials. Remove them on every exit
# path, including the early `exit 0`s below, so nothing is left behind in /tmp.
remove_kubeconfigs() {
  local path
  for path in "${BP_LOGIN_KUBECONFIG:-}" "${BP_ELEVATED_KUBECONFIG:-}"; do
    [[ -z "${path}" ]] || rm -f "${path}"
  done
  BP_LOGIN_KUBECONFIG=""
  BP_ELEVATED_KUBECONFIG=""
}

# Always exit 0 so the step never blocks job completion.
cleanup() {
  remove_kubeconfigs
  # The downloaded CLIs are only useful while this step runs.
  [[ -z "${bin_dir:-}" ]] || rm -rf "${bin_dir}"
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

COLLECTION_REASON=""
DUMP_SUCCESS_COUNT=0
MC_DUMP_SUCCESS_COUNT=0
BP_LOGIN_KUBECONFIG=""
BP_ELEVATED_KUBECONFIG=""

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

# ---- install ocm-backplane CLI ----------------------------------------------

proxy_url="${BACKPLANE_PROXY_URL:-http://squid.corp.redhat.com:3128}"
elevate_reason="${BACKPLANE_ELEVATE_REASON:-https://issues.redhat.com/browse/ROSAENG-62717}"
bp_ver="${BACKPLANE_CLI_VERSION:-0.12.0}"

bin_dir="$(mktemp -d /tmp/backplane-bin.XXXXXX)"
export PATH="${bin_dir}:${PATH}"

log "Installing ocm-backplane CLI v${bp_ver}..."
bp_tar="$(mktemp /tmp/ocm-backplane.XXXXXX.tar.gz)"
if ! curl -sSL --fail --connect-timeout 30 --max-time 300 -o "${bp_tar}" \
  "https://github.com/openshift/backplane-cli/releases/download/v${bp_ver}/ocm-backplane_${bp_ver}_Linux_x86_64.tar.gz"; then
  log "ERROR: Failed to download ocm-backplane CLI"
  rm -f "${bp_tar}"
  COLLECTION_REASON="ocm-backplane CLI download failed"
  exit 0
fi
tar -xzf "${bp_tar}" -C "${bin_dir}" ocm-backplane 2>/dev/null || true
chmod 0755 "${bin_dir}/ocm-backplane" 2>/dev/null || true
rm -f "${bp_tar}"

if [[ ! -x "${bin_dir}/ocm-backplane" ]]; then
  log "ERROR: ocm-backplane binary not found after extraction"
  COLLECTION_REASON="ocm-backplane binary missing after extraction"
  exit 0
fi

# ocm-backplane elevate runs its command through oc, which the rosa-aws-cli
# image does not ship.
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

# ---- configure corp proxy for backplane access ------------------------------

mkdir -p "${HOME}/.config/backplane"
printf '{"proxy-url":"%s"}\n' "${proxy_url}" > "${HOME}/.config/backplane/config.json"
export HTTPS_PROXY="${proxy_url}"
export HTTP_PROXY="${proxy_url}"
export https_proxy="${proxy_url}"
export http_proxy="${proxy_url}"

# ---- OCM login --------------------------------------------------------------

# `ocm-backplane login` writes this one; `ocm-backplane elevate` reads it. The
# elevated kubeconfig it produces goes to a separate file (see below).
BP_LOGIN_KUBECONFIG="$(mktemp /tmp/bp-login-kubeconfig.XXXXXX)"
rm -f "${BP_LOGIN_KUBECONFIG}"
export KUBECONFIG="${BP_LOGIN_KUBECONFIG}"

# Disable tracing for credential handling.
[[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
set +x

# Support both SSO client credentials and offline token patterns from
# /usr/local/cs-qe-credentials. The secret actually contains
# backplane_client_id/backplane_client_secret (the SREP SSO client, same one
# rosa-e2e-ocm-fvt uses for backplane access) and ocm-tokens (which exports
# ORG_MEMBER_TOKEN, the var ocmtest logs in with). Keep sso-client-id/secret
# and ocm_token/ocm-token files as fallbacks for other credential shapes.
# See ROSAENG-75227.
# The mount path comes from the step's `credentials` stanza and is fixed in CI:
# HCP_CR_STATUS_CRED_DIR is deliberately not declared in the -ref.yaml env list,
# so ci-operator cannot set it from job configuration. It exists only so the
# offline test in hack/tests/ can point at a fixture directory.
CRED_DIR="${HCP_CR_STATUS_CRED_DIR:-/usr/local/cs-qe-credentials}"
SSO_CLIENT_ID=""
SSO_CLIENT_SECRET=""
OCM_TOKEN=""

# -s (exists and non-empty) so an empty primary file falls through to the
# fallback instead of blocking it.
if [[ -s "${CRED_DIR}/backplane_client_id" && -s "${CRED_DIR}/backplane_client_secret" ]]; then
  SSO_CLIENT_ID="$(cat "${CRED_DIR}/backplane_client_id")"
  SSO_CLIENT_SECRET="$(cat "${CRED_DIR}/backplane_client_secret")"
elif [[ -s "${CRED_DIR}/sso-client-id" && -s "${CRED_DIR}/sso-client-secret" ]]; then
  SSO_CLIENT_ID="$(cat "${CRED_DIR}/sso-client-id")"
  SSO_CLIENT_SECRET="$(cat "${CRED_DIR}/sso-client-secret")"
fi

if [[ -z "${OCM_TOKEN}" && -f "${CRED_DIR}/ocm-tokens" ]]; then
  # shellcheck disable=SC1091
  source "${CRED_DIR}/ocm-tokens" 2>/dev/null || true
fi
# ocm-tokens exports ORG_MEMBER_TOKEN (and other role tokens), not OCM_TOKEN.
if [[ -z "${OCM_TOKEN:-}" && -n "${ORG_MEMBER_TOKEN:-}" ]]; then
  OCM_TOKEN="${ORG_MEMBER_TOKEN}"
fi
if [[ -z "${OCM_TOKEN:-}" && -f "${CRED_DIR}/ocm_token" ]]; then
  OCM_TOKEN="$(cat "${CRED_DIR}/ocm_token")"
fi
if [[ -z "${OCM_TOKEN:-}" && -f "${CRED_DIR}/ocm-token" ]]; then
  OCM_TOKEN="$(cat "${CRED_DIR}/ocm-token")"
fi

if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
  log "Logging into OCM (${OCM_LOGIN_ENV}) with SSO client credentials"
  if ! ocm login --url "${OCM_LOGIN_ENV}" \
       --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}" 2>/dev/null; then
    log "ERROR: OCM login with SSO credentials failed"
    $WAS_TRACING && set -x
    COLLECTION_REASON="OCM login with SSO credentials failed"
    exit 0
  fi
elif [[ -n "${OCM_TOKEN:-}" ]]; then
  log "Logging into OCM (${OCM_LOGIN_ENV}) with offline token"
  if ! ocm login --url "${OCM_LOGIN_ENV}" --token "${OCM_TOKEN}" 2>/dev/null; then
    log "ERROR: OCM login with token failed"
    $WAS_TRACING && set -x
    COLLECTION_REASON="OCM login with offline token failed"
    exit 0
  fi
else
  log "ERROR: No OCM credentials found in ${CRED_DIR} (backplane_client_id/secret, ocm-tokens/ORG_MEMBER_TOKEN, or ocm-token)"
  $WAS_TRACING && set -x
  COLLECTION_REASON="no OCM credentials found in ${CRED_DIR}"
  exit 0
fi
$WAS_TRACING && set -x

log "OCM login successful (${OCM_LOGIN_ENV})"

# ---- backplane login + elevate ----------------------------------------------

log "Running ocm-backplane login for ${CLUSTER_ID} (management cluster)..."
if ! ocm-backplane login --manager "${CLUSTER_ID}" 2>&1; then
  log "ERROR: Backplane login failed for cluster ${CLUSTER_ID}"
  remove_kubeconfigs
  COLLECTION_REASON="backplane login failed for ${CLUSTER_ID}"
  exit 0
fi
# ocm-backplane recreated the file this points at; do not rely on its umask.
chmod 0600 "${BP_LOGIN_KUBECONFIG}" 2>/dev/null || true

log "Elevating backplane access (reason: ${elevate_reason})..."
# The elevated kubeconfig must NOT be written back into the file that
# ocm-backplane reads. The shell opens and truncates a `>` target before it
# execs the command, so redirecting into ${KUBECONFIG} empties the login
# kubeconfig before ocm-backplane ever starts. `elevate` reads $KUBECONFIG as
# its first action, finds an empty config, and fails with "no current
# kubeconfig context" -- the step then reported an elevate failure on every
# run. Keep the input and the output in distinct files.
#
# Create the target with mktemp (0600) rather than letting the redirection
# create it under the ambient umask: `>` preserves an existing file's mode, so
# the elevated credentials are never briefly world-readable.
BP_ELEVATED_KUBECONFIG="$(mktemp /tmp/bp-elevated-kubeconfig.XXXXXX)"
chmod 0600 "${BP_ELEVATED_KUBECONFIG}"
elevate_err="$(mktemp /tmp/bp-elevate-err.XXXXXX)"
if ! ocm-backplane elevate "${elevate_reason}" -- config view --raw --minify \
  > "${BP_ELEVATED_KUBECONFIG}" 2> "${elevate_err}"; then
  log "ERROR: Failed to get elevated backplane kubeconfig"
  log "elevate stderr: $(cat "${elevate_err}" 2>/dev/null || echo '(empty)')"
  rm -f "${elevate_err}"
  remove_kubeconfigs
  COLLECTION_REASON="backplane elevate failed for ${CLUSTER_ID}"
  exit 0
fi
rm -f "${elevate_err}"

# Validate the output before adopting it. An empty or context-less kubeconfig
# would turn every later `oc` call into an unauthenticated failure and bury the
# real cause in per-resource artifact files. Never print the file's contents.
if [[ ! -s "${BP_ELEVATED_KUBECONFIG}" ]] || \
  ! oc --kubeconfig="${BP_ELEVATED_KUBECONFIG}" config current-context >/dev/null 2>&1; then
  log "ERROR: elevated backplane kubeconfig is empty or has no current context"
  remove_kubeconfigs
  COLLECTION_REASON="backplane elevate produced an unusable kubeconfig for ${CLUSTER_ID}"
  exit 0
fi
# A kubeconfig dumped without the impersonation headers parses fine but is not
# elevated, so every MC read would come back Forbidden. rosa-backplane-login
# makes the same check. grep inspects the file without printing it.
if ! grep -q 'backplane-cluster-admin' "${BP_ELEVATED_KUBECONFIG}"; then
  log "ERROR: elevated backplane kubeconfig is missing backplane-cluster-admin impersonation"
  remove_kubeconfigs
  COLLECTION_REASON="backplane elevate returned a non-elevated kubeconfig for ${CLUSTER_ID}"
  exit 0
fi

# Run the collection with the elevated kubeconfig; the login one is spent.
export KUBECONFIG="${BP_ELEVATED_KUBECONFIG}"
rm -f "${BP_LOGIN_KUBECONFIG}"
BP_LOGIN_KUBECONFIG=""

# Verify access
if ! oc whoami > "${CR_DIR}/whoami.txt" 2>&1; then
  log "WARNING: oc whoami failed -- cluster access may be limited"
  cat "${CR_DIR}/whoami.txt" 2>/dev/null || true
fi

# ---- discover HC namespace on the management cluster ------------------------

log "Discovering HostedCluster namespace on the management cluster..."
HC_NS=""

hc_json=$(oc get hostedclusters.hypershift.openshift.io -A -o json 2>/dev/null) || true
if [[ -n "${hc_json}" ]]; then
  HC_NS=$(echo "${hc_json}" | python3 -c "
import sys, json
data = json.load(sys.stdin)
cid = '${CLUSTER_ID}'
for item in data.get('items', []):
    meta = item.get('metadata', {})
    name = meta.get('name', '')
    ns = meta.get('namespace', '')
    spec = item.get('spec', {})
    infra_id = spec.get('infraID', '')
    cluster_id = spec.get('clusterID', '')
    # Match on name, infraID, or clusterID
    if cid in (name, infra_id, cluster_id):
        print(ns)
        break
" 2>/dev/null) || true
fi

if [[ -n "${HC_NS}" ]]; then
  log "Found HC namespace: ${HC_NS}"
else
  log "WARNING: Could not determine HC namespace -- dumping CRs from all namespaces"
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

# ---- MC-level HyperShift CRs -----------------------------------------------

log "--- Management Cluster HyperShift CR collection ---"

dump_cr "hostedclusters.hypershift.openshift.io" "hostedclusters.yaml" "${HC_NS}"
dump_cr "hostedcontrolplanes.hypershift.openshift.io" "hostedcontrolplanes.yaml" "${HC_NS}"
dump_cr "nodepools.hypershift.openshift.io" "nodepools.yaml" "${HC_NS}"
dump_cr "machines.cluster.x-k8s.io" "machines.yaml" "${HC_NS}"
dump_cr "machinedeployments.cluster.x-k8s.io" "machinedeployments.yaml" "${HC_NS}"
dump_cr "machinehealthchecks.cluster.x-k8s.io" "machinehealthchecks.yaml" "${HC_NS}"

# ---- Backup / Velero CRs ---------------------------------------------------

log "--- Backup / Velero CR collection ---"

dump_cr "backups.velero.io" "backups.yaml" ""
dump_cr "restores.velero.io" "restores.yaml" ""
dump_cr "volumesnapshots" "volumesnapshots.yaml" ""

# ---- Guest cluster CRs (if kubeconfig is available) -------------------------

GUEST_KUBECONFIG="${SHARED_DIR}/guest-kubeconfig"
# Some workflows write guest kubeconfig under different names; try common ones.
if [[ ! -f "${GUEST_KUBECONFIG}" ]]; then
  for candidate in "${SHARED_DIR}/hs-mc.kubeconfig" "${SHARED_DIR}/nested-kubeconfig"; do
    if [[ -f "${candidate}" ]]; then
      GUEST_KUBECONFIG="${candidate}"
      break
    fi
  done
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
