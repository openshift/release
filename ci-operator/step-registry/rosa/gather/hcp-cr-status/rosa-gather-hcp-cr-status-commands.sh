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
