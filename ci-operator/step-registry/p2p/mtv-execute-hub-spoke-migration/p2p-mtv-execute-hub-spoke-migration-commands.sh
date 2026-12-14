#!/bin/bash
#
# Execute bi-directional MTV cross-cluster live migration (CCLM) between the ACM hub and a spoke.
#
# The hub is simultaneously the MTV management plane (where Plans and Migrations are created)
# and a KubeVirt cluster that serves as a migration endpoint. The hub "host" provider
# (auto-created by MTV) represents the hub cluster itself.
#
# Two sequential directions:
#   Hub’Spoke: P2P__HS__VM_COUNT VMs (prefix MTV__HS__HUB_VM_PREFIX) from hub cluster ’ spoke.
#   Spoke’Hub: P2P__HS__VM_COUNT VMs (prefix MTV__HS__SPOKE_VM_PREFIX) from spoke ’ hub cluster.
#
# Each direction runs full CCLM preflights: providers and maps Ready, DecentralizedLiveMigration
# featureGate on both hub and spoke (patched via HCO when missing), virt-synchronization-controller
# Available on both, Submariner no-Globalnet check, inventory refresh, all source VMs Running,
# TCP probe to destination sync controller, storage class mapped.
#
# ACM hub kubeconfig (KUBECONFIG from ci-operator) is used for both MTV API operations and
# hub cluster KubeVirt/VM operations.
#
set -Eeuxo pipefail; shopt -s inherit_errexit

eval "$(
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    "${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac/libs/bash/common/EnsureReqs.sh
)"; EnsureReqs jq

if [[ -n "${SHARED_DIR}" && -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
    [[ $- == *x* ]] && isTracing=true || isTracing=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/proxy-conf.sh"
    [[ "${isTracing}" == 'true' ]] && set -x
fi

[[ -n "${KUBECONFIG}" ]]
[[ -r "${KUBECONFIG}" ]]

typeset -i vmCount="${P2P__HS__VM_COUNT}"
typeset -i migrationPollInterval="${MTV__HS__MIGRATION_POLL_INTERVAL_SECONDS}"
typeset -i syncStuckMinutes="${MTV__HS__SYNC_STUCK_MINUTES}"
typeset isCclmDebugMode="${P2P__CCLM__DEBUG_MODE:-false}"
# spokeKubeconfig the source (spoke-1) cluster kubeconfig for hub->spoke topologies.
# For spoke-spoke topologies this is the first spoke (source cluster).
typeset spokeKubeconfig=""
# destKubeconfig the destination cluster kubeconfig for spoke-spoke topologies.
# For hubspoke topologies this is always KUBECONFIG (the hub); resolved by ResolveSpokeKubeconfig.
typeset destKubeconfig=""

# Temp file for JUnit records (PASS/FAIL\tname\telapsed\t[msg]).
typeset -r junitFile="${TMPDIR:-/tmp}/hub-spoke-cclm-junit-$$.tsv"

# RedactOutput — mask URLs, IPv4 addresses, AWS node hostnames (ip-A-B-C-D.*), and
# remaining dotted hostnames (api.cluster.example) in oc/ssh error text and artifacts.
# Bare hostnames must be last: URL/IP substitutions run first so they are not
# double-matched. Example: "lookup api.ci.l2s4.p1.openshiftapps.com on 172.30.0.10:53"
# becomes "lookup <REDACTED-HOST> on <REDACTED-IP>:53".
function RedactOutput () {
    sed -E -e 's#https?://[^[:space:]]+#<REDACTED-URL>#g' \
        -e 's#ip-[0-9]+-[0-9]+-[0-9]+-[0-9]+[.a-z0-9-]*#<REDACTED-NODE>#g' \
        -e 's#[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+#<REDACTED-IP>#g' \
        -e 's#([a-z0-9]([a-z0-9-]*[a-z0-9])?\.){2,}[a-z]+#<REDACTED-HOST>#g'
}

# OcWithRedactedStderr — run a command with stdout unchanged and stderr passed through
# RedactOutput. Always uses /tmp (never TMPDIR/ARTIFACT_DIR) so unredacted oc errors
# cannot be collected as CI artifacts. xtrace is disabled so kubeconfig paths and
# command lines are not logged. A temp file is used instead of 2> >(RedactOutput >&2)
# because process substitution races under command substitution ($(...)).
function OcWithRedactedStderr () {
    typeset _wasTracing=''
    [[ $- == *x* ]] && _wasTracing=true || _wasTracing=false
    set +x

    typeset _errFile
    _errFile="$(mktemp /tmp/oc-stderr.XXXXXX)"
    typeset -i _rc=0
    "$@" 2>"${_errFile}" || _rc=$?
    if [[ -s "${_errFile}" ]]; then
        RedactOutput < "${_errFile}" >&2 || true
    fi
    rm -f "${_errFile}"

    if [[ "${_wasTracing}" == "true" ]]; then
        set -x
    fi
    return "${_rc}"
}

# MgmtOc ” run oc against the ACM hub, which is always the MTV management plane.
# The hub hosts Plans, Migrations, Providers, and Maps regardless of which clusters are
# the actual migration endpoints (hubspoke or spokespoke).
MgmtOc() {
    oc --kubeconfig="${KUBECONFIG}" "$@"
}
# SpokeOc ” run oc against spoke-1 (the source spoke for hubspoke or spoke-spoke topologies).
SpokeOc() {
    oc --kubeconfig="${spokeKubeconfig}" "$@"
}

# DestOc ” run oc against the destination cluster.
# For hubspoke: hub (KUBECONFIG) for spoke’hub, spoke (spokeKubeconfig) for hub’spoke.
# For spoke-spoke: spoke-2 (destKubeconfig).
# Note: for per-direction operations use the explicit srcKc/dstKc parameters instead.
DestOc() {
    oc --kubeconfig="${destKubeconfig}" "$@"
}

# ResolveSpokeKubeconfig ” resolve the source spoke kubeconfig from explicit env or SHARED_DIR index.
ResolveSpokeKubeconfig() {
    [[ -n "${SHARED_DIR}" ]]

    if [[ -n "${MTV__HS__SPOKE_KUBECONFIG}" ]]; then
        spokeKubeconfig="${MTV__HS__SPOKE_KUBECONFIG}"
    elif [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-${MTV__HS__SPOKE_INDEX}" ]]; then
        spokeKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${MTV__HS__SPOKE_INDEX}"
    elif [[ "${MTV__HS__SPOKE_INDEX}" == '1' && -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
        spokeKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
    else
        printf 'ERROR: Spoke kubeconfig not found for index %s\n' "${MTV__HS__SPOKE_INDEX}" >&2
        return 1
    fi
    [[ -r "${spokeKubeconfig}" ]]
}

# ResolveDestKubeconfig ” resolve the destination cluster kubeconfig for spoke-spoke topologies.
# For hubspoke topologies the destination is the hub (KUBECONFIG), which is always available.
# For spoke-spoke, P2P__DEST__KUBECONFIG or P2P__DEST__SPOKE_INDEX must be set.
ResolveDestKubeconfig() {
    [[ -n "${SHARED_DIR}" ]]

    if [[ -n "${P2P__DEST__KUBECONFIG}" ]]; then
        destKubeconfig="${P2P__DEST__KUBECONFIG}"
    elif [[ -n "${P2P__DEST__SPOKE_INDEX}" ]]; then
        if [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-${P2P__DEST__SPOKE_INDEX}" ]]; then
            destKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${P2P__DEST__SPOKE_INDEX}"
        else
            printf 'ERROR: Destination spoke kubeconfig not found for index %s\n' "${P2P__DEST__SPOKE_INDEX}" >&2
            return 1
        fi
    else
        printf 'ERROR: spoke-spoke direction requires P2P__DEST__KUBECONFIG or P2P__DEST__SPOKE_INDEX\n' >&2
        return 1
    fi
    [[ -r "${destKubeconfig}" ]]
}

# KcForCluster ” return kubeconfig path for a cluster role label.
KcForCluster() {
    typeset cluster="${1:?}"
    case "${cluster}" in
        hub|mgmt) printf '%s' "${KUBECONFIG}" ;;
        spoke)    printf '%s' "${spokeKubeconfig}" ;;
        dest)     printf '%s' "${destKubeconfig}" ;;
        *) : "Unknown cluster label: ${cluster}" >&2; return 1 ;;
    esac
}

# ----------------------------- Preflight functions ----------------------------

# WaitProviderReady ” gate until MTV Provider is Ready.
WaitProviderReady() {
    typeset providerName="${1:?}"
    MgmtOc wait "provider/${providerName}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PLAN_READY_TIMEOUT}" 1>/dev/null
    true
}

# WaitMapReady ” gate until NetworkMap or StorageMap is Ready.
WaitMapReady() {
    typeset kind="${1:?}"
    typeset name="${2:?}"
    MgmtOc wait "${kind}/${name}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PLAN_READY_TIMEOUT}" 1>/dev/null
    true
}

# PreflightHub ” both providers and both maps must be Ready before Plan creation.
PreflightHub() {
    typeset srcProvider="${1:?}"
    typeset dstProvider="${2:?}"
    typeset netMapName="${3:?}"
    typeset storMapName="${4:?}"

    WaitProviderReady "${srcProvider}"
    : "▸ src provider check: rc=$?"
    WaitProviderReady "${dstProvider}"
    : "▸ dst provider check: rc=$?"
    WaitMapReady networkmap "${netMapName}"
    : "▸ network map check: rc=$?"
    WaitMapReady storagemap "${storMapName}"
    true
}

# HasDecentralizedLiveMigrationGate ” check KubeVirt featureGate presence on a cluster.
HasDecentralizedLiveMigrationGate() {
    typeset kc="${1:?}"

    oc --kubeconfig="${kc}" get kubevirt "${MTV__HS__KUBEVIRT_NAME}" \
        -n "${MTV__HS__CNV_NAMESPACE}" -o json \
        | jq -e '.spec.configuration.developerConfiguration.featureGates // [] | contains(["DecentralizedLiveMigration"])' \
        > /dev/null
}

# WaitForDecentralizedLiveMigrationGate ” poll KubeVirt until gate appears.
WaitForDecentralizedLiveMigrationGate() {
    typeset kc="${1:?}"
    typeset -i deadline=$((SECONDS + 600))

    while (( SECONDS < deadline )); do
        HasDecentralizedLiveMigrationGate "${kc}" && return 0
        sleep 10
    done
    false
}

# EnsureDecentralizedLiveMigrationGate ” enable CCLM gate via HCO; wait for KubeVirt sync.
EnsureDecentralizedLiveMigrationGate() {
    typeset kc="${1:?}"
    typeset clusterLabel="${2:?}"
    typeset hcoGate=''

    HasDecentralizedLiveMigrationGate "${kc}" && return 0
    : "Enabling DecentralizedLiveMigration featureGate on ${clusterLabel}"

    hcoGate="$(oc --kubeconfig="${kc}" get hyperconverged "${MTV__HS__HCO_NAME}" \
        -n "${MTV__HS__CNV_NAMESPACE}" \
        -o jsonpath='{.spec.featureGates.decentralizedLiveMigration}' || true)"
    if [[ "${hcoGate}" != 'true' ]]; then
        oc --kubeconfig="${kc}" patch hyperconverged "${MTV__HS__HCO_NAME}" \
            -n "${MTV__HS__CNV_NAMESPACE}" \
            --type merge -p '{"spec":{"featureGates":{"decentralizedLiveMigration":true}}}'
    fi

    WaitForDecentralizedLiveMigrationGate "${kc}" && return 0

    # Do NOT fall back to patching KubeVirt directly: a merge patch would
    # replace the entire featureGates array with only DecentralizedLiveMigration,
    # potentially disabling other HCO-managed gates and corrupting cluster state.
    printf 'ERROR: HCO did not propagate DecentralizedLiveMigration featureGate on %s\n' \
        "${clusterLabel}" >&2
    return 1
}

# MaybeEnsureDecentralizedLiveMigration ” enable CCLM gate on both source and destination clusters.
# Takes srcKc and dstKc so the function is topology-agnostic (hubspoke or spokespoke).
MaybeEnsureDecentralizedLiveMigration() {
    typeset srcKc="${1:?}"
    typeset dstKc="${2:?}"
    [[ "${MTV__HS__PLAN_TYPE}" != 'live' ]] && return 0
    [[ "${MTV__HS__ENSURE_DECENTRALIZED_LIVE_MIGRATION}" != 'true' ]] && return 0

    EnsureDecentralizedLiveMigrationGate "${srcKc}" 'src'
    EnsureDecentralizedLiveMigrationGate "${dstKc}" 'dst'
    true
}

# WaitForSyncControllerReady ” CCLM requires virt-synchronization-controller on both clusters.
WaitForSyncControllerReady() {
    typeset kc="${1:?}"
    typeset clusterLabel="${2:?}"

    : "Waiting for virt-synchronization-controller on ${clusterLabel}"
    oc --kubeconfig="${kc}" wait deployment/virt-synchronization-controller \
        -n "${MTV__HS__CNV_NAMESPACE}" --for=condition=Available \
        --timeout="${MTV__HS__SYNC_CONTROLLER_WAIT}" 1>/dev/null
    true
}

# MaybeWaitForSyncControllers ” wait for sync controllers on both source and destination clusters.
# Takes srcKc and dstKc so the function is topology-agnostic (hubspoke or spokespoke).
MaybeWaitForSyncControllers() {
    typeset srcKc="${1:?}"
    typeset dstKc="${2:?}"
    [[ "${MTV__HS__PLAN_TYPE}" != 'live' ]] && return 0

    WaitForSyncControllerReady "${srcKc}" 'src'
    WaitForSyncControllerReady "${dstKc}" 'dst'
    true
}

# PreflightCclm ” verify ForkliftController CCLM gate and KubeVirt featureGates.
PreflightCclm() {
    typeset srcKc="${1:?}"
    typeset dstKc="${2:?}"
    typeset fcGate='' envVal=''

    [[ "${MTV__HS__PLAN_TYPE}" != 'live' ]] && return 0

    fcGate="$(MgmtOc get "forkliftcontroller/${MTV__HS__FORKLIFT_CONTROLLER_NAME}" \
        -n "${MTV__NAMESPACE}" \
        -o jsonpath='{.spec.feature_ocp_live_migration}' || true)"
    [[ "${fcGate}" == 'true' ]] || {
        printf "ERROR: ForkliftController feature_ocp_live_migration is not enabled (got '%s')\n" "${fcGate}" >&2
        return 1
    }

    envVal="$(MgmtOc get "deployment/${MTV__HS__FORKLIFT_CONTROLLER_NAME}" \
        -n "${MTV__NAMESPACE}" \
        -o jsonpath='{.spec.template.spec.containers[*].env[?(@.name=="FEATURE_OCP_LIVE_MIGRATION")].value}' \
        || true)"
    [[ "${envVal}" == 'true' ]] || {
        printf "ERROR: ForkliftController deployment FEATURE_OCP_LIVE_MIGRATION env is not true (got '%s')\n" "${envVal}" >&2
        return 1
    }

    HasDecentralizedLiveMigrationGate "${srcKc}"
    HasDecentralizedLiveMigrationGate "${dstKc}"
}

# PreflightSubmarinerNoGlobalnet ” Globalnet breaks raw pod-IP sync routing.
PreflightSubmarinerNoGlobalnet() {
    typeset kc="${1:?}"
    typeset clusterLabel="${2:?}"

    # Submariner Globalnet daemonset should NOT exist; ! inverts exit code.
    ! oc --kubeconfig="${kc}" get daemonset submariner-globalnet \
        -n submariner-operator 1>/dev/null
}

# MaybePreflightSubmarinerNoGlobalnet ” check both source and destination clusters.
# Takes srcKc and dstKc so the function is topology-agnostic (hubspoke or spokespoke).
MaybePreflightSubmarinerNoGlobalnet() {
    typeset srcKc="${1:?}"
    typeset dstKc="${2:?}"
    [[ "${MTV__HS__PLAN_TYPE}" != 'live' ]] && return 0

    PreflightSubmarinerNoGlobalnet "${srcKc}" 'src'
    PreflightSubmarinerNoGlobalnet "${dstKc}" 'dst'
    true
}

# RefreshProviderInventory ” re-scan cluster KubeVirt inventory before live Plan validation.
RefreshProviderInventory() {
    typeset providerName="${1:?}"
    typeset ts=''

    ts="$(date -u +%s)"
    MgmtOc annotate "provider/${providerName}" -n "${MTV__NAMESPACE}" \
        "forklift.konveyor.io/inventory-refresh=${ts}" --overwrite
}

# RefreshProvidersForLivePlan ” providers must reflect current KubeVirt feature gates.
RefreshProvidersForLivePlan() {
    typeset srcProvider="${1:?}"
    typeset dstProvider="${2:?}"

    [[ "${MTV__HS__PLAN_TYPE}" != 'live' ]] && return 0

    RefreshProviderInventory "${srcProvider}"
    RefreshProviderInventory "${dstProvider}"
    MgmtOc wait "provider/${srcProvider}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PROVIDER_INVENTORY_REFRESH_WAIT}" 1>/dev/null
    MgmtOc wait "provider/${dstProvider}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PROVIDER_INVENTORY_REFRESH_WAIT}" 1>/dev/null
    true
}

# PreflightAllSourceVmsRunning ” all source VMs must be Running for live migration.
PreflightAllSourceVmsRunning() {
    typeset kc="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset vmNs="${3:?}"
    typeset -i i
    typeset phase

    for ((i = 1; i <= vmCount; i++)); do
        typeset vmName="${vmPrefix}-${i}"
        oc --kubeconfig="${kc}" get "virtualmachine/${vmName}" -n "${vmNs}" 1>/dev/null

        if [[ "${MTV__HS__PLAN_TYPE}" == 'live' ]]; then
            phase="$(oc --kubeconfig="${kc}" get "virtualmachineinstance/${vmName}" -n "${vmNs}" \
                -o jsonpath='{.status.phase}' || true)"
            [[ "${phase}" == 'Running' ]] || {
                printf "ERROR: Source VM %s is not Running (phase='%s')\n" "${vmName}" "${phase}" >&2
                return 1
            }
        fi
    done
}

# GetVmRootDiskStorageClass ” resolve root disk StorageClass from first source VM.
GetVmRootDiskStorageClass() {
    typeset kc="${1:?}"
    typeset vmName="${2:?}"
    typeset vmNs="${3:?}"
    typeset dvName='' pvcName='' scName=''

    dvName="$(oc --kubeconfig="${kc}" get "virtualmachine/${vmName}" -n "${vmNs}" -o json \
        | jq -r 'first(.spec.template.spec.volumes[]?.dataVolume.name // empty) // ""')"
    [[ -z "${dvName}" ]] && dvName="${vmName}-rootdisk"

    pvcName="$(oc --kubeconfig="${kc}" get "datavolume/${dvName}" -n "${vmNs}" \
        -o jsonpath='{.status.claimName}' || true)"
    [[ -z "${pvcName}" ]] && pvcName="${dvName}"

    scName="$(oc --kubeconfig="${kc}" get "persistentvolumeclaim/${pvcName}" -n "${vmNs}" \
        -o jsonpath='{.spec.storageClassName}' || true)"
    [[ -n "${scName}" ]] && printf '%s' "${scName}" && return 0

    # No fallback to a namespace-wide storage class: returning an unrelated SC
    # would silently pass the StorageMap preflight for a different VM's disk.
    printf 'Unable to resolve root-disk StorageClass for %s in namespace %s\n' \
        "${vmName}" "${vmNs}" >&2
    return 1
}

# PreflightVmStorageMapped ” first VM root disk StorageClass must be in StorageMap.
PreflightVmStorageMapped() {
    typeset srcKc="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset vmNs="${3:?}"
    typeset storMapName="${4:?}"
    typeset vmSc='' scUid='' mapJson='' mapped=''

    vmSc="$(GetVmRootDiskStorageClass "${srcKc}" "${vmPrefix}-1" "${vmNs}")"
    [[ -n "${vmSc}" ]]

    scUid="$(oc --kubeconfig="${srcKc}" get "storageclass/${vmSc}" \
        -o jsonpath='{.metadata.uid}' || true)"
    mapJson="$(MgmtOc get "storagemap/${storMapName}" -n "${MTV__NAMESPACE}" -o json)"
    mapped="$(jq -r --arg sc "${vmSc}" --arg uid "${scUid}" \
        '[.spec.map[]? | select(.source.name == $sc or (.source.id != null and .source.id == $uid))] | length > 0' \
        <<<"${mapJson}")"
    [[ "${mapped}" == 'true' ]]
}

# ----------------------------- Plan / Migration functions ---------------------

# CleanupDestinationStaleResources ” remove VM/DV/PVC left on the destination
# cluster after a previous migration leg, preventing MTV PrepareTarget from
# failing with "Target VM already exists" / "MAC address conflicts" on re-runs.
# For the spoke’hub direction, stale spoke-vm-N objects from a prior run land
# in the hub destination namespace and must be cleared before Plan creation.
# Skips per-VM cleanup when the destination VMI is already Running (idempotent).
CleanupDestinationStaleResources() {
    typeset dstKc="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset vmNs="${3:?}"
    typeset -i count="${4:?}"
    typeset -i i

    for ((i = 1; i <= count; i++)); do
        typeset vmName="${vmPrefix}-${i}"
        typeset dvName="${vmName}-rootdisk"

        typeset vmiPhase
        vmiPhase="$(OcWithRedactedStderr oc --kubeconfig="${dstKc}" get "virtualmachineinstance/${vmName}" \
            -n "${vmNs}" -o jsonpath='{.status.phase}' || true)"
        [[ "${vmiPhase}" == 'Running' ]] && continue

        OcWithRedactedStderr oc --kubeconfig="${dstKc}" patch "virtualmachine/${vmName}" -n "${vmNs}" \
            --type merge -p '{"metadata":{"finalizers":null}}' 1>/dev/null || true
        OcWithRedactedStderr oc --kubeconfig="${dstKc}" patch "virtualmachineinstance/${vmName}" -n "${vmNs}" \
            --type merge -p '{"metadata":{"finalizers":null}}' 1>/dev/null || true

        oc --kubeconfig="${dstKc}" delete "virtualmachine/${vmName}" -n "${vmNs}" \
            --ignore-not-found --wait=false 1>/dev/null || true
        oc --kubeconfig="${dstKc}" delete "virtualmachineinstance/${vmName}" -n "${vmNs}" \
            --ignore-not-found --wait=false 1>/dev/null || true
        oc --kubeconfig="${dstKc}" delete "datavolume/${dvName}" -n "${vmNs}" \
            --ignore-not-found --wait=false 1>/dev/null || true

        typeset pvcName
        while read -r pvcName; do
            [[ -n "${pvcName}" ]] || continue
            oc --kubeconfig="${dstKc}" patch "persistentvolumeclaim/${pvcName}" -n "${vmNs}" \
                --type merge -p '{"metadata":{"finalizers":null}}' 1>/dev/null || true
            oc --kubeconfig="${dstKc}" delete "persistentvolumeclaim/${pvcName}" -n "${vmNs}" \
                --ignore-not-found --wait=false 1>/dev/null || true
        done < <(OcWithRedactedStderr oc --kubeconfig="${dstKc}" get pvc -n "${vmNs}" -o json \
            | jq -r --arg dv "${dvName}" \
                '.items[].metadata.name | select(. == $dv or . == ("prime-" + $dv))'  \
            || true)

        OcWithRedactedStderr oc --kubeconfig="${dstKc}" wait --for=delete "virtualmachineinstance/${vmName}" \
            -n "${vmNs}" --timeout=2m 1>/dev/null || true
        OcWithRedactedStderr oc --kubeconfig="${dstKc}" wait --for=delete "virtualmachine/${vmName}" \
            -n "${vmNs}" --timeout=2m 1>/dev/null || true
        OcWithRedactedStderr oc --kubeconfig="${dstKc}" wait --for=delete "datavolume/${dvName}" \
            -n "${vmNs}" --timeout=3m 1>/dev/null || true
    done
    true
}

# BuildVmsJson ” build the Plan spec.vms JSON array from VM prefix and count.
BuildVmsJson() {
    typeset vmPrefix="${1:?}"
    typeset vmNs="${2:?}"
    typeset -i i
    typeset vmsJson='[]'

    for ((i = 1; i <= vmCount; i++)); do
        vmsJson="$(jq -c \
            --arg name "${vmPrefix}-${i}" \
            --arg ns   "${vmNs}" \
            '. += [{"name": $name, "namespace": $ns}]' <<< "${vmsJson}")"
    done
    printf '%s' "${vmsJson}"
}

# ApplyPlan ” create or update MTV Plan CR with multiple VMs on the hub.
ApplyPlan() {
    typeset planName="${1:?}"
    typeset srcProvider="${2:?}"
    typeset dstProvider="${3:?}"
    typeset netMapName="${4:?}"
    typeset storMapName="${5:?}"
    typeset targetNs="${6:?}"
    typeset vmsJson="${7:?}"

    jq -cn \
        --arg name     "${planName}" \
        --arg ns       "${MTV__NAMESPACE}" \
        --arg srcProv  "${srcProvider}" \
        --arg dstProv  "${dstProvider}" \
        --arg netMap   "${netMapName}" \
        --arg storMap  "${storMapName}" \
        --arg tgtNs    "${targetNs}" \
        --argjson vms  "${vmsJson}" \
        --arg planType "${MTV__HS__PLAN_TYPE}" \
        '{
            apiVersion: "forklift.konveyor.io/v1beta1",
            kind: "Plan",
            metadata: {name: $name, namespace: $ns},
            spec: {
                provider: {
                    source:      {name: $srcProv, namespace: $ns},
                    destination: {name: $dstProv, namespace: $ns}
                },
                targetNamespace: $tgtNs,
                map: {
                    network: {name: $netMap, namespace: $ns},
                    storage: {name: $storMap, namespace: $ns}
                },
                vms: $vms,
                type: $planType
            }
        }' | MgmtOc create -f - --dry-run=client -o yaml --save-config | MgmtOc apply -f -
}

# WaitPlanReady ” wait for Plan Ready condition.
WaitPlanReady() {
    typeset planName="${1:?}"
    MgmtOc wait "plan/${planName}" -n "${MTV__NAMESPACE}" \
        --for=condition=Ready --timeout="${MTV__HS__PLAN_READY_TIMEOUT}" 1>/dev/null
    true
}

# ApplyMigration ” create Migration CR referencing the Plan.
ApplyMigration() {
    typeset migName="${1:?}"
    typeset planName="${2:?}"

    {
        MgmtOc create -f - --dry-run=client -o yaml --save-config
    } <<EOF | MgmtOc apply -f -
apiVersion: forklift.konveyor.io/v1beta1
kind: Migration
metadata:
  name: ${migName}
  namespace: ${MTV__NAMESPACE}
spec:
  plan:
    name: ${planName}
    namespace: ${MTV__NAMESPACE}
EOF
}

# ParseOcWaitDurationSeconds ” convert oc wait duration (2h, 15m) to seconds.
ParseOcWaitDurationSeconds() {
    typeset duration="${1:?}"
    if [[ "${duration}" =~ ^([0-9]+)h$ ]]; then
        printf '%d\n' $(( BASH_REMATCH[1] * 3600 ))
    elif [[ "${duration}" =~ ^([0-9]+)m$ ]]; then
        printf '%d\n' $(( BASH_REMATCH[1] * 60 ))
    elif [[ "${duration}" =~ ^([0-9]+)s$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        printf '%d\n' 7200
    fi
}

# PrintMigrationPipeline ” log migration VM pipeline phases.
PrintMigrationPipeline() {
    typeset migName="${1:?}"
    MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" \
        -o jsonpath='{range .status.vms[*]}{.name}{"\n"}{range .pipeline[*]}  {.name}: {.phase}{"\n"}{end}{"\n"}{end}' \
        || true
}

# MigrationPipelinePhase ” read one pipeline step phase for a VM.
MigrationPipelinePhase() {
    typeset migName="${1:?}"
    typeset vmName="${2:?}"
    typeset stepName="${3:?}"
    typeset migJson='' phase=''

    migJson="$(MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" -o json || true)"
    [[ -n "${migJson}" ]] || return 0

    phase="$(jq -r --arg vm "${vmName}" --arg step "${stepName}" \
        'first(.status.vms[]? | select(.name == $vm) | .pipeline[]? | select(.name == $step) | .phase)' \
        <<<"${migJson}")"
    [[ -n "${phase}" && "${phase}" != "null" ]] && printf '%s' "${phase}"
}

# CheckSyncStuck ” fail early when Synchronization stays stuck beyond threshold.
CheckSyncStuck() {
    typeset migName="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset srcKc="${3:?}"
    typeset srcNs="${4:?}"
    typeset dstKc="${5:?}"
    typeset dstNs="${6:?}"
    typeset -n syncStartedAtRef="${7:?}"

    [[ "${MTV__HS__PLAN_TYPE}" != 'live' ]] && return 0
    (( syncStuckMinutes > 0 )) || return 0

    typeset syncPhase=''
    syncPhase="$(MigrationPipelinePhase "${migName}" "${vmPrefix}-1" 'Synchronization')"
    [[ "${syncPhase}" == 'Running' ]] || {
        syncStartedAtRef=0
        return 0
    }

    (( syncStartedAtRef )) || syncStartedAtRef="${SECONDS}"

    if (( SECONDS - syncStartedAtRef < syncStuckMinutes * 60 )); then
        return 0
    fi

    typeset srcVmimPhase='' destVmimPhase=''
    srcVmimPhase="$(oc --kubeconfig="${srcKc}" get vmim -n "${srcNs}" \
        -o jsonpath='{.items[0].status.phase}' || true)"
    destVmimPhase="$(oc --kubeconfig="${dstKc}" get vmim -n "${dstNs}" \
        -o jsonpath='{.items[0].status.phase}' || true)"

    if [[ "${srcVmimPhase}" == 'Synchronizing' && "${destVmimPhase}" == 'WaitingForSync' ]]; then
        : "Sync stuck >${syncStuckMinutes}m for ${migName} (src=${srcVmimPhase}, dst=${destVmimPhase})"
        return 1
    fi

    return 0
}

# WaitMigrationSucceeded ” poll until Migration Succeeded or Failed.
WaitMigrationSucceeded() {
    typeset migName="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset srcKc="${3:?}"
    typeset srcNs="${4:?}"
    typeset dstKc="${5:?}"
    typeset dstNs="${6:?}"
    # shellcheck disable=SC2034  # syncStartedAt passed by name to CheckSyncStuck (nameref at line 661)
    typeset -i deadline syncStartedAt=0
    typeset succeededStatus='' failedStatus='' msg=''

    deadline=$((SECONDS + $(ParseOcWaitDurationSeconds "${MTV__HS__MIGRATION_TIMEOUT}")))

    # Fail fast if ApplyMigration never created the CR (avoids hours of NotFound polls).
    MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" -o name >/dev/null || return 1

    while (( SECONDS < deadline )); do
        succeededStatus="$(MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" \
            -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' || true)"
        failedStatus="$(MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" \
            -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' || true)"
        msg="$(MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" \
            -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].message}' || true)"

        [[ "${succeededStatus}" == 'True' ]] && return 0

        if [[ "${failedStatus}" == 'True' ]]; then
            MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" \
                -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.status}{" ” "}{.message}{"\n"}{end}' \
                1>&2 || true
            PrintMigrationPipeline "${migName}" 1>&2
            return 1
        fi

        CheckSyncStuck "${migName}" "${vmPrefix}" \
            "${srcKc}" "${srcNs}" "${dstKc}" "${dstNs}" syncStartedAt

        PrintMigrationPipeline "${migName}"
        : "Migration ${migName} in progress${msg:+: ${msg}} (${SECONDS}/${deadline}s)"
        sleep "${migrationPollInterval}"
    done

    false
}

# VerifyAllVmsMigrated ” all destination VMIs must be Running after migration.
VerifyAllVmsMigrated() {
    typeset dstKc="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset vmNs="${3:?}"
    typeset -i i
    typeset phase

    for ((i = 1; i <= vmCount; i++)); do
        typeset vmName="${vmPrefix}-${i}"
        phase="$(oc --kubeconfig="${dstKc}" get "virtualmachineinstance/${vmName}" -n "${vmNs}" \
            -o jsonpath='{.status.phase}' || true)"
        [[ "${phase}" == 'Running' ]] || {
            printf "ERROR: Migrated VM %s not Running on destination (phase='%s')\n" "${vmName}" "${phase}" >&2
            return 1
        }
    done
}

# ----------------------------- JUnit helpers ----------------------------------

# On failure, exit the enclosing subshell (do not return): with an ERR trap set,
# a non-zero return from a function does not reliably stop later steps under set -e.
JStep() {
    typeset name="${1:?}"; shift
    typeset -i t0=$SECONDS rc=0
    # A function on the LHS of || runs with errexit disabled; the subshell keeps set -e active.
    set +e
    ( set -e; "$@" )
    rc=$?
    set -e
    typeset -i elapsed=$(( SECONDS - t0 ))
    if (( rc == 0 )); then
        printf 'PASS\t%s\t%d\t\n' "${name}" "${elapsed}" >> "${junitFile}"
        return 0
    fi
    printf 'FAIL\t%s\t%d\tFailed (rc=%d); see diagnostics in hub-spoke-migration-diagnostics/\n' \
        "${name}" "${elapsed}" "${rc}" >> "${junitFile}"
    exit "${rc}"
}

# XmlEscape — replace XML special characters for attribute/text values.
function XmlEscape () {
    typeset s="${1}"
    s="${s//&/\&amp;}"
    s="${s//</\&lt;}"
    s="${s//>/\&gt;}"
    s="${s//\"/\&quot;}"
    s="${s//\'/\&apos;}"
    printf '%s' "${s}"
}

WriteJunit() {
    [[ -n "${ARTIFACT_DIR}" ]] || return 0
    [[ -f "${junitFile}" ]] || return 0

    typeset xmlFile="${ARTIFACT_DIR}/junit_hub_spoke_cclm_migration.xml"
    mkdir -p "${ARTIFACT_DIR}"

    typeset -i total=0 failures=0 totalTime=0
    typeset status name elapsed failMsg

    while IFS=$'\t' read -r status name elapsed failMsg; do
        (( total++ )) || true
        (( totalTime += elapsed )) || true
        [[ "${status}" == 'FAIL' ]] && (( failures++ )) || true
    done < "${junitFile}"

    {
        typeset suiteName="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}hub-spoke-cclm-migration"
        typeset escapedSuiteName; escapedSuiteName="$(XmlEscape "${suiteName}")"
        printf '<?xml version="1.0" encoding="UTF-8"?>\n'
        printf '<testsuite name="%s" tests="%d" failures="%d" errors="0" skipped="0" time="%d">\n' \
            "${escapedSuiteName}" "${total}" "${failures}" "${totalTime}"
        while IFS=$'\t' read -r status name elapsed failMsg; do
            typeset escapedName; escapedName="$(XmlEscape "${name}")"
            printf '  <testcase name="%s" classname="%s" time="%d">\n' \
                "${escapedName}" "${escapedSuiteName}" "${elapsed}"
            if [[ "${status}" == 'FAIL' ]]; then
                typeset escapedMsg; escapedMsg="$(XmlEscape "${failMsg}")"
                printf '    <failure message="%s">%s</failure>\n' \
                    "${escapedMsg}" "${escapedMsg}"
            fi
            printf '  </testcase>\n'
        done < "${junitFile}"
        printf '</testsuite>\n'
    } > "${xmlFile}"

    : "JUnit XML written ’ ${xmlFile} (${total} tests, ${failures} failures, ${totalTime}s total)"
    rm -f "${junitFile}"
}

# ----------------------------- Diagnostics ------------------------------------

DumpDirectionDiagnostics() {
    typeset direction="${1:?}"
    typeset planName="${2:?}"
    typeset migName="${3:?}"
    typeset srcKc="${4:?}"
    typeset dstKc="${5:?}"
    typeset srcNs="${6:?}"
    typeset dstNs="${7:?}"
    typeset vmPrefix="${8:?}"

    [[ -n "${ARTIFACT_DIR}" ]] || return 0
    typeset dirDiag="${ARTIFACT_DIR}/hub-spoke-migration-diagnostics/${direction}"
    mkdir -p "${dirDiag}"

    set +x
    MgmtOc get plan,migration,networkmap,storagemap,provider -n "${MTV__NAMESPACE}" -o json \
        | jq '[.items[]? | {name: .metadata.name, kind: .kind, namespace: .metadata.namespace, phase: (.status.phase // null), conditions: [.status.conditions[]? | {type, status, reason}], created: .metadata.creationTimestamp}]' \
        > "${dirDiag}/hub-mtv-resources.json" 2>&1 || true
    MgmtOc get "plan/${planName}" -n "${MTV__NAMESPACE}" -o json \
        | jq '{name: .metadata.name, phase: (.status.phase // null), conditions: [.status.conditions[]? | {type, status, reason, message: (.message | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>") | gsub("https?://[^\\s\"]+"; "<REDACTED-URL>"))}], vms: [.spec.vms[]? | {name: .name}], targetNamespace: .spec.targetNamespace}' \
        > "${dirDiag}/plan-status.json" 2>&1 || true
    MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" -o json \
        | jq '{name: .metadata.name, phase: (.status.phase // null), conditions: [.status.conditions[]? | {type, status, reason, message: (.message | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>") | gsub("https?://[^\\s\"]+"; "<REDACTED-URL>"))}], started: .metadata.creationTimestamp}' \
        > "${dirDiag}/migration-status.json" 2>&1 || true
    MgmtOc get events -n "${MTV__NAMESPACE}" --sort-by='.lastTimestamp' -o json \
        | jq '[.items[]? | {type, reason, regarding: (.regarding.name // .involvedObject.name), message: (.message | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>") | gsub("https?://[^\\s\"]+"; "<REDACTED-URL>") | gsub("token=[^&\\s]+"; "token=<REDACTED>"))}]' \
        > "${dirDiag}/hub-mtv-events.json" 2>&1 || true
    set -x

    typeset -i i
    for ((i = 1; i <= vmCount; i++)); do
        typeset vmName="${vmPrefix}-${i}"
        set +x
        {
            OcWithRedactedStderr oc --kubeconfig="${srcKc}" get "virtualmachine/${vmName}" \
                -n "${srcNs}" -o json \
                | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
            OcWithRedactedStderr oc --kubeconfig="${srcKc}" get "virtualmachineinstance/${vmName}" \
                -n "${srcNs}" -o json \
                | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
            OcWithRedactedStderr oc --kubeconfig="${dstKc}" get "virtualmachine/${vmName}" \
                -n "${dstNs}" -o json \
                | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
            OcWithRedactedStderr oc --kubeconfig="${dstKc}" get "virtualmachineinstance/${vmName}" \
                -n "${dstNs}" -o json \
                | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
        } > "${dirDiag}/vm-${i}-status.json" 2>&1
        set -x
    done

    # VMIM status: allowlist only name/phase/conditions — no podIPs, node names, or annotations.
    OcWithRedactedStderr oc --kubeconfig="${srcKc}" get vmim -n "${srcNs}" -o json \
        | jq '[.items[] | {name: .metadata.name, phase: .status.phase, conditions: (.status.conditions // [])}]' \
        > "${dirDiag}/source-vmim-status.json" 2>&1 || true
    OcWithRedactedStderr oc --kubeconfig="${dstKc}" get vmim -n "${dstNs}" -o json \
        | jq '[.items[] | {name: .metadata.name, phase: .status.phase, conditions: (.status.conditions // [])}]' \
        > "${dirDiag}/dest-vmim-status.json" 2>&1 || true
    # virt-controller: errors and warnings only — strip lines containing IPs/hostnames.
    OcWithRedactedStderr oc --kubeconfig="${srcKc}" logs -n "${MTV__HS__CNV_NAMESPACE}" \
        -l kubevirt.io=virt-controller --tail=200 \
        | grep -E '^[EW][0-9]' \
        > "${dirDiag}/source-virt-controller-errors.log" 2>&1 || true
    OcWithRedactedStderr oc --kubeconfig="${dstKc}" logs -n "${MTV__HS__CNV_NAMESPACE}" \
        -l kubevirt.io=virt-controller --tail=200 \
        | grep -E '^[EW][0-9]' \
        > "${dirDiag}/dest-virt-controller-errors.log" 2>&1 || true
}

DumpDiagnostics() {
    typeset fwdTargetNs="${1:-${_fwdVmNs:-${MTV__HS__HUB_VM_NAMESPACE}}}"
    typeset revTargetNs="${2:-${_revVmNs:-${MTV__HS__SPOKE_VM_NAMESPACE}}}"
    if [[ "${cclmDirection}" == 'spoke-to-spoke' || "${cclmDirection}" == 'spoke-round-trip-ss' ]]; then
        [[ -n "${_fwdPlan}" ]] || {
            printf 'ERROR: spoke-spoke requires MTV__FWD__PLAN (or MTV__HS__HUB_TO_SPOKE_PLAN fallback)\n' >&2
            return 0
        }
        [[ -n "${_fwdMig}" ]] || {
            printf 'ERROR: spoke-spoke requires MTV__FWD__MIGRATION (or MTV__HS__HUB_TO_SPOKE_MIGRATION fallback)\n' >&2
            return 0
        }
    fi

    if [[ "${cclmDirection}" == 'spoke-round-trip-ss' ]]; then
        [[ -n "${_revPlan}" ]] || {
            printf 'WARNING: _revPlan is empty – spoke-spoke reverse diagnostics will be incomplete\n' >&2
            return 0
        }
    fi

    case "${cclmDirection}" in
    (both)
        # Leg 1 spoke→hub: same spoke-VM set, source on spoke.
        DumpDirectionDiagnostics "spoke-to-hub" \
            "${_revPlan:-${MTV__HS__SPOKE_TO_HUB_PLAN}}" "${_revMig:-${MTV__HS__SPOKE_TO_HUB_MIGRATION}}" \
            "${spokeKubeconfig}" "${KUBECONFIG}" \
            "${_revVmNs:-${MTV__HS__SPOKE_VM_NAMESPACE}}" "${revTargetNs}" \
            "${_revVmPrefix:-${MTV__HS__SPOKE_VM_PREFIX}}" || true
        # Leg 2 hub→spoke return: same spoke VMs now on hub after leg 1.
        # Use _revVmPrefix (spoke-vm prefix) and revTargetNs (where VMs landed on hub)
        # not _fwdVmPrefix (hub-vm) which only exists when P2P__HS__CREATE_HUB_VMS=true.
        DumpDirectionDiagnostics "hub-to-spoke-return" \
            "${_fwdPlan:-${MTV__HS__HUB_TO_SPOKE_PLAN}}" "${_fwdMig:-${MTV__HS__HUB_TO_SPOKE_MIGRATION}}" \
            "${KUBECONFIG}" "${spokeKubeconfig}" \
            "${revTargetNs}" "${fwdTargetNs}" \
            "${_revVmPrefix:-${MTV__HS__SPOKE_VM_PREFIX}}" || true
        ;;
    (spoke-to-hub)
        DumpDirectionDiagnostics "spoke-to-hub" \
            "${_revPlan:-${MTV__HS__SPOKE_TO_HUB_PLAN}}" "${_revMig:-${MTV__HS__SPOKE_TO_HUB_MIGRATION}}" \
            "${spokeKubeconfig}" "${KUBECONFIG}" \
            "${_revVmNs:-${MTV__HS__SPOKE_VM_NAMESPACE}}" "${revTargetNs}" \
            "${_revVmPrefix:-${MTV__HS__SPOKE_VM_PREFIX}}" || true
        ;;
    (hub-to-spoke)
        DumpDirectionDiagnostics "hub-to-spoke" \
            "${_fwdPlan:-${MTV__HS__HUB_TO_SPOKE_PLAN}}" "${_fwdMig:-${MTV__HS__HUB_TO_SPOKE_MIGRATION}}" \
            "${KUBECONFIG}" "${spokeKubeconfig}" \
            "${_fwdVmNs:-${MTV__HS__HUB_VM_NAMESPACE}}" "${fwdTargetNs}" \
            "${_fwdVmPrefix:-${MTV__HS__HUB_VM_PREFIX}}" || true
        ;;
    (spoke-to-spoke)
        DumpDirectionDiagnostics "spoke-to-spoke" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${spokeKubeconfig}" "${destKubeconfig}" \
            "${_fwdVmNs}" "${fwdTargetNs}" \
            "${_fwdVmPrefix}" || true
        ;;
    (spoke-round-trip-ss)
        DumpDirectionDiagnostics "spoke-to-spoke-fwd" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${spokeKubeconfig}" "${destKubeconfig}" \
            "${_fwdVmNs}" "${fwdTargetNs}" \
            "${_fwdVmPrefix}" || true
        DumpDirectionDiagnostics "spoke-to-spoke-rev" \
            "${_revPlan}" "${_revMig}" \
            "${destKubeconfig}" "${spokeKubeconfig}" \
            "${fwdTargetNs}" "${revTargetNs}" \
            "${_fwdVmPrefix}" || true
        ;;
    esac
    true
}

# ----------------------------- Per-direction migration orchestrator ------------

RunOneMigrationDirection() {
    typeset direction="${1:?}"
    typeset srcProvider="${2:?}"
    typeset dstProvider="${3:?}"
    typeset netMapName="${4:?}"
    typeset storMapName="${5:?}"
    typeset planName="${6:?}"
    typeset migName="${7:?}"
    typeset vmPrefix="${8:?}"
    typeset vmNs="${9:?}"
    typeset targetNs="${10:?}"
    typeset srcKc="${11:?}"
    typeset dstKc="${12:?}"
    typeset vmsJson=''

    : "=== Starting ${direction} migration: ${srcProvider} ’ ${dstProvider} (${vmCount} VMs) ==="

    JStep "[${direction}] Preflight: Providers and Maps Ready" \
        PreflightHub "${srcProvider}" "${dstProvider}" "${netMapName}" "${storMapName}"
    JStep "[${direction}] Preflight: DecentralizedLiveMigration Gates" \
        MaybeEnsureDecentralizedLiveMigration "${srcKc}" "${dstKc}"
    JStep "[${direction}] Preflight: Sync Controllers Available (src + dst)" \
        MaybeWaitForSyncControllers "${srcKc}" "${dstKc}"
    JStep "[${direction}] Preflight: MTV CCLM Feature Gate Active" \
        PreflightCclm "${srcKc}" "${dstKc}"
    JStep "[${direction}] Preflight: Submariner No Globalnet" \
        MaybePreflightSubmarinerNoGlobalnet "${srcKc}" "${dstKc}"
    JStep "[${direction}] Preflight: Provider Inventory Refresh" \
        RefreshProvidersForLivePlan "${srcProvider}" "${dstProvider}"
    JStep "[${direction}] Preflight: All Source VMs Running" \
        PreflightAllSourceVmsRunning "${srcKc}" "${vmPrefix}" "${vmNs}"
    JStep "[${direction}] Preflight: VM Storage Class Mapped" \
        PreflightVmStorageMapped "${srcKc}" "${vmPrefix}" "${vmNs}" "${storMapName}"

    vmsJson="$(BuildVmsJson "${vmPrefix}" "${vmNs}" "${vmCount}")"

    # Always clean up stale VM/DV/PVC on the destination before Plan creation.
    # CleanupDestinationStaleResources skips any VMI already Running (idempotent).
    # On a clean first run the oc get calls return not-found and the function no-ops;
    # on re-runs or return legs it removes leftover objects that would cause
    # MTV PrepareTarget to reject the Plan with "Target VM already exists".
    JStep "[${direction}] Pre-migration: Cleanup stale destination resources" \
        CleanupDestinationStaleResources "${dstKc}" "${vmPrefix}" "${targetNs}" "${vmCount}"

    JStep "[${direction}] Migration: Apply Plan (${vmCount} VMs)" \
        ApplyPlan "${planName}" "${srcProvider}" "${dstProvider}" \
            "${netMapName}" "${storMapName}" "${targetNs}" "${vmsJson}"
    JStep "[${direction}] Migration: Plan Ready" \
        WaitPlanReady "${planName}"
    JStep "[${direction}] Migration: Apply Migration" \
        ApplyMigration "${migName}" "${planName}"
    JStep "[${direction}] Migration: Succeeded" \
        WaitMigrationSucceeded "${migName}" "${vmPrefix}" \
            "${srcKc}" "${vmNs}" "${dstKc}" "${targetNs}"
    JStep "[${direction}] Verification: All Destination VMIs Running" \
        VerifyAllVmsMigrated "${dstKc}" "${vmPrefix}" "${targetNs}"

    if [[ -n "${ARTIFACT_DIR}" ]]; then
        mkdir -p "${ARTIFACT_DIR}"
        set +x
        {
            MgmtOc get "plan/${planName}" -n "${MTV__NAMESPACE}" -o json \
                | jq '{name: .metadata.name, kind: .kind,
                       phase: (.status.phase // null),
                       conditions: [.status.conditions[]? |
                         {type, status, reason,
                          message: (.message
                            | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>")
                            | gsub("https?://[^\\s\\"]+"; "<REDACTED-URL>"))}],
                       vms: [.spec.vms[]? | {name: .name}],
                       targetNamespace: .spec.targetNamespace}' || true
            MgmtOc get "migration/${migName}" -n "${MTV__NAMESPACE}" -o json \
                | jq '{name: .metadata.name, kind: .kind,
                       phase: (.status.phase // null),
                       conditions: [.status.conditions[]? |
                         {type, status, reason,
                          message: (.message
                            | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>")
                            | gsub("https?://[^\\s\\"]+"; "<REDACTED-URL>"))}],
                       created: .metadata.creationTimestamp}' || true
            PrintMigrationPipeline "${migName}"
            typeset -i i
            for ((i = 1; i <= vmCount; i++)); do
                typeset vmName="${vmPrefix}-${i}"
                OcWithRedactedStderr oc --kubeconfig="${srcKc}" get "virtualmachine/${vmName}" \
                    -n "${vmNs}" -o json \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null),
                           ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
                OcWithRedactedStderr oc --kubeconfig="${srcKc}" get "virtualmachineinstance/${vmName}" \
                    -n "${vmNs}" -o json \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null),
                           nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
                OcWithRedactedStderr oc --kubeconfig="${dstKc}" get "virtualmachine/${vmName}" \
                    -n "${targetNs}" -o json \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null),
                           ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
                OcWithRedactedStderr oc --kubeconfig="${dstKc}" get "virtualmachineinstance/${vmName}" \
                    -n "${targetNs}" -o json \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null),
                           nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
            done
        } > "${ARTIFACT_DIR}/hub-spoke-${direction}-migration-status.txt" 2>&1 || true
        set -x
    fi
    true
}

# ----------------------------- Main -------------------------------------------

trap - ERR

typeset hubToSpokeTargetNs="${MTV__HS__HUB_TO_SPOKE_TARGET_NAMESPACE}"
typeset spokeToHubTargetNs="${MTV__HS__SPOKE_TO_HUB_TARGET_NAMESPACE}"

typeset -i cclmStepRc=0
# P2P__MIGRATION_DIRECTION controls which directions to run:
#   both              " spoke to hub then hub to spoke return (default; same VM set round-trips when P2P__HS__CREATE_HUB_VMS=false , no hub VMs pre-created)
#   hub-to-spoke      “ only the hub’spoke direction
#   spoke-to-hub      “ only the spoke’hub direction
#   spoke-to-spoke    “ spoke-1 VMs ’ spoke-2 (single direction; requires P2P__DEST__SPOKE_INDEX)
#   spoke-round-trip-ss “ spoke-1’spoke-2, cleanup spoke-1, then spoke-2’spoke-1 return
#
# The p2p-mtv-spoke-to-hub-migration wrapper step hardcodes this to "spoke-to-hub" so it can
# appear after a spoke upgrade in the same chain without conflicting with a prior hub-to-spoke step.
typeset cclmDirection="${P2P__MIGRATION_DIRECTION:-both}"

# Generalized provider / map names ” topology-agnostic aliases for spoke-spoke support.
# For hubspoke topologies these default to the MTV__HS__* env vars (backward-compatible).
# For spoke-spoke topologies set MTV__SRC__PROVIDER / MTV__DST__PROVIDER and MTV__FWD__* / MTV__REV__*
# in the calling chain or workflow; hub/spoke-specific names are then unused.
#
# Forward direction: source cluster ’ destination cluster (hub-to-spoke OR spoke-to-spoke fwd)
typeset _fwdSrcProv="${MTV__SRC__PROVIDER:-${MTV__HS__HUB_PROVIDER}}"
typeset _fwdDstProv="${MTV__DST__PROVIDER:-${MTV__HS__SPOKE_PROVIDER}}"
typeset _fwdNetMap="${MTV__FWD__NETWORK_MAP:-${MTV__HS__HUB_TO_SPOKE_NETWORK_MAP}}"
typeset _fwdStorMap="${MTV__FWD__STORAGE_MAP:-${MTV__HS__HUB_TO_SPOKE_STORAGE_MAP}}"
typeset _fwdPlan="${MTV__FWD__PLAN:-${MTV__HS__HUB_TO_SPOKE_PLAN}}"
typeset _fwdMig="${MTV__FWD__MIGRATION:-${MTV__HS__HUB_TO_SPOKE_MIGRATION}}"
typeset _fwdVmPrefix="${MTV__FWD__VM_PREFIX:-${MTV__HS__HUB_VM_PREFIX}}"
typeset _fwdVmNs="${MTV__FWD__VM_NAMESPACE:-${MTV__HS__HUB_VM_NAMESPACE}}"
# Reverse direction: destination cluster ’ source cluster (spoke-to-hub OR spoke-to-spoke rev)
typeset _revSrcProv="${MTV__REV__SRC_PROVIDER:-${MTV__HS__SPOKE_PROVIDER}}"
typeset _revDstProv="${MTV__REV__DST_PROVIDER:-${MTV__HS__HUB_PROVIDER}}"
typeset _revNetMap="${MTV__REV__NETWORK_MAP:-${MTV__HS__SPOKE_TO_HUB_NETWORK_MAP}}"
typeset _revStorMap="${MTV__REV__STORAGE_MAP:-${MTV__HS__SPOKE_TO_HUB_STORAGE_MAP}}"
typeset _revPlan="${MTV__REV__PLAN:-${MTV__HS__SPOKE_TO_HUB_PLAN}}"
typeset _revMig="${MTV__REV__MIGRATION:-${MTV__HS__SPOKE_TO_HUB_MIGRATION}}"
typeset _revVmPrefix="${MTV__REV__VM_PREFIX:-${MTV__HS__SPOKE_VM_PREFIX}}"
typeset _revVmNs="${MTV__REV__VM_NAMESPACE:-${MTV__HS__SPOKE_VM_NAMESPACE}}"

ResolveSpokeKubeconfig

# For spoke-spoke directions the destination is a second spoke cluster, not the hub.
if [[ "${cclmDirection}" == 'spoke-to-spoke' || "${cclmDirection}" == 'spoke-round-trip-ss' ]]; then
    ResolveDestKubeconfig
else
    # For hubspoke topologies the destination (from the fwd leg perspective) defaults to hub.
    destKubeconfig="${KUBECONFIG}"
fi

hubToSpokeTargetNs="${hubToSpokeTargetNs:-${_fwdVmNs}}"
spokeToHubTargetNs="${spokeToHubTargetNs:-${_revVmNs}}"

# Not `( ... ) || rc=$?`: the LHS of || runs with errexit disabled.
set +e
(
    set -e

    [[ "${MTV__HS__PLAN_TYPE}" == 'live' || "${MTV__HS__PLAN_TYPE}" == 'cold' ]]
    (( vmCount >= 1 ))
    [[ "${cclmDirection}" == 'both' \
    || "${cclmDirection}" == 'hub-to-spoke' \
    || "${cclmDirection}" == 'spoke-to-hub' \
    || "${cclmDirection}" == 'spoke-to-spoke' \
    || "${cclmDirection}" == 'spoke-round-trip-ss' ]] || {
        printf "ERROR: P2P__MIGRATION_DIRECTION must be one of: both, hub-to-spoke, spoke-to-hub, spoke-to-spoke, spoke-round-trip-ss (got '%s')\n" "${cclmDirection}" >&2
        exit 1
    }

    MgmtOc get ns "${MTV__NAMESPACE}" 1>/dev/null

    # Bidirectional hubspoke CCLM test:
    # Leg 1: Spoke’Hub (spoke-vm-* from spoke to hub), then cleanup on spoke.
    # Leg 2: Hub’Spoke return (same VMs, now hub-sourced, back to spoke).
    # This tests spoke’hub first to exercise both network directions and stress Submariner routing.
    
    if [[ "${cclmDirection}" == 'spoke-to-hub' || "${cclmDirection}" == 'both' ]]; then
        # Leg 1: Spoke’Hub
        RunOneMigrationDirection "spoke-to-hub" \
            "${_revSrcProv}" "${_revDstProv}" \
            "${_revNetMap}" "${_revStorMap}" \
            "${_revPlan}" "${_revMig}" \
            "${_revVmPrefix}" "${_revVmNs}" "${spokeToHubTargetNs}" \
            "${spokeKubeconfig}" "${KUBECONFIG}"

        # If "both", cleanup on spoke and run return leg
        if [[ "${cclmDirection}" == 'both' ]]; then
            JStep "[both] Post-leg-1: Cleanup source spoke VM resources" \
                CleanupDestinationStaleResources \
                    "${spokeKubeconfig}" "${_revVmPrefix}" \
                    "${_revVmNs}" "${vmCount}"

            # Leg 2: Hub’Spoke return (same VMs, now in spokeToHubTargetNs on hub)
            RunOneMigrationDirection "hub-to-spoke-return" \
                "${_fwdSrcProv}" "${_fwdDstProv}" \
                "${_fwdNetMap}" "${_fwdStorMap}" \
                "${_fwdPlan}" "${_fwdMig}" \
                "${_revVmPrefix}" "${spokeToHubTargetNs}" "${hubToSpokeTargetNs}" \
                "${KUBECONFIG}" "${spokeKubeconfig}"
        fi
    fi

    # Hub’Spoke: forward VMs migrate from hub (source) to spoke (destination).
    # This is only run for hub-to-spoke direction (not part of bidirectional "both").
    if [[ "${cclmDirection}" == 'hub-to-spoke' ]]; then
        RunOneMigrationDirection "hub-to-spoke" \
            "${_fwdSrcProv}" "${_fwdDstProv}" \
            "${_fwdNetMap}" "${_fwdStorMap}" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${_fwdVmPrefix}" "${_fwdVmNs}" "${hubToSpokeTargetNs}" \
            "${KUBECONFIG}" "${spokeKubeconfig}"
    fi
    # Spoke-to-spoke: spoke-1 VMs ’ spoke-2 (single direction).
    # Requires P2P__DEST__SPOKE_INDEX (or P2P__DEST__KUBECONFIG) to identify spoke-2.
    # MTV management plane (MgmtOc / KUBECONFIG) remains the ACM hub regardless of topology.
    if [[ "${cclmDirection}" == 'spoke-to-spoke' ]]; then
        RunOneMigrationDirection "spoke-to-spoke" \
            "${_fwdSrcProv}" "${_fwdDstProv}" \
            "${_fwdNetMap}" "${_fwdStorMap}" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${_fwdVmPrefix}" "${_fwdVmNs}" "${hubToSpokeTargetNs}" \
            "${spokeKubeconfig}" "${destKubeconfig}"
    fi

    # Spoke-round-trip-ss: spoke-1 VMs ’ spoke-2, cleanup spoke-1, then spoke-2 ’ spoke-1 return.
    # Requires P2P__DEST__SPOKE_INDEX (or P2P__DEST__KUBECONFIG) to identify spoke-2.
    if [[ "${cclmDirection}" == 'spoke-round-trip-ss' ]]; then
        # Leg 1: spoke-1 ’ spoke-2
        RunOneMigrationDirection "spoke-to-spoke-fwd" \
            "${_fwdSrcProv}" "${_fwdDstProv}" \
            "${_fwdNetMap}" "${_fwdStorMap}" \
            "${_fwdPlan}" "${_fwdMig}" \
            "${_fwdVmPrefix}" "${_fwdVmNs}" "${hubToSpokeTargetNs}" \
            "${spokeKubeconfig}" "${destKubeconfig}"

        JStep "[spoke-round-trip-ss] Post-leg-1: Cleanup spoke-1 source VM resources" \
            CleanupDestinationStaleResources \
                "${spokeKubeconfig}" "${_fwdVmPrefix}" \
                "${_fwdVmNs}" "${vmCount}"

        # Leg 2: spoke-2 ’ spoke-1 return (same VMs, now in hubToSpokeTargetNs on spoke-2)
        RunOneMigrationDirection "spoke-to-spoke-rev" \
            "${_revSrcProv}" "${_revDstProv}" \
            "${_revNetMap}" "${_revStorMap}" \
            "${_revPlan}" "${_revMig}" \
            "${_fwdVmPrefix}" "${hubToSpokeTargetNs}" "${spokeToHubTargetNs}" \
            "${destKubeconfig}" "${spokeKubeconfig}"
    fi

    true
)
cclmStepRc=$?
set -e

WriteJunit

if (( cclmStepRc != 0 )); then
    DumpDiagnostics "${hubToSpokeTargetNs:-${_fwdVmNs:-${MTV__HS__HUB_VM_NAMESPACE}}}" \
                    "${spokeToHubTargetNs:-${_revVmNs:-${MTV__HS__SPOKE_VM_NAMESPACE}}}"
    if [[ "${isCclmDebugMode}" == 'true' ]]; then
        printf 'WARNING: p2p-mtv-execute-hub-spoke-migration failed (rc=%s); not failing job (debug mode)\n' "${cclmStepRc}" >&2
    else
        exit "${cclmStepRc}"
    fi
fi

true
