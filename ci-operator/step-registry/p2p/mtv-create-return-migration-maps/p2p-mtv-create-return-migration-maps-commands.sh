#!/bin/bash
#
# Create MTV NetworkMap and StorageMap for the return migration leg (spoke-2 → spoke-1).
#
# Return-leg companion to p2p-mtv-create-migration-maps. Logic is identical;
# the direction is controlled entirely by env vars set in the ref.yaml:
#   MTV__SOURCE_PROVIDER=spoke-2, MTV__DESTINATION_PROVIDER=spoke-1
#   MTV__NETWORK_MAP_NAME=spoke-network-map-return
#   MTV__STORAGE_MAP_NAME=spoke-storage-map-return
#
# NOTE: This file is intentionally a standalone copy, not a thin wrapper that
# sources p2p-mtv-create-migration-maps-commands.sh. In CI each step container
# only receives its own commands script; sibling scripts are not available.
#
set -euxo pipefail; shopt -s inherit_errexit

eval "$(
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    "${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac/libs/bash/common/EnsureReqs.sh
)"; EnsureReqs jq

if [[ -n "${SHARED_DIR}" && -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
    # Disable xtrace: proxy-conf.sh may set HTTP_PROXY with embedded credentials.
    typeset _wasTracing=''
    [[ $- == *x* ]] && _wasTracing=true || _wasTracing=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/proxy-conf.sh"
    [[ "${_wasTracing}" == "true" ]] && set -x
fi

typeset sourceProvider="${MTV__SOURCE_PROVIDER}"
typeset destinationProvider="${MTV__DESTINATION_PROVIDER}"

# ValidateConfig — fail fast if storage map env vars are missing.
function ValidateConfig () {
    [[ -n "${MTV__SOURCE_STORAGE_NAME}" ]]    || { : "MTV__SOURCE_STORAGE_NAME is required";    false; }
    [[ -n "${MTV__DESTINATION_STORAGE_CLASS}" ]] || { : "MTV__DESTINATION_STORAGE_CLASS is required"; false; }
    true
}

# ResolveProviderName — read a provider name resolved by p2p-mtv-wait-acm-providers from
# SHARED_DIR/mtv-acm-provider-name-<spokeIndex> when the caller did not pin an explicit name.
function ResolveProviderName () {
    typeset -n _out="${1:?}"; (($#)) && shift
    typeset spokeIndex="${1:?}"; (($#)) && shift
    typeset sharedFile="${SHARED_DIR}/mtv-acm-provider-name-${spokeIndex}"

    [[ -n "${_out}" ]] && return 0
    [[ -s "${sharedFile}" ]] || {
        printf 'ERROR: no provider name for spoke index %s (set MTV__SOURCE_PROVIDER/' "${spokeIndex}" >&2
        printf 'MTV__DESTINATION_PROVIDER, or run p2p-mtv-wait-acm-providers first)\n' >&2
        return 1
    }
    _out="$(tr -d '[:space:]' < "${sharedFile}")"
}

# ResolveProviderNames — fill in sourceProvider/destinationProvider from ACM discovery
# (p2p-mtv-wait-acm-providers) unless MTV__SOURCE_PROVIDER/MTV__DESTINATION_PROVIDER pinned them.
function ResolveProviderNames () {
    ResolveProviderName sourceProvider "${MTV__SOURCE_SPOKE_INDEX}"
    ResolveProviderName destinationProvider "${MTV__DEST__SPOKE_INDEX}"
}

# RefreshProviderInventory — trigger MTV to re-scan spoke storage/network before map validation.
function RefreshProviderInventory () {
    typeset providerName="${1:?}"; (($#)) && shift
    typeset ts

    ts="$(date -u +%s)"
    oc annotate "provider/${providerName}" -n "${MTV__PROVIDER_NAMESPACE}" \
        "forklift.konveyor.io/inventory-refresh=${ts}" --overwrite
    true
}

# WaitProviderReady — ensure both providers finished inventory before creating maps.
function WaitProviderReady () {
    typeset providerName="${1:?}"; (($#)) && shift

    oc wait "provider/${providerName}" -n "${MTV__PROVIDER_NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__PROVIDER_READY_TIMEOUT}"
    true
}

# ApplyNetworkMap — create pod→pod NetworkMap for CCLM cross-cluster pod networking.
# Uses jq --arg to safely marshal values; avoids raw heredoc expansion of YAML-special chars.
function ApplyNetworkMap () {
    jq -n \
        --arg name    "${MTV__NETWORK_MAP_NAME}" \
        --arg ns      "${MTV__PROVIDER_NAMESPACE}" \
        --arg srcProv "${sourceProvider}" \
        --arg dstProv "${destinationProvider}" \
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
        }' | oc apply -f -
    true
}

# ApplyStorageMap — map source ODF virt StorageClass to destination (RWX required for live migration).
# Uses jq --arg to safely marshal values; avoids raw heredoc expansion of YAML-special chars.
function ApplyStorageMap () {
    jq -n \
        --arg name     "${MTV__STORAGE_MAP_NAME}" \
        --arg ns       "${MTV__PROVIDER_NAMESPACE}" \
        --arg srcName  "${MTV__SOURCE_STORAGE_NAME}" \
        --arg dstClass "${MTV__DESTINATION_STORAGE_CLASS}" \
        --arg srcProv  "${sourceProvider}" \
        --arg dstProv  "${destinationProvider}" \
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
        }' | oc apply -f -
    true
}

# WaitMapReady — wait until MTV validates network/storage mapping against provider inventory.
# Fail fast on permanent *NotValid conditions (e.g. DestinationStorageNotValid=NotFound):
# those are set at first reconcile and do not clear by waiting out MTV__MAP_READY_TIMEOUT.
function WaitMapReady () {
    typeset kind="${1:?}"; (($#)) && shift
    typeset name="${1:?}"; (($#)) && shift
    typeset -i deadline pollSeconds=5
    typeset ready json invalid

    # Parse duration like 15m / 900s / 15 into seconds (best-effort).
    case "${MTV__MAP_READY_TIMEOUT}" in
      (*m) deadline=$(( SECONDS + ${MTV__MAP_READY_TIMEOUT%m} * 60 ));;
      (*s) deadline=$(( SECONDS + ${MTV__MAP_READY_TIMEOUT%s} ));;
      (*)  deadline=$(( SECONDS + MTV__MAP_READY_TIMEOUT ));;
    esac

    while (( SECONDS < deadline )); do
        json="$(oc get "${kind}/${name}" -n "${MTV__PROVIDER_NAMESPACE}" -o json)"
        ready="$(jq -r 'first(.status.conditions[]? | select(.type == "Ready") | .status) // ""' <<<"${json}")"
        [[ "${ready}" == "True" ]] && return 0

        # Destination*NotValid blocks Ready permanently. Source*NotValid can coexist with Ready=True
        # on forward maps, so do not fail-fast on source-side NotValid alone.
        invalid="$(jq -c '[.status.conditions[]? | select(.type | test("^Destination.*NotValid$")) | select(.status == "True") | {type, reason, message}]' <<<"${json}")"
        if [[ "${invalid}" != "[]" && -n "${invalid}" ]]; then
            printf 'ERROR: %s/%s will not become Ready: permanent destination NotValid condition(s): %s\n' \
                "${kind}" "${name}" "${invalid}" >&2
            printf 'hint: MTV inventory rejected destination storage/network; waiting the full timeout will not help.\n' >&2
            oc get "${kind}/${name}" -n "${MTV__PROVIDER_NAMESPACE}" -o yaml >&2 || true
            return 1
        fi
        sleep "${pollSeconds}"
    done

    printf 'ERROR: %s/%s not Ready after %s\n' "${kind}" "${name}" "${MTV__MAP_READY_TIMEOUT}" >&2
    oc get "${kind}/${name}" -n "${MTV__PROVIDER_NAMESPACE}" -o yaml >&2 || true
    return 1
}

# --- Main ---
[[ -n "${KUBECONFIG}" ]]
[[ -r "${KUBECONFIG}" ]]

ValidateConfig

oc get ns "${MTV__PROVIDER_NAMESPACE}"

ResolveProviderNames

WaitProviderReady "${sourceProvider}"
WaitProviderReady "${destinationProvider}"

if [[ "${MTV__SKIP_INVENTORY_REFRESH}" != "true" ]]; then
    RefreshProviderInventory "${sourceProvider}"
    RefreshProviderInventory "${destinationProvider}"
fi

ApplyNetworkMap
ApplyStorageMap

WaitMapReady networkmap "${MTV__NETWORK_MAP_NAME}"
WaitMapReady storagemap "${MTV__STORAGE_MAP_NAME}"

oc get networkmap,storagemap -n "${MTV__PROVIDER_NAMESPACE}" \
    >> "${ARTIFACT_DIR}/mtv-migration-maps-return-status.txt"
true
