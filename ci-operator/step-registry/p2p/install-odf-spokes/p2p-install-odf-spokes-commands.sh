#!/bin/bash
#
# Install ODF on one or more ACM spoke clusters (redhat-operators path).
# Based on vm_mig_poc/final-odf-install.sh; reads spoke kubeconfigs from SHARED_DIR.
#
set -euxo pipefail; shopt -s inherit_errexit

eval "$(
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    "${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac/libs/bash/common/EnsureReqs.sh
)"; EnsureReqs jq

# ODF_SPOKE_OPERATOR_CHANNEL takes precedence over ODF_OPERATOR_CHANNEL.
# This decouples the hub channel (ODF_OPERATOR_CHANNEL) from the spoke channel when hub and
# spoke run different OCP versions (e.g. hub=4.22, spoke starts at 4.21).
ODF_OPERATOR_CHANNEL="${ODF_SPOKE_OPERATOR_CHANNEL:-${ODF_OPERATOR_CHANNEL}}"

typeset -i odfCsvPollInt="${ODF_CSV_POLL_INTERVAL_SECONDS}"
typeset -i odfCsvPollMax="${ODF_CSV_POLL_TIMEOUT_SECONDS}"
typeset -i odfScPollMax="${ODF_STORAGECLUSTER_POLL_TIMEOUT_SECONDS}"
typeset -i odfOcsOperatorBuffer="${ODF_OCS_OPERATOR_BUFFER_SECONDS}"
typeset -i odfPkgPollInt="${ODF_PACKAGE_MANIFEST_POLL_INTERVAL_SECONDS}"
typeset -i odfPkgPollMax="${ODF_PACKAGE_MANIFEST_POLL_TIMEOUT_SECONDS}"
typeset -i odfMonAzStuck="${ODF_MON_AZ_STUCK_SECONDS}"
typeset -i odfMonAzPoll="${ODF_MON_AZ_POLL_INTERVAL_SECONDS}"
typeset odfVirtScWait="${ODF_VIRT_STORAGE_CLASS_WAIT_TIMEOUT:-10m}"

typeset resultsDir=""

# Cleanup — remove temp result directory on EXIT.
Cleanup() {
    [[ -n "${resultsDir}" && -d "${resultsDir}" ]] && rm -rf "${resultsDir}"
    true
}
trap Cleanup EXIT

# junitFile — tab-separated PASS/FAIL records; WriteJunit emits ARTIFACT_DIR XML.
typeset -r junitFile="${TMPDIR:-/tmp}/odf-spokes-junit-$$.tsv"
: > "${junitFile}"

# AppendJunit — append one JUnit record (flock for parallel spoke installs).
AppendJunit() {
    typeset status="${1:?}"; shift
    typeset name="${1:?}"; shift
    typeset -i elapsed="${1:?}"; shift
    typeset failMsg="${1:-}"
    {
        flock 9
        printf '%s\t%s\t%d\t%s\n' "${status}" "${name}" "${elapsed}" "${failMsg}" >&9
    } 9>>"${junitFile}"
}

# XmlEscape — replace XML special characters for attribute/text values.
XmlEscape() {
    typeset s="${1}"
    s="${s//&/\&amp;}"
    s="${s//</\&lt;}"
    s="${s//>/\&gt;}"
    s="${s//\"/\&quot;}"
    s="${s//\'/\&apos;}"
    printf '%s' "${s}"
}

# WriteJunit — emit junit_odf_spokes_install.xml from junitFile.
WriteJunit() {
    [[ -n "${ARTIFACT_DIR}" ]] || return 0
    [[ -f "${junitFile}" ]] || return 0

    typeset xmlFile="${ARTIFACT_DIR}/junit_cclm_odf_spokes_install.xml"
    mkdir -p "${ARTIFACT_DIR}"

    typeset -i total=0 failures=0 totalTime=0
    typeset status name elapsed failMsg

    while IFS=$'\t' read -r status name elapsed failMsg; do
        [[ -z "${status}" ]] && continue
        (( total++ )) || true
        (( totalTime += elapsed )) || true
        [[ "${status}" == "FAIL" ]] && (( failures++ )) || true
    done < "${junitFile}"

    {
        typeset suiteName="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}cclm-odf-spokes-install"
        typeset escapedSuiteName; escapedSuiteName="$(XmlEscape "${suiteName}")"
        printf '<?xml version="1.0" encoding="UTF-8"?>\n'
        printf '<testsuite name="%s" tests="%d" failures="%d" errors="0" skipped="0" time="%d">\n' \
            "${escapedSuiteName}" "${total}" "${failures}" "${totalTime}"
        while IFS=$'\t' read -r status name elapsed failMsg; do
            [[ -z "${status}" ]] && continue
            typeset escapedName; escapedName="$(XmlEscape "${name}")"
            printf '  <testcase name="%s" classname="%s" time="%d">\n' \
                "${escapedName}" "${escapedSuiteName}" "${elapsed}"
            if [[ "${status}" == "FAIL" ]]; then
                typeset escapedMsg; escapedMsg="$(XmlEscape "${failMsg}")"
                printf '    <failure message="%s">%s</failure>\n' \
                    "${escapedMsg}" "${escapedMsg}"
            fi
            printf '  </testcase>\n'
        done < "${junitFile}"
        printf '</testsuite>\n'
    } > "${xmlFile}"

    : "JUnit XML written -> ${xmlFile} (${total} tests, ${failures} failures, ${totalTime}s total)"
    rm -f "${junitFile}"
}

# LoadSpokeClusterNames — read cluster names from SHARED_DIR multi- or single-spoke files.
LoadSpokeClusterNames() {
    typeset -a clusterNamesArr=()

    if [[ -f "${SHARED_DIR}/managed-cluster-names" ]]; then
        mapfile -t clusterNamesArr < "${SHARED_DIR}/managed-cluster-names"
    elif [[ -f "${SHARED_DIR}/managed-cluster-name" ]]; then
        clusterNamesArr+=("$(<"${SHARED_DIR}/managed-cluster-name")")
    else
        : 'No spoke cluster name files in SHARED_DIR'
        false
    fi

    ((${#clusterNamesArr[@]} >= 1))
    printf '%s\n' "${clusterNamesArr[@]}"
}

# LoadSpokeKubeconfigs — resolve per-spoke kubeconfig paths aligned with clusterNamesArr.
LoadSpokeKubeconfigs() {
    typeset -a clusterNamesArr=("${@}")
    typeset -a spokeKubeconfigsArr=()
    typeset -i kcIdx idx
    typeset kcFile=""

    for ((kcIdx = 0; kcIdx < ${#clusterNamesArr[@]}; kcIdx++)); do
        idx=$((kcIdx + 1))
        kcFile="${SHARED_DIR}/managed-cluster-kubeconfig-${idx}"

        if [[ ! -f "${kcFile}" && ${#clusterNamesArr[@]} -eq 1 ]]; then
            kcFile="${SHARED_DIR}/managed-cluster-kubeconfig"
        fi

        [[ -f "${kcFile}" ]]
        spokeKubeconfigsArr+=("${kcFile}")
    done

    printf '%s\n' "${spokeKubeconfigsArr[@]}"
}

# DumpSpokeOdfDiagnostics — write non-secret cluster state and ODF must-gather to ARTIFACT_DIR on failure.
DumpSpokeOdfDiagnostics() {
    typeset clusterName="${1:?}"
    typeset kubeconfig="${2:?}"
    typeset artifactDir="${ARTIFACT_DIR}/odf-spoke-${clusterName}"
    typeset odfVersion="${ODF_OPERATOR_CHANNEL#stable-}"

    mkdir -p "${artifactDir}"
    oc --kubeconfig="${kubeconfig}" get storagecluster,cephcluster,noobaa,csv,subscription \
        -n "${ODF_INSTALL_NAMESPACE}" -o wide \
        > "${artifactDir}/odf-resources.txt" 2>&1 || true
    oc --kubeconfig="${kubeconfig}" get storagecluster "${ODF_STORAGE_CLUSTER_NAME}" \
        -n "${ODF_INSTALL_NAMESPACE}" -o yaml \
        > "${artifactDir}/storagecluster.yaml" 2>&1 || true
    oc --kubeconfig="${kubeconfig}" describe storagecluster "${ODF_STORAGE_CLUSTER_NAME}" \
        -n "${ODF_INSTALL_NAMESPACE}" \
        > "${artifactDir}/storagecluster-describe.txt" 2>&1 || true
    oc --kubeconfig="${kubeconfig}" get pvc -n "${ODF_INSTALL_NAMESPACE}" -o wide \
        > "${artifactDir}/odf-pvcs.txt" 2>&1 || true
    oc --kubeconfig="${kubeconfig}" get pvc -n "${ODF_INSTALL_NAMESPACE}" -o json \
        > "${artifactDir}/odf-pvcs.json" || true
    oc --kubeconfig="${kubeconfig}" get pods -n "${ODF_INSTALL_NAMESPACE}" -o wide \
        > "${artifactDir}/odf-pods.txt" 2>&1 || true
    # Prefer the released ODF must-gather (pullable with the cluster pull-secret).
    # quay.io/rhceph-dev/ocs-must-gather is private and fails with unauthorized in CI,
    # which leaves DFBUGS triage without ODF diagnostics.
    typeset mustGatherImage="registry.redhat.io/odf4/odf-must-gather-rhel9:v${odfVersion}"
    : "Collecting ODF must-gather with ${mustGatherImage}"
    oc --kubeconfig="${kubeconfig}" adm must-gather \
        --image="${mustGatherImage}" \
        --dest-dir="${artifactDir}/ocs_must_gather" \
        > "${artifactDir}/ocs_must_gather.log" 2>&1 || \
        : "WARN: ODF must-gather failed (non-fatal); see ${artifactDir}/ocs_must_gather.log"
}

# ResolveStartingCsv — look up channel head CSV from packagemanifest on the spoke.
ResolveStartingCsv() {
    typeset kubeconfig="${1:?}"
    typeset startingCsv=""

    (
        SECONDS=0
        while (( SECONDS < odfPkgPollMax )); do
            # PackageManifest channels expose currentCSV (not currentCSVName).
            startingCsv="$(oc --kubeconfig="${kubeconfig}" get packagemanifest odf-operator \
                -n openshift-marketplace \
                -o jsonpath="{.status.channels[?(@.name==\"${ODF_OPERATOR_CHANNEL}\")].currentCSV}" \
                || true)"
            [[ -n "${startingCsv}" ]] && break
            : "Waiting for odf-operator packagemanifest (${SECONDS}/${odfPkgPollMax}s)"
            sleep "${odfPkgPollInt}"
        done
        [[ -n "${startingCsv}" ]]
        printf '%s' "${startingCsv}"
    )
}

# WaitCsvSucceeded — poll until Subscription installedCSV reaches Succeeded phase.
WaitCsvSucceeded() {
    typeset kubeconfig="${1:?}"
    typeset csvName="" csvPhase=""

    (
        SECONDS=0
        while (( SECONDS < odfCsvPollMax )); do
            csvName="$(oc --kubeconfig="${kubeconfig}" get subscription.operators.coreos.com "${ODF_SUBSCRIPTION_NAME}" \
                -n "${ODF_INSTALL_NAMESPACE}" \
                -o jsonpath='{.status.installedCSV}' || true)"
            if [[ -n "${csvName}" ]]; then
                csvPhase="$(oc --kubeconfig="${kubeconfig}" get csv "${csvName}" \
                    -n "${ODF_INSTALL_NAMESPACE}" \
                    -o jsonpath='{.status.phase}' || true)"
                [[ "${csvPhase}" == "Succeeded" ]] && break
            fi
            : "Waiting for ODF CSV Succeeded (${SECONDS}/${odfCsvPollMax}s, csv=${csvName:-pending})"
            sleep "${odfCsvPollInt}"
        done
        [[ "${csvPhase}" == "Succeeded" ]]
        true
    )
}

# ApplyStorageCluster — create/update the spoke StorageCluster CR (idempotent).
ApplyStorageCluster() {
    typeset kubeconfig="${1:?}"

    jq -cn \
        --arg scName "${ODF_STORAGE_CLUSTER_NAME}" \
        --arg ns "${ODF_INSTALL_NAMESPACE}" \
        --arg backendSc "${ODF_BACKEND_STORAGE_CLASS}" \
        --arg size "${ODF_VOLUME_SIZE}" \
        '{
            apiVersion: "ocs.openshift.io/v1",
            kind: "StorageCluster",
            metadata: {
                name: $scName,
                namespace: $ns,
                annotations: {
                    "uninstall.ocs.openshift.io/cleanup-policy": "delete",
                    "uninstall.ocs.openshift.io/mode": "graceful"
                }
            },
            spec: {
                resourceProfile: "balanced",
                managedResources: {cephBlockPools: {
                    defaultStorageClass: true,
                    defaultVirtualizationStorageClass: true
                }},
                storageDeviceSets: [{
                    name: ("ocs-deviceset-" + $backendSc),
                    count: 1,
                    replica: 3,
                    portable: true,
                    deviceClass: "ssd",
                    resources: {},
                    placement: {},
                    dataPVCTemplate: {spec: {
                        accessModes: ["ReadWriteOnce"],
                        resources: {requests: {storage: $size}},
                        storageClassName: $backendSc,
                        volumeMode: "Block"
                    }}
                }]
            }
        }' | oc --kubeconfig="${kubeconfig}" apply -f -
}

# GetMonPvcJson — mon PVC list (name/phase/volume/node) for AZ diversity checks.
GetMonPvcJson() {
    typeset kubeconfig="${1:?}"

    oc --kubeconfig="${kubeconfig}" get pvc -n "${ODF_INSTALL_NAMESPACE}" -o json |
        jq -c '
            [
              .items[]
              | select(
                  (.metadata.name | test("^rook-ceph-mon"))
                  or ((.metadata.labels.app // "") == "rook-ceph-mon")
                )
              | {
                  name: .metadata.name,
                  phase: (.status.phase // "Unknown"),
                  volume: (.spec.volumeName // ""),
                  node: (
                    .metadata.annotations["volume.kubernetes.io/selected-node"] // ""
                  )
                }
            ]
        '
}

# ResolvePvZone — topology zone for a bound PV (empty if unresolved).
ResolvePvZone() {
    typeset kubeconfig="${1:?}"
    typeset pvName="${2:?}"
    typeset zone=""

    [[ -n "${pvName}" ]] || { printf ''; return 0; }

    zone="$(oc --kubeconfig="${kubeconfig}" get pv "${pvName}" -o json | jq -r '
        (
          .spec.nodeAffinity.required.nodeSelectorTerms[]?.matchExpressions[]?
          | select(.key == "topology.kubernetes.io/zone")
          | .values[0]
        ) // (
          .metadata.labels["topology.kubernetes.io/zone"]
        ) // empty
    ' | head -n 1 || true)"
    printf '%s' "${zone}"
}

# ResolveNodeZone — zone label for a node name.
ResolveNodeZone() {
    typeset kubeconfig="${1:?}"
    typeset nodeName="${2:?}"

    [[ -n "${nodeName}" ]] || { printf ''; return 0; }
    oc --kubeconfig="${kubeconfig}" get node "${nodeName}" \
        -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}' || true
}

# AnalyzeMonPvcAz — prints: pendingCount boundCount distinctZones hasDuplicateAz
# Example: 1 2 1 true
AnalyzeMonPvcAz() {
    typeset kubeconfig="${1:?}"
    typeset monJson='' name='' phase='' volume='' node='' zone=''
    typeset -i pendingCount=0 boundCount=0
    typeset -A zoneMap=()
    typeset -a zoneArr=()

    monJson="$(GetMonPvcJson "${kubeconfig}")"
    while IFS=$'\t' read -r name phase volume node; do
        [[ -n "${name}" ]] || continue
        if [[ "${phase}" != "Bound" ]]; then
            ((++pendingCount)) || true
            continue
        fi
        ((++boundCount)) || true
        zone="$(ResolvePvZone "${kubeconfig}" "${volume}")"
        if [[ -z "${zone}" && -n "${node}" ]]; then
            zone="$(ResolveNodeZone "${kubeconfig}" "${node}")"
        fi
        [[ -n "${zone}" ]] || continue
        if [[ -z "${zoneMap[${zone}]+x}" ]]; then
            zoneMap["${zone}"]=1
            zoneArr+=("${zone}")
        else
            zoneMap["${zone}"]=$((zoneMap["${zone}"] + 1))
        fi
    done < <(jq -r '.[] | [.name, .phase, .volume, .node] | @tsv' 0<<<"${monJson}")

    typeset hasDuplicateAz='false'
    typeset z=
    for z in "${zoneArr[@]+"${zoneArr[@]}"}"; do
        if (( zoneMap["${z}"] > 1 )); then
            hasDuplicateAz='true'
            break
        fi
    done

    printf '%d %d %d %s' "${pendingCount}" "${boundCount}" "${#zoneArr[@]}" "${hasDuplicateAz}"
}

# FailOnMonAzCollision — DFBUGS-13020 hard-fail when Bound mon PVCs share an AZ.
# No PVC delete / StorageCluster recreate workaround. Writes a marker for JUnit.
FailOnMonAzCollision() {
    typeset kubeconfig="${1:?}"
    typeset clusterName="${2:-spoke}"
    typeset -i pendingCount="${3:-0}" boundCount="${4:-0}" distinctZones="${5:-0}"
    typeset hasDuplicateAz="${6:-false}"
    typeset marker=""

    : "FAIL: DFBUGS-13020 — ODF Rook mon-canary PVC binding race on AWS gp3-csi (WaitForFirstConsumer) locked mon PVCs to duplicate AZ (spoke=${clusterName} pending=${pendingCount} bound=${boundCount} distinctAz=${distinctZones} duplicateAz=${hasDuplicateAz}). Hard-fail; no remediation."
    if [[ -n "${ARTIFACT_DIR}" ]]; then
        marker="${ARTIFACT_DIR}/odf-spoke-${clusterName}-DFBUGS-13020.marker"
        printf 'DFBUGS-13020 pending=%d bound=%d distinctAz=%d duplicateAz=%s\n' \
            "${pendingCount}" "${boundCount}" "${distinctZones}" "${hasDuplicateAz}" > "${marker}"
    fi
    oc --kubeconfig="${kubeconfig}" get "storagecluster/${ODF_STORAGE_CLUSTER_NAME}" \
        -n "${ODF_INSTALL_NAMESPACE}" -o wide || true
    oc --kubeconfig="${kubeconfig}" get pvc -n "${ODF_INSTALL_NAMESPACE}" \
        -l app=rook-ceph-mon -o wide || true
    oc --kubeconfig="${kubeconfig}" get pods -n "${ODF_INSTALL_NAMESPACE}" \
        -l app=rook-ceph-mon -o wide || true
    return 1
}
# AssertStorageClusterReady — hard-fail unless StorageCluster phase is Ready.
AssertStorageClusterReady() {
    typeset kubeconfig="${1:?}"
    typeset phase=""

    phase="$(oc --kubeconfig="${kubeconfig}" get "storagecluster/${ODF_STORAGE_CLUSTER_NAME}" \
        -n "${ODF_INSTALL_NAMESPACE}" \
        -o jsonpath='{.status.phase}')"
    if [[ "${phase}" != "Ready" ]]; then
        : "StorageCluster phase=${phase:-unknown} (want Ready)"
        return 1
    fi
}

# HasKubeVirtCrd — true when CNV/KubeVirt CRD is registered on the spoke.
HasKubeVirtCrd() {
    typeset kubeconfig="${1:?}"
    oc --kubeconfig="${kubeconfig}" get crd virtualmachines.kubevirt.io 1>/dev/null
}

# RequiresVirtStorageClass — true when the job asks for the ODF virt SC.
RequiresVirtStorageClass() {
    [[ "${ODF_DEFAULT_STORAGE_CLASS}" == *-ceph-rbd-virtualization ]]
}

# WaitAndAssertVirtStorageClass — after StorageCluster Ready + KubeVirt CRD, ODF must
# create ocs-storagecluster-ceph-rbd-virtualization. Wait then hard-fail the step if absent.
# Prefer `cmd || return 1` over `if ! cmd; then return 1; fi` — callers must still use
# `WaitAndAssertVirtStorageClass ... || exit 1` inside InstallOdfOnSpoke (bash can ignore
# a function's return-1 from an if/then under set -e).
WaitAndAssertVirtStorageClass() {
    typeset kubeconfig="${1:?}"
    typeset clusterName="${2:-spoke}"
    typeset virtSc="${ODF_DEFAULT_STORAGE_CLASS}"

    RequiresVirtStorageClass || return 0

    if ! HasKubeVirtCrd "${kubeconfig}"; then
        : "FAIL: virt StorageClass ${virtSc} required but KubeVirt CRD virtualmachines.kubevirt.io is missing on ${clusterName} (install CNV before ODF)"
        return 1
    fi

    : "Waiting for virt StorageClass ${virtSc} on ${clusterName} (timeout=${odfVirtScWait})"
    oc --kubeconfig="${kubeconfig}" wait "storageclass/${virtSc}" --for=create \
            --timeout="${odfVirtScWait}" || {
        : "FAIL: StorageClass ${virtSc} not created within ${odfVirtScWait} on ${clusterName} after StorageCluster Ready + KubeVirt CRD"
        oc --kubeconfig="${kubeconfig}" get storagecluster -n "${ODF_INSTALL_NAMESPACE}" -o wide || true
        oc --kubeconfig="${kubeconfig}" get sc -o wide || true
        oc --kubeconfig="${kubeconfig}" get crd virtualmachines.kubevirt.io -o yaml \
            > "${ARTIFACT_DIR}/odf-spoke-${clusterName}-kubevirt-crd.yaml" 2>&1 || true
        return 1
    }

    oc --kubeconfig="${kubeconfig}" get storageclass "${virtSc}" 1>/dev/null || {
        : "FAIL: StorageClass ${virtSc} still missing on ${clusterName} after wait"
        return 1
    }
    : "Virt StorageClass ${virtSc} present on ${clusterName}"
}

# AssertOdfInstallSuccess — post-Ready assertions before declaring spoke ODF success.
AssertOdfInstallSuccess() {
    typeset kubeconfig="${1:?}"
    typeset clusterName="${2:-spoke}"

    AssertStorageClusterReady "${kubeconfig}" || return 1

    # Hard requirement for CCLM-style jobs: virt SC must exist or this step fails.
    if RequiresVirtStorageClass; then
        if ! oc --kubeconfig="${kubeconfig}" get storageclass "${ODF_DEFAULT_STORAGE_CLASS}" 1>/dev/null; then
            : "FAIL: StorageClass ${ODF_DEFAULT_STORAGE_CLASS} missing on ${clusterName} at AssertOdfInstallSuccess"
            oc --kubeconfig="${kubeconfig}" get sc -o wide || true
            return 1
        fi
    fi
}

# WaitStorageClusterAndNoobaaReady — wait for StorageCluster + NooBaa Ready.
# Bounded mon PVC AZ diversity check first (gp3-csi WaitForFirstConsumer can bind two
# mon PVCs into one AZ). DFBUGS-13020: hard-fail once duplicate AZ among Bound mon PVCs
# has been stuck for ODF_MON_AZ_STUCK_SECONDS — no remediation. Then oc wait for
# StorageCluster phase=Ready. Do not reset caller SECONDS — track elapsed locally.
WaitStorageClusterAndNoobaaReady() {
    typeset kubeconfig="${1:?}"
    typeset clusterName="${2:-spoke}"
    typeset phase=""
    typeset -i pendingCount=0 boundCount=0 distinctZones=0
    typeset hasDuplicateAz='false'
    typeset -i stuckSince=-1
    typeset -i startSec="${SECONDS}"
    typeset -i elapsed=0
    typeset -i remaining=0
    typeset analysis=""

    : "Mon AZ diversity checks (bounded) before StorageCluster Ready wait"
    while (( (elapsed = SECONDS - startSec) < odfScPollMax )); do
        phase="$(oc --kubeconfig="${kubeconfig}" get "storagecluster/${ODF_STORAGE_CLUSTER_NAME}" \
            -n "${ODF_INSTALL_NAMESPACE}" \
            -o jsonpath='{.status.phase}' || true)"
        if [[ "${phase}" == "Ready" ]]; then
            break
        fi

        analysis="$(AnalyzeMonPvcAz "${kubeconfig}")"
        read -r pendingCount boundCount distinctZones hasDuplicateAz <<<"${analysis:-0 0 0 false}"
        : "StorageCluster phase=${phase:-unknown} mons pending=${pendingCount} bound=${boundCount} distinctAz=${distinctZones} duplicateAz=${hasDuplicateAz} (${elapsed}/${odfScPollMax}s)"

        # Duplicate AZ among Bound mon PVCs is enough. Requiring pending>0 missed the
        # all-Bound / two-AZ hang (mons never schedule; StorageCluster stays Progressing).
        if [[ "${hasDuplicateAz}" == "true" ]] && (( boundCount >= 2 )); then
            if (( stuckSince < 0 )); then
                stuckSince="${elapsed}"
            fi
            # DFBUGS-13020: hard-fail after stuck window — no RemediateMonAzCollision.
            if (( (elapsed - stuckSince) >= odfMonAzStuck )); then
                FailOnMonAzCollision "${kubeconfig}" "${clusterName}" "${pendingCount}" \
                    "${boundCount}" "${distinctZones}" "${hasDuplicateAz}" || return 1
            fi
        else
            stuckSince=-1
        fi

        sleep "${odfMonAzPoll}"
    done

    if [[ "${phase}" != "Ready" ]]; then
        remaining=$(( odfScPollMax - (SECONDS - startSec) ))
        (( remaining < 1 )) && remaining=1
        : "Waiting for StorageCluster phase=Ready (remaining ${remaining}s)"
        oc --kubeconfig="${kubeconfig}" wait \
            "storagecluster/${ODF_STORAGE_CLUSTER_NAME}" \
            -n "${ODF_INSTALL_NAMESPACE}" \
            --for=jsonpath='{.status.phase}'=Ready \
            --timeout="${remaining}s" || return 1
    fi

    # Assert phase explicitly so a timed-out wait cannot be masked later.
    AssertStorageClusterReady "${kubeconfig}" || return 1

    : "Waiting for NooBaa phase=Ready"
    oc --kubeconfig="${kubeconfig}" wait \
        noobaa/noobaa \
        -n "${ODF_INSTALL_NAMESPACE}" \
        --for=jsonpath='{.status.phase}'=Ready \
        --timeout="${odfScPollMax}s" || return 1
    typeset noobaaPhase=""
    noobaaPhase="$(oc --kubeconfig="${kubeconfig}" get noobaa/noobaa \
        -n "${ODF_INSTALL_NAMESPACE}" \
        -o jsonpath='{.status.phase}')" || return 1
    [[ "${noobaaPhase}" == "Ready" ]] || return 1
}

# ConfigureDefaultStorage — set virtualization SC and snapshot class as cluster defaults.
# When ODF_DEFAULT_STORAGE_CLASS ends in -ceph-rbd-virtualization the SC only exists after
# the KubeVirt virtualmachines.kubevirt.io CRD is registered (by CNV) AND StorageCluster is
# Ready. Distinguish "CNV absent" vs "ODF not Ready" so logs are not misleading.
ConfigureDefaultStorage() {
    typeset kubeconfig="${1:?}"
    typeset scName="" scPhase="" annKey="" scJson=""

    if [[ "${ODF_DEFAULT_STORAGE_CLASS}" == *-ceph-rbd-virtualization ]] && \
       ! oc --kubeconfig="${kubeconfig}" get storageclass "${ODF_DEFAULT_STORAGE_CLASS}" 1>/dev/null; then
        scPhase="$(oc --kubeconfig="${kubeconfig}" get "storagecluster/${ODF_STORAGE_CLUSTER_NAME}" \
            -n "${ODF_INSTALL_NAMESPACE}" \
            -o jsonpath='{.status.phase}' || true)"
        if ! HasKubeVirtCrd "${kubeconfig}"; then
            : "Virt StorageClass ${ODF_DEFAULT_STORAGE_CLASS} absent: KubeVirt CRD not registered (CNV not installed yet); skipping default annotation — later CNV/ODF reconcile will create it"
            return 0
        fi
        if [[ "${scPhase}" != "Ready" ]]; then
            : "Virt StorageClass ${ODF_DEFAULT_STORAGE_CLASS} absent: StorageCluster phase=${scPhase:-unknown} (ODF not Ready yet); refusing success"
            return 1
        fi
        : "Virt StorageClass ${ODF_DEFAULT_STORAGE_CLASS} absent despite CNV CRD + StorageCluster Ready"
        return 1
    fi

    # Clear cluster + kubevirt defaults on every SC, then set both on the chosen default.
    # Caller uses ConfigureDefaultStorage || exit 1 (errexit off inside this function), so
    # listing/clear/set must use || return 1 — not || true — or conflicting defaults can
    # soft-PASS. Only remove keys that exist (absent annotations are not an error).
    scJson="$(oc --kubeconfig="${kubeconfig}" get sc -o json)" || return 1
    while IFS= read -r scName; do
        [[ -n "${scName}" ]] || continue
        typeset -a clearArgs=()
        while IFS= read -r annKey; do
            [[ -n "${annKey}" ]] || continue
            clearArgs+=("${annKey}-")
        done < <(jq -r --arg n "${scName}" '
            .items[] | select(.metadata.name == $n) | .metadata.annotations // {} |
            keys[] |
            select(. == "storageclass.kubernetes.io/is-default-class" or
                   . == "storageclass.kubevirt.io/is-default-virt-class")
        ' <<<"${scJson}")
        (( ${#clearArgs[@]} == 0 )) && continue
        oc --kubeconfig="${kubeconfig}" annotate storageclass "${scName}" \
            "${clearArgs[@]}" --overwrite 1>/dev/null || return 1
    done < <(jq -r '.items[].metadata.name' <<<"${scJson}")

    oc --kubeconfig="${kubeconfig}" annotate storageclass "${ODF_DEFAULT_STORAGE_CLASS}" \
        storageclass.kubernetes.io/is-default-class=true \
        storageclass.kubevirt.io/is-default-virt-class=true --overwrite || return 1

    while IFS= read -r vscName; do
        [[ -n "${vscName}" ]] || continue
        oc --kubeconfig="${kubeconfig}" annotate "volumesnapshotclass/${vscName}" \
            snapshot.storage.kubernetes.io/is-default-class- --overwrite 1>/dev/null || true
    done < <(oc --kubeconfig="${kubeconfig}" get volumesnapshotclass -o json | jq -r '.items[].metadata.name' || true)

    oc --kubeconfig="${kubeconfig}" annotate volumesnapshotclass "${ODF_SNAPSHOT_CLASS}" \
        snapshot.storage.kubernetes.io/is-default-class=true --overwrite 1>/dev/null || true

    oc --kubeconfig="${kubeconfig}" rollout restart deployment/csi-snapshot-controller \
        -n openshift-cluster-storage-operator 1>/dev/null || true
}

# InstallOdfOnSpoke — full ODF install on one spoke; writes 0/1 to resultFile.
# Critical: do NOT put the install body on the LHS of `cmd || handler` AND do NOT wrap
# it in `if ! ( set -e; body ); then ...; fi`. In both cases bash suppresses errexit for
# the duration of the condition/`||` LHS, so `set -e` inside the subshell is a no-op:
# a failing `oc wait` / `return 1` is ignored and a later `printf 0` soft-PASSes the spoke.
# Run the subshell as a plain command, capture rc, then branch on that.
InstallOdfOnSpoke() {
    typeset clusterName="${1:?}"
    typeset kubeconfig="${2:?}"
    typeset resultFile="${3:?}"
    typeset startingCsv="" ogName=""
    typeset targetOgName="${ODF_INSTALL_NAMESPACE}-operatorgroup"
    typeset -i installRc=0
    typeset -i spokeT0=$SECONDS

    set +e
    (
        set -euxo pipefail; shopt -s inherit_errexit

        # Namespace: oc create namespace gives backward/forward API version compatibility.
        oc --kubeconfig="${kubeconfig}" create namespace "${ODF_INSTALL_NAMESPACE}" \
            --dry-run=client -o yaml --save-config | oc --kubeconfig="${kubeconfig}" apply -f -

        # Delete any pre-existing OperatorGroup that is NOT our target. OLM rejects multiple
        # OperatorGroups per namespace, so a conflicting leftover from a prior run must be removed
        # before we apply ours. Skipping the target means re-runs do not destroy an existing OG.
        while IFS= read -r ogName; do
            [[ -n "${ogName}" ]] || continue
            [[ "${ogName}" == "${targetOgName}" ]] && continue
            oc --kubeconfig="${kubeconfig}" delete operatorgroup "${ogName}" \
                -n "${ODF_INSTALL_NAMESPACE}" --ignore-not-found 1>/dev/null
        done < <(oc --kubeconfig="${kubeconfig}" get operatorgroup -n "${ODF_INSTALL_NAMESPACE}" \
            -o json | jq -r '.items[].metadata.name' || true)

        # OperatorGroup: jq marshals all variable values into JSON; oc apply is idempotent.
        jq -cn \
            --arg name "${targetOgName}" \
            --arg ns "${ODF_INSTALL_NAMESPACE}" \
            '{
                apiVersion: "operators.coreos.com/v1",
                kind: "OperatorGroup",
                metadata: {name: $name, namespace: $ns},
                spec: {targetNamespaces: [$ns]}
            }' | oc --kubeconfig="${kubeconfig}" apply -f -

        startingCsv="$(ResolveStartingCsv "${kubeconfig}" || true)"

        # Subscription: jq marshals all values and conditionally sets startingCSV.
        # No CSV pre-deletion — oc apply is idempotent; deleting a live CSV would break ODF on re-run.
        jq -cn \
            --arg channel "${ODF_OPERATOR_CHANNEL}" \
            --arg name "${ODF_SUBSCRIPTION_NAME}" \
            --arg ns "${ODF_INSTALL_NAMESPACE}" \
            --arg csv "${startingCsv}" \
            '{
                apiVersion: "operators.coreos.com/v1alpha1",
                kind: "Subscription",
                metadata: {name: $name, namespace: $ns},
                spec: {
                    channel: $channel,
                    installPlanApproval: "Automatic",
                    name: $name,
                    source: "redhat-operators",
                    sourceNamespace: "openshift-marketplace"
                }
            } | if $csv != "" then .spec.startingCSV = $csv else . end' |
            oc --kubeconfig="${kubeconfig}" apply -f -

        WaitCsvSucceeded "${kubeconfig}"

        oc --kubeconfig="${kubeconfig}" wait --for=create \
            deployment/ocs-operator \
            -n "${ODF_INSTALL_NAMESPACE}" \
            --timeout="${odfOcsOperatorBuffer}s"
        oc --kubeconfig="${kubeconfig}" wait deployment/ocs-operator \
            -n "${ODF_INSTALL_NAMESPACE}" \
            --for=condition=Available \
            --timeout=5m

        oc --kubeconfig="${kubeconfig}" label nodes cluster.ocs.openshift.io/openshift-storage='' \
            --selector='node-role.kubernetes.io/worker' \
            --overwrite

        # Verify every worker node received the ODF storage label.
        # ODF schedules OSDs only onto labeled nodes; a mismatch means at least one worker
        # was silently skipped and the StorageCluster will fail to reach Ready.
        typeset -i _workerCount _labeledCount
        _workerCount="$(oc --kubeconfig="${kubeconfig}" get nodes \
            --selector='node-role.kubernetes.io/worker' \
            -o json | jq '.items | length')"
        _labeledCount="$(oc --kubeconfig="${kubeconfig}" get nodes \
            --selector='cluster.ocs.openshift.io/openshift-storage' \
            -o json | jq '.items | length')"
        : "ODF storage label check: ${_labeledCount}/${_workerCount} worker nodes labeled on ${clusterName}"
        (( _workerCount > 0 && _labeledCount == _workerCount ))

        oc --kubeconfig="${kubeconfig}" wait --for=create crd/storageclusters.ocs.openshift.io \
            --timeout=5m

        ApplyStorageCluster "${kubeconfig}"

        # `|| exit 1` is required: bash 5.x can ignore a function's `return 1` under
        # `set -e` when that return originates inside an `if ! ...; then` list (soft PASS).
        WaitStorageClusterAndNoobaaReady "${kubeconfig}" "${clusterName}" || exit 1
        # Virt SC is created by ODF only after Ready + KubeVirt CRD. Fail this step
        # (resultFile=1) if it never appears — do not hand a broken spoke to MTV/VMs.
        WaitAndAssertVirtStorageClass "${kubeconfig}" "${clusterName}" || exit 1
        ConfigureDefaultStorage "${kubeconfig}" || exit 1
        AssertOdfInstallSuccess "${kubeconfig}" "${clusterName}" || exit 1

        oc --kubeconfig="${kubeconfig}" get storagecluster,storageclass \
            -n "${ODF_INSTALL_NAMESPACE}" \
            > "${ARTIFACT_DIR}/odf-spoke-${clusterName}-status.txt"
        printf '0' > "${resultFile}"
    )
    installRc=$?
    set -e

    typeset -i spokeElapsed=$(( SECONDS - spokeT0 ))
    typeset monAzName="Spoke ${clusterName}: Mon AZ diversity (DFBUGS-13020)"
    typeset installName="Spoke ${clusterName}: ODF install"

    if (( installRc != 0 )); then
        DumpSpokeOdfDiagnostics "${clusterName}" "${kubeconfig}"
        printf '1' > "${resultFile}"
        if [[ -f "${ARTIFACT_DIR}/odf-spoke-${clusterName}-DFBUGS-13020.marker" ]]; then
            AppendJunit FAIL "${monAzName}" "${spokeElapsed}" \
                "DFBUGS-13020 mon PVC AZ collision; see odf-spoke-${clusterName}-DFBUGS-13020.marker"
        else
            AppendJunit PASS "${monAzName}" "${spokeElapsed}" ""
        fi
        AppendJunit FAIL "${installName}" "${spokeElapsed}" \
            "Failed (rc=${installRc}); see diagnostics in odf-spoke-${clusterName}/"
        return 1
    fi
    AppendJunit PASS "${monAzName}" "${spokeElapsed}" ""
    AppendJunit PASS "${installName}" "${spokeElapsed}" ""
    true
}

typeset -a clusterNamesArr=()
mapfile -t clusterNamesArr < <(LoadSpokeClusterNames)

typeset -a spokeKubeconfigsArr=()
mapfile -t spokeKubeconfigsArr < <(LoadSpokeKubeconfigs "${clusterNamesArr[@]}")

resultsDir="$(mktemp -d "${ARTIFACT_DIR}/odf-spoke-install.XXXXXX")"

typeset -i failedCount=0 idx waitRc=0
typeset resultFile="" storedRc=""

if (( ${#clusterNamesArr[@]} == 1 )); then
    # Single spoke: call directly to avoid background subprocess overhead.
    # Do NOT put InstallOdfOnSpoke on the LHS of `||` / inside `if !` — that
    # suppresses errexit for the whole function (including its install subshell).
    # Run in a normal context, capture rc, then inspect the result file.
    resultFile="${resultsDir}/cluster-1.result"
    typeset -i spokeInstallRc=0
    set +e
    InstallOdfOnSpoke "${clusterNamesArr[0]}" "${spokeKubeconfigsArr[0]}" "${resultFile}"
    spokeInstallRc=$?
    set -e
    if [[ -f "${resultFile}" ]]; then
        storedRc="$(<"${resultFile}")"
        [[ "${storedRc}" == "0" ]] || failedCount=1
    else
        : "InstallOdfOnSpoke left no result file (rc=${spokeInstallRc}); counting as failure"
        failedCount=1
    fi
else
    # Multiple spokes: install in parallel so total wall-clock time is ~1x per-spoke
    # rather than N x per-spoke (each ODF install takes ~60-90 min).
    typeset -a pidsArr=()
    for ((idx = 0; idx < ${#clusterNamesArr[@]}; idx++)); do
        resultFile="${resultsDir}/cluster-$((idx + 1)).result"
        InstallOdfOnSpoke "${clusterNamesArr[idx]}" "${spokeKubeconfigsArr[idx]}" "${resultFile}" &
        pidsArr+=($!)
    done

    for ((idx = 0; idx < ${#pidsArr[@]}; idx++)); do
        resultFile="${resultsDir}/cluster-$((idx + 1)).result"
        waitRc=0
        wait "${pidsArr[idx]}" || waitRc=$?

        if [[ -f "${resultFile}" ]]; then
            storedRc="$(<"${resultFile}")"
            [[ "${storedRc}" == "0" ]] || ((++failedCount))
        elif (( waitRc != 0 )); then
            ((++failedCount))
        fi
    done
fi

WriteJunit

(( failedCount == 0 ))
true
