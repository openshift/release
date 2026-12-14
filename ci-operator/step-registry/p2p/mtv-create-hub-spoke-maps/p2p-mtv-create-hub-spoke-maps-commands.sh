#!/bin/bash
#
# Create MTV NetworkMap and StorageMap for bi-directional migration on the ACM hub.
#
# Supports hub↔spoke and spoke↔spoke topologies via generalized or legacy env vars:
#
#   Generalized (topology-agnostic, preferred for spoke-spoke):
#     MTV__SRC__PROVIDER / MTV__DST__PROVIDER       — forward direction src / dst provider names
#     MTV__FWD__NETWORK_MAP / MTV__FWD__STORAGE_MAP — forward direction map names
#     MTV__REV__NETWORK_MAP / MTV__REV__STORAGE_MAP — reverse direction map names
#     MTV__SRC__STORAGE_NAME / MTV__DST__STORAGE_CLASS — forward direction storage mapping
#     MTV__DST__STORAGE_NAME / MTV__SRC__STORAGE_CLASS — reverse direction storage mapping
#
#   Legacy hub↔spoke names (backward-compatible, used when generalized names are absent):
#     MTV__HS__HUB_PROVIDER / MTV__HS__SPOKE_PROVIDER
#     MTV__HS__HUB_TO_SPOKE_* / MTV__HS__SPOKE_TO_HUB_*
#     MTV__HS__HUB_STORAGE_NAME / MTV__HS__SPOKE_STORAGE_CLASS (etc.)
#
# Requires p2p-mtv-register-providers (providers Ready) and ODF Available on
# both clusters before this step.
#
set -Eeuxo pipefail; shopt -s inherit_errexit

eval "$(
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    "${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac/libs/bash/common/EnsureReqs.sh
)"; EnsureReqs jq

if [[ -n "${SHARED_DIR}" && -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
    [[ $- == *x* ]] && _wasTracing=true || _wasTracing=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/proxy-conf.sh"
    [[ "${_wasTracing}" == "true" ]] && set -x
fi

[[ -n "${KUBECONFIG}" ]]
[[ -r "${KUBECONFIG}" ]]

# RefreshProviderInventory — trigger MTV to re-scan cluster inventory.
RefreshProviderInventory() {
    typeset providerName="${1:?}"
    typeset ts

    ts="$(date -u +%s)"
    oc annotate "provider/${providerName}" -n "${MTV__NAMESPACE}" \
        "forklift.konveyor.io/inventory-refresh=${ts}" --overwrite
}

# WaitProviderReady — gate until MTV Provider is Ready.
WaitProviderReady() {
    typeset providerName="${1:?}"

    oc wait "provider/${providerName}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PROVIDER_READY_TIMEOUT}"
}

# ApplyNetworkMap — create pod→pod NetworkMap for cross-cluster pod networking.
ApplyNetworkMap() {
    typeset mapName="${1:?}"
    typeset srcProvider="${2:?}"
    typeset dstProvider="${3:?}"

    jq -n \
        --arg name    "${mapName}" \
        --arg ns      "${MTV__NAMESPACE}" \
        --arg srcProv "${srcProvider}" \
        --arg dstProv "${dstProvider}" \
        '{
            apiVersion: "forklift.konveyor.io/v1beta1",
            kind: "NetworkMap",
            metadata: {name: $name, namespace: $ns},
            spec: {
                map: [{source: {type: "pod"}, destination: {type: "pod"}}],
                provider: {
                    source:      {name: $srcProv, namespace: $ns},
                    destination: {name: $dstProv, namespace: $ns}
                }
            }
        }' | oc create -f - --dry-run=client -o yaml --save-config | oc apply -f -
}

# ApplyStorageMap — map source ODF StorageClass to destination StorageClass.
ApplyStorageMap() {
    typeset mapName="${1:?}"
    typeset srcProvider="${2:?}"
    typeset dstProvider="${3:?}"
    typeset srcStorageName="${4:?}"
    typeset dstStorageClass="${5:?}"

    jq -n \
        --arg name     "${mapName}" \
        --arg ns       "${MTV__NAMESPACE}" \
        --arg srcProv  "${srcProvider}" \
        --arg dstProv  "${dstProvider}" \
        --arg srcName  "${srcStorageName}" \
        --arg dstClass "${dstStorageClass}" \
        '{
            apiVersion: "forklift.konveyor.io/v1beta1",
            kind: "StorageMap",
            metadata: {name: $name, namespace: $ns},
            spec: {
                map: [{
                    source:      {name: $srcName},
                    destination: {storageClass: $dstClass}
                }],
                provider: {
                    source:      {name: $srcProv, namespace: $ns},
                    destination: {name: $dstProv, namespace: $ns}
                }
            }
        }' | oc create -f - --dry-run=client -o yaml --save-config | oc apply -f -
}

# WaitMapReady — wait until MTV validates the map against provider inventory.
WaitMapReady() {
    typeset kind="${1:?}"
    typeset name="${2:?}"

    oc wait "${kind}/${name}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__MAP_READY_TIMEOUT}"
}

# --- Resolve generalized env var aliases (fall back to legacy hub/spoke names) ---

# Forward direction: source cluster → destination cluster.
typeset _fwdSrcProv="${MTV__SRC__PROVIDER:-${MTV__HS__HUB_PROVIDER}}"
typeset _fwdDstProv="${MTV__DST__PROVIDER:-${MTV__HS__SPOKE_PROVIDER}}"
typeset _fwdNetMap="${MTV__FWD__NETWORK_MAP:-${MTV__HS__HUB_TO_SPOKE_NETWORK_MAP}}"
typeset _fwdStorMap="${MTV__FWD__STORAGE_MAP:-${MTV__HS__HUB_TO_SPOKE_STORAGE_MAP}}"
typeset _fwdSrcStorName="${MTV__SRC__STORAGE_NAME:-${MTV__HS__HUB_STORAGE_NAME}}"
typeset _fwdDstStorClass="${MTV__DST__STORAGE_CLASS:-${MTV__HS__SPOKE_STORAGE_CLASS}}"
# Reverse direction: destination cluster → source cluster.
typeset _revSrcProv="${MTV__REV__SRC_PROVIDER:-${MTV__HS__SPOKE_PROVIDER}}"
typeset _revDstProv="${MTV__REV__DST_PROVIDER:-${MTV__HS__HUB_PROVIDER}}"
typeset _revNetMap="${MTV__REV__NETWORK_MAP:-${MTV__HS__SPOKE_TO_HUB_NETWORK_MAP}}"
typeset _revStorMap="${MTV__REV__STORAGE_MAP:-${MTV__HS__SPOKE_TO_HUB_STORAGE_MAP}}"
typeset _revSrcStorName="${MTV__DST__STORAGE_NAME:-${MTV__HS__SPOKE_STORAGE_NAME}}"
typeset _revDstStorClass="${MTV__SRC__STORAGE_CLASS:-${MTV__HS__HUB_STORAGE_CLASS}}"

# --- Main ---

oc get ns "${MTV__NAMESPACE}" 1>/dev/null

# Wait for both providers to be Ready.
WaitProviderReady "${_fwdSrcProv}"
WaitProviderReady "${_fwdDstProv}"

# Optionally refresh provider inventory so StorageMap validation uses current state.
if [[ "${MTV__HS__SKIP_INVENTORY_REFRESH}" != "true" ]]; then
    RefreshProviderInventory "${_fwdSrcProv}"
    RefreshProviderInventory "${_fwdDstProv}"
fi

# Forward direction maps (e.g. hub→spoke or spoke-1→spoke-2).
ApplyNetworkMap "${_fwdNetMap}" "${_fwdSrcProv}" "${_fwdDstProv}"
ApplyStorageMap "${_fwdStorMap}" "${_fwdSrcProv}" "${_fwdDstProv}" \
    "${_fwdSrcStorName}" "${_fwdDstStorClass}"

# Reverse direction maps (e.g. spoke→hub or spoke-2→spoke-1).
ApplyNetworkMap "${_revNetMap}" "${_revSrcProv}" "${_revDstProv}"
ApplyStorageMap "${_revStorMap}" "${_revSrcProv}" "${_revDstProv}" \
    "${_revSrcStorName}" "${_revDstStorClass}"

# Wait for all four maps to be Ready.
WaitMapReady networkmap "${_fwdNetMap}"
WaitMapReady storagemap "${_fwdStorMap}"
WaitMapReady networkmap "${_revNetMap}"
WaitMapReady storagemap "${_revStorMap}"

    set +x
    MgmtOc get networkmap,storagemap -n "${MTV__NAMESPACE}" -o json \
        | jq '[.items[]? | {name: .metadata.name, kind: .kind, phase: (.status.phase // null), conditions: [.status.conditions[]? | {type, status, reason, message: (.message | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>") | gsub("https?://[^\\s\\"]+"; "<REDACTED-URL>"))}], ownerReferences: [.metadata.ownerReferences[]? | {kind, name}], created: .metadata.creationTimestamp}]' \
        > "${ARTIFACT_DIR}/mtv-hub-spoke-maps-status.json" 2>&1 || true
    set -x

true
