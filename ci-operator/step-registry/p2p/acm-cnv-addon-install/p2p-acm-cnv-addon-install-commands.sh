#!/bin/bash
#
# Install OpenShift Virtualization on the ACM spokes through the ACM kubevirt-hyperconverged
# add-on (enabled by the MCH cnv-mtv-integrations component). Labeling a ManagedCluster with
# acm/cnv-operator-install=true makes ACM deploy CNV (OperatorPolicy + HyperConverged with
# decentralizedLiveMigration) and register the cluster as MTV Provider <cluster>-mtv.
# Readiness waits use ManagedClusterView; infra classification prefers SHARED_DIR
# managed-cluster-kubeconfig-<N> when present (Node/MCP/DS), else named MCV gets.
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

[[ -n "${KUBECONFIG}" ]]
[[ -r "${KUBECONFIG}" ]]

typeset -r acmOwnerLabel="p2p.interop.openshift.io/owner"
typeset -r acmOwner="p2p-acm-cnv-addon-install"
typeset -i acmViewIntervalSeconds="${P2P_ACM_VIEW_INTERVAL_SECONDS}"
typeset -i acmViewWaitSeconds="${P2P_ACM_VIEW_WAIT_SECONDS}"
typeset -i cnvWaitSeconds=$(( CNV_WAIT_TIMEOUT_MINUTES * 60 ))
# Retained for job-config env compatibility; WaitHcoAvailable waits for nodes Ready
# within cnvWaitSeconds instead of fail-fasting on NotReady.
typeset -i cnvInfraNotReadyGraceSeconds=$(( CNV_INFRA_NOTREADY_GRACE_MINUTES * 60 ))
: "${cnvInfraNotReadyGraceSeconds}"
typeset -a spokeNamesArr=()

# ── ACM managed-cluster access helpers ────────────────────────────────────────
# Duplicated in every p2p-acm-* / acm-interop-p2p-submariner-addon-* step (each step runs in
# its own container); keep the copies identical.

# AcmObjName — deterministic DNS-safe name for an ACM view/action/work object.
function AcmObjName () {
    typeset prefix="${1:?}"; (($#)) && shift
    printf '%s-%s' "${prefix}" "$(printf '%s|' "$@" | sha256sum | cut -c1-16)"
}

# McvGet — evaluate a jq filter against one object (or a List when name is empty) on a
# managed cluster via ManagedClusterView.
# Args: cluster apiGroup version kind namespace name jqFilter (apiGroup/namespace/name may be "").
# Prints the filter result; returns 3 when the object does not exist, 1 on view timeout.
# xtrace is off: raw objects (e.g. VM cloud-init) must never reach the CI log.
function McvGet () (
    set +x
    typeset cluster="${1:?}" group="${2}" version="${3:?}" kind="${4:?}" ns="${5}" name="${6-}"
    typeset filter="${7:?}"
    typeset mcv mcvJson status msg
    typeset -i deadline=$(( SECONDS + acmViewWaitSeconds ))

    mcv="$(AcmObjName "${acmOwner}-v" "${group}" "${kind}" "${ns}" "${name}")"
    jq -cn --arg n "${mcv}" --arg c "${cluster}" --arg lk "${acmOwnerLabel}" --arg lv "${acmOwner}" \
        --arg g "${group}" --arg v "${version}" --arg k "${kind}" --arg ns "${ns}" --arg name "${name}" \
        --argjson iv "${acmViewIntervalSeconds}" '
        {apiVersion: "view.open-cluster-management.io/v1beta1", kind: "ManagedClusterView",
         metadata: {name: $n, namespace: $c, labels: {($lk): $lv}},
         spec: {scope: (({apiGroup: $g, version: $v, kind: $k, namespace: $ns, name: $name}
                         | with_entries(select(.value != ""))) + {updateIntervalSeconds: $iv})}}' |
        oc apply -f - 1>/dev/null || exit 1

    while (( SECONDS < deadline )); do
        mcvJson="$(oc -n "${cluster}" get "managedclusterview/${mcv}" -o json)" || { sleep 5; continue; }
        status="$(jq -r 'first(.status.conditions[]? | select(.type == "Processing") | .status) // ""' <<<"${mcvJson}")"
        if [[ "${status}" == "True" ]]; then
            jq -r ".status.result | ${filter}" <<<"${mcvJson}" || exit 1
            exit 0
        fi
        msg="$(jq -r 'first(.status.conditions[]? | select(.type == "Processing") | .message) // ""' <<<"${mcvJson}")"
        [[ "${status}" == "False" && "${msg}" == *"not found"* ]] && exit 3
        sleep 5
    done
    printf 'ERROR: ManagedClusterView for %s %s/%s on %s not processed within %ds\n' \
        "${kind}" "${ns}" "${name:-'*'}" "${cluster}" "${acmViewWaitSeconds}" >&2
    exit 1
)

# McvWaitFor — poll McvGet until its jq filter yields "true". Args: timeoutSeconds + McvGet args.
function McvWaitFor () {
    typeset -i timeout="${1:?}"; (($#)) && shift
    typeset -i deadline=$(( SECONDS + timeout )) rc
    typeset out
    while (( SECONDS < deadline )); do
        rc=0
        out="$(McvGet "$@")" || rc=$?
        (( rc == 0 )) && [[ "${out}" == "true" ]] && return 0
        sleep "${acmViewIntervalSeconds}"
    done
    printf 'ERROR: condition %s not met for %s %s/%s on %s after %ds\n' "${7}" "${4}" "${5}" "${6}" "${1}" "${timeout}" >&2
    return 1
}

# McvDrop — delete the view for one object so the next McvGet reads fresh spoke state.
# Args: cluster apiGroup kind namespace name.
function McvDrop () {
    typeset cluster="${1:?}" group="${2}" kind="${3:?}" ns="${4}" name="${5:?}"
    oc -n "${cluster}" delete "managedclusterview/$(AcmObjName "${acmOwner}-v" "${group}" "${kind}" "${ns}" "${name}")" \
        --ignore-not-found 1>/dev/null
}

# AcmCleanup — remove views created by this step (best-effort, EXIT trap).
function AcmCleanup () {
    ( set +x
      oc delete managedclusterview -A -l "${acmOwnerLabel}=${acmOwner}" --ignore-not-found --wait=false \
          1>/dev/null 2>&1 || true
    )
    true
}
trap AcmCleanup EXIT

# ── Step logic ────────────────────────────────────────────────────────────────

# LoadSpokeNames — ACM spoke cluster names written by acm-interop-p2p-cluster-install.
function LoadSpokeNames () {
    typeset -i i count="${ACM_SPOKE_CLUSTER_COUNT}"
    (( count >= 1 ))
    for (( i = 1; i <= count; i++ )); do
        if [[ -s "${SHARED_DIR}/managed-cluster-name-${i}" ]]; then
            spokeNamesArr+=("$(tr -d '[:space:]' < "${SHARED_DIR}/managed-cluster-name-${i}")")
        elif (( count == 1 )) && [[ -s "${SHARED_DIR}/managed-cluster-name" ]]; then
            spokeNamesArr+=("$(tr -d '[:space:]' < "${SHARED_DIR}/managed-cluster-name")")
        else
            printf 'ERROR: managed-cluster-name-%d missing in SHARED_DIR\n' "${i}" >&2
            return 1
        fi
    done
}

# LabelSpokesForCnv — opt spokes in to the ACM CNV add-on and MTV provider registration.
function LabelSpokesForCnv () {
    typeset cluster
    oc wait "clustermanagementaddon/${CNV_ADDON_NAME}" --for=create --timeout="${cnvWaitSeconds}s"
    for cluster in "${spokeNamesArr[@]}"; do
        oc wait "managedcluster/${cluster}" --for=condition=ManagedClusterConditionAvailable --timeout="${cnvWaitSeconds}s"
        oc label "managedcluster/${cluster}" "${CNV_ADDON_CLUSTER_LABEL}=true" --overwrite
    done
}

# ResolveSpokeKubeconfig — SHARED_DIR spoke kubeconfig for cluster name (empty if missing).
function ResolveSpokeKubeconfig () {
    typeset cluster="${1:?}" name i
    typeset -i i
    for (( i = 0; i < ${#spokeNamesArr[@]}; i++ )); do
        name="${spokeNamesArr[i]}"
        if [[ "${name}" == "${cluster}" ]]; then
            if [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-$((i + 1))" ]]; then
                printf '%s\n' "${SHARED_DIR}/managed-cluster-kubeconfig-$((i + 1))"
                return 0
            fi
            if (( ${#spokeNamesArr[@]} == 1 )) && [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
                printf '%s\n' "${SHARED_DIR}/managed-cluster-kubeconfig"
                return 0
            fi
            break
        fi
    done
    printf ''
    true
}

# CollectCnvInfraJson — best-effort spoke infra snapshot for HCO wait classification.
# Prefer spoke kubeconfig when present (fast node/MCP/DS reads); otherwise named MCV gets only.
# Prints one JSON object: hcoConditions, kubevirtPhase, virtHandler, mcpWorker, nodesNotReady.
function CollectCnvInfraJson () {
    typeset cluster="${1:?}"
    typeset spokeKc hcoJson='[]' kvPhase='' dsJson='{}' mcpJson='{}' notReady=''
    spokeKc="$(ResolveSpokeKubeconfig "${cluster}")"

    if [[ -n "${spokeKc}" ]]; then
        hcoJson="$(oc --kubeconfig="${spokeKc}" get "hco/${CNV_HCO_NAME}" \
            -n "${CNV_NAMESPACE}" -o json 2>/dev/null |
            jq '[.status.conditions[]? | {type, status, reason, message: (.message // "")}]')" || hcoJson='[]'
        kvPhase="$(oc --kubeconfig="${spokeKc}" get "kubevirt.kubevirt.io/${CNV_KUBEVIRT_NAME}" \
            -n "${CNV_NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null)" || kvPhase=''
        dsJson="$(oc --kubeconfig="${spokeKc}" get "daemonset/virt-handler" -n "${CNV_NAMESPACE}" -o json 2>/dev/null |
            jq '{desired: (.status.desiredNumberScheduled // 0), ready: (.status.numberReady // 0), available: (.status.numberAvailable // 0)}')" || dsJson='{}'
        mcpJson="$(oc --kubeconfig="${spokeKc}" get "machineconfigpool/worker" -o json 2>/dev/null |
            jq '{updating: ([.status.conditions[]? | select(.type == "Updating" and .status == "True")] | length > 0), ready: (.status.readyMachineCount // 0), machine: (.status.machineCount // 0), degraded: (.status.degradedMachineCount // 0)}')" || mcpJson='{}'
        notReady="$(oc --kubeconfig="${spokeKc}" get nodes -o json 2>/dev/null |
            jq -r '[.items[] | select(((.status.conditions // []) | map(select(.type == "Ready")) | first | .status) != "True") | .metadata.name] | join(",")')" || notReady=''
    else
        hcoJson="$(McvGet "${cluster}" hco.kubevirt.io v1beta1 HyperConverged \
            "${CNV_NAMESPACE}" "${CNV_HCO_NAME}" \
            '[.status.conditions[]? | {type, status, reason, message: (.message // "")}]' 2>/dev/null)" || hcoJson='[]'
        kvPhase="$(McvGet "${cluster}" kubevirt.io v1 KubeVirt \
            "${CNV_NAMESPACE}" "${CNV_KUBEVIRT_NAME}" \
            '.status.phase // ""' 2>/dev/null)" || kvPhase=''
        dsJson="$(McvGet "${cluster}" apps v1 DaemonSet \
            "${CNV_NAMESPACE}" virt-handler \
            '{desired: (.status.desiredNumberScheduled // 0), ready: (.status.numberReady // 0), available: (.status.numberAvailable // 0)}' \
            2>/dev/null)" || dsJson='{}'
        mcpJson="$(McvGet "${cluster}" machineconfiguration.openshift.io v1 MachineConfigPool \
            '' worker \
            '{updating: ([.status.conditions[]? | select(.type == "Updating" and .status == "True")] | length > 0), ready: (.status.readyMachineCount // 0), machine: (.status.machineCount // 0), degraded: (.status.degradedMachineCount // 0)}' \
            2>/dev/null)" || mcpJson='{}'
        # Skip Node List via MCV: unsupported scopes can block for P2P_ACM_VIEW_WAIT_SECONDS per poll.
        notReady=''
    fi

    jq -cn \
        --argjson hco "${hcoJson}" \
        --arg kvPhase "${kvPhase}" \
        --argjson virtHandler "${dsJson}" \
        --argjson mcpWorker "${mcpJson}" \
        --arg nodesNotReady "${notReady}" \
        '{hcoConditions: $hco, kubevirtPhase: $kvPhase, virtHandler: $virtHandler, mcpWorker: $mcpWorker, nodesNotReady: $nodesNotReady}'
}

# ClassifyCnvHcoFailure — map infra snapshot to infra|product for filing.
function ClassifyCnvHcoFailure () {
    typeset infraJson="${1:?}"
    typeset notReady dsDesired dsReady
    notReady="$(jq -r '.nodesNotReady // ""' <<<"${infraJson}")"
    dsDesired="$(jq -r '.virtHandler.desired // 0' <<<"${infraJson}")"
    dsReady="$(jq -r '.virtHandler.ready // 0' <<<"${infraJson}")"
    if [[ -n "${notReady}" ]]; then
        printf 'infra'
        return 0
    fi
    if [[ "${dsDesired}" =~ ^[0-9]+$ && "${dsReady}" =~ ^[0-9]+$ ]] && (( dsDesired > 0 && dsReady < dsDesired )); then
        printf 'infra'
        return 0
    fi
    printf 'product'
    true
}

# ReportCnvHcoFailure — stderr summary + ARTIFACT_DIR snapshot for HCO Available timeouts.
function ReportCnvHcoFailure () {
    typeset cluster="${1:?}" class="${2:?}" infraJson="${3:?}" detail="${4-}"
    typeset diagDir hcoAvail hint
    hcoAvail="$(jq -c 'first(.hcoConditions[]? | select(.type == "Available")) // {}' <<<"${infraJson}")"

    printf 'ERROR: HyperConverged Available timed out on %s after %ds\n' "${cluster}" "${cnvWaitSeconds}" >&2
    printf '  class=%s\n' "${class}" >&2
    printf '  hco=%s\n' "${hcoAvail}" >&2
    printf '  kubevirtPhase=%s\n' "$(jq -r '.kubevirtPhase // ""' <<<"${infraJson}")" >&2
    printf '  nodesNotReady=%s\n' "$(jq -r '.nodesNotReady // ""' <<<"${infraJson}")" >&2
    printf '  virtHandler=%s\n' "$(jq -c '.virtHandler // {}' <<<"${infraJson}")" >&2
    printf '  mcpWorker=%s\n' "$(jq -c '.mcpWorker // {}' <<<"${infraJson}")" >&2
    [[ -n "${detail}" ]] && printf '  detail=%s\n' "${detail}" >&2
    if [[ "${class}" == "infra" ]]; then
        hint='spoke worker unhealthy or virt-handler incomplete during MachineConfig/node disruption; treat as infra flake, not an HCO install failure'
    else
        hint='spoke nodes and virt-handler look healthy; treat as CNV/HCO product failure'
    fi
    printf '  hint=%s\n' "${hint}" >&2

    if [[ -n "${ARTIFACT_DIR}" ]]; then
        diagDir="${ARTIFACT_DIR}/acm-cnv-addon-diagnostics"
        mkdir -p "${diagDir}"
        printf '%s\n' "${infraJson}" > "${diagDir}/${cluster}-hco-infra-snapshot.json"
        printf 'class=%s\ndetail=%s\nhint=%s\n' "${class}" "${detail}" "${hint}" \
            > "${diagDir}/${cluster}-hco-failure-class.txt"
    fi
    true
}

# InfraSignalActive — true when snapshot shows NotReady nodes or incomplete virt-handler.
function InfraSignalActive () {
    typeset infraJson="${1:?}"
    typeset notReady dsDesired dsReady
    notReady="$(jq -r '.nodesNotReady // ""' <<<"${infraJson}")"
    dsDesired="$(jq -r '.virtHandler.desired // 0' <<<"${infraJson}")"
    dsReady="$(jq -r '.virtHandler.ready // 0' <<<"${infraJson}")"
    [[ -n "${notReady}" ]] && return 0
    if [[ "${dsDesired}" =~ ^[0-9]+$ && "${dsReady}" =~ ^[0-9]+$ ]] && (( dsDesired > 0 && dsReady < dsDesired )); then
        return 0
    fi
    return 1
}

# WaitHcoAvailable — wait for spoke nodes Ready, then HyperConverged Available.
# NotReady workers (common during MCO/CNV rollout) are waited out within CNV_WAIT_TIMEOUT;
# do not fail-fast on transient NotReady.
function WaitHcoAvailable () {
    typeset cluster="${1:?}"
    typeset -i deadline=$(( SECONDS + cnvWaitSeconds )) rc
    typeset out infraJson notReady class detail

    : "Waiting for HyperConverged Available (${cluster}, timeout=${cnvWaitSeconds}s; wait for nodes Ready first)"
    while (( SECONDS < deadline )); do
        infraJson="$(CollectCnvInfraJson "${cluster}")" || infraJson='{}'
        notReady="$(jq -r '.nodesNotReady // ""' <<<"${infraJson}")"
        if [[ -n "${notReady}" ]]; then
            : "Waiting for spoke nodes Ready on ${cluster}: ${notReady} (remaining $((deadline - SECONDS))s)"
            sleep "${acmViewIntervalSeconds}"
            continue
        fi

        rc=0
        out="$(McvGet "${cluster}" hco.kubevirt.io v1beta1 HyperConverged \
            "${CNV_NAMESPACE}" "${CNV_HCO_NAME}" \
            '[.status.conditions[]? | select(.type == "Available" and .status == "True")] | length > 0')" || rc=$?
        (( rc == 0 )) && [[ "${out}" == "true" ]] && return 0

        if InfraSignalActive "${infraJson}"; then
            : "HyperConverged still unavailable on ${cluster}; nodes Ready but infra still settling (virt-handler/MCP)"
        else
            : "HyperConverged still unavailable on ${cluster}; waiting for Available"
        fi
        sleep "${acmViewIntervalSeconds}"
    done

    infraJson="$(CollectCnvInfraJson "${cluster}")" || infraJson='{}'
    class="$(ClassifyCnvHcoFailure "${infraJson}")"
    detail="full wait of ${cnvWaitSeconds}s exhausted"
    ReportCnvHcoFailure "${cluster}" "${class}" "${infraJson}" "${detail}"
    return 1
}

# WaitCnvAddon — ACM add-on Available, then HCO Available, CCLM gate, sync controller (via MCV).
function WaitCnvAddon () {
    typeset cluster="${1:?}"; (($#)) && shift

    oc -n "${cluster}" wait "managedclusteraddon/${CNV_ADDON_NAME}" --for=create --timeout="${cnvWaitSeconds}s"
    oc -n "${cluster}" wait "managedclusteraddon/${CNV_ADDON_NAME}" --for=condition=Available \
        --timeout="${cnvWaitSeconds}s"

    WaitHcoAvailable "${cluster}"

    McvWaitFor "${cnvWaitSeconds}" "${cluster}" kubevirt.io v1 KubeVirt \
        "${CNV_NAMESPACE}" "${CNV_KUBEVIRT_NAME}" \
        '.spec.configuration.developerConfiguration.featureGates // [] | index("DecentralizedLiveMigration") != null'

    McvWaitFor "${cnvWaitSeconds}" "${cluster}" apps v1 Deployment \
        "${CNV_NAMESPACE}" virt-synchronization-controller \
        '[.status.conditions[]? | select(.type == "Available" and .status == "True")] | length > 0'
}

# RecordCnvVersion — installed CSV/version per spoke; optionally assert the expected major.minor.
function RecordCnvVersion () {
    typeset cluster="${1:?}"; (($#)) && shift
    typeset csv version

    csv="$(McvGet "${cluster}" operators.coreos.com v1alpha1 Subscription \
        "${CNV_NAMESPACE}" "${CNV_SUBSCRIPTION_NAME}" '.status.installedCSV // ""')"
    [[ -n "${csv}" ]]
    version="$(McvGet "${cluster}" operators.coreos.com v1alpha1 ClusterServiceVersion \
        "${CNV_NAMESPACE}" "${csv}" '.spec.version // ""')"
    [[ -n "${version}" ]]
    printf '%s\t%s\t%s\n' "${cluster}" "${csv}" "${version}" >> "${ARTIFACT_DIR}/acm-cnv-addon-versions.tsv"

    if [[ -n "${CNV_EXPECTED_MAJOR_MINOR}" && "${version}" != "${CNV_EXPECTED_MAJOR_MINOR}".* ]]; then
        printf 'ERROR: %s runs CNV %s, expected %s.x (ACM add-on channel %s)\n' \
            "${cluster}" "${version}" "${CNV_EXPECTED_MAJOR_MINOR}" "stable" >&2
        return 1
    fi
}

# DumpDiagnostics — hub-side add-on and policy state (best-effort).
# ARTIFACT_DIR is public: write allowlisted status fields only, never raw objects.
function DumpDiagnostics () {
    [[ -n "${ARTIFACT_DIR}" ]] || return 0
    typeset diagDir="${ARTIFACT_DIR}/acm-cnv-addon-diagnostics" cluster
    typeset -r condFilter='{name: .metadata.name, conditions: [.status.conditions[]? | {type, status, reason}]}'
    mkdir -p "${diagDir}"
    oc get "clustermanagementaddon/${CNV_ADDON_NAME}" -o json | jq "${condFilter}" \
        > "${diagDir}/cma-status.json" 2>&1 || true
    for cluster in "${spokeNamesArr[@]}"; do
        oc -n "${cluster}" get "managedclusteraddon/${CNV_ADDON_NAME}" -o json | jq "${condFilter}" \
            > "${diagDir}/${cluster}-addon-status.json" 2>&1 || true
        oc -n "${cluster}" get manifestwork -o custom-columns=NAME:.metadata.name,APPLIED:.status.conditions[0].status \
            > "${diagDir}/${cluster}-manifestworks.txt" 2>&1 || true
        McvGet "${cluster}" hco.kubevirt.io v1beta1 HyperConverged "${CNV_NAMESPACE}" "${CNV_HCO_NAME}" \
            '[.status.conditions[]? | {type, status, reason, message: (.message // "")}]' \
            > "${diagDir}/${cluster}-hco-conditions.json" 2>&1 || true
        CollectCnvInfraJson "${cluster}" > "${diagDir}/${cluster}-hco-infra-snapshot.json" 2>&1 || true
    done
    true
}

LoadSpokeNames
mkdir -p "${ARTIFACT_DIR}"
: > "${ARTIFACT_DIR}/acm-cnv-addon-versions.tsv"

# errexit is ignored inside a subshell used as the left side of ||, so capture $? separately.
typeset -i stepRc=0
set +e
(
    set -e
    typeset cluster
    LabelSpokesForCnv
    for cluster in "${spokeNamesArr[@]}"; do
        WaitCnvAddon "${cluster}"
    done
    for cluster in "${spokeNamesArr[@]}"; do
        RecordCnvVersion "${cluster}"
    done
)
stepRc=$?
set -e

if (( stepRc != 0 )); then
    DumpDiagnostics
    exit "${stepRc}"
fi
true
