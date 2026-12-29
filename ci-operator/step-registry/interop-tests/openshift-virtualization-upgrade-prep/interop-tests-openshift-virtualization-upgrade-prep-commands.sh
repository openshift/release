#!/bin/bash
#
# Prepares the ACM spoke cluster for CNV upgrade tests. Runs before
# interop-tests-openshift-virtualization-upgrade-tests.
#
# Responsibilities:
#   1. Resolve CNV_TARGET_VERSION from spoke packagemanifest (when CNV_TARGET_MAJOR_MINOR is set)
#      and write it to ${SHARED_DIR}/cnv-target-version for the test step to consume.
#   2. Configure the default storage class and ODF volume snapshot class.
#   3. Ensure CDI StorageProfile has RWX Block as the first claimPropertySet.
#   4. Restart ODF RBD CSI and HPP CSI to flush stale volume locks (post-OCP-upgrade).
#   5. Wait for RHEL/Windows boot image DataImportCrons to be UpToDate.
#   6. Prepare OLM install plans so the pending plan targets CNV_TARGET_VERSION.
#   7. Slow down HCO workload update controller so VMIs remain outdated long enough
#      for observability tests to pass (kubevirt_vmi_number_of_outdated metric).
#
set -euxo pipefail; shopt -s inherit_errexit

eval "$(
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    "${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/refs/heads/main/libs/bash/common/EnsureReqs.sh
)"; EnsureReqs jq yq

# Resolve the FIRST (lowest) kubevirt-hyperconverged x.y.z for major.minor from the spoke catalog.
# Used for one-hop upgrade tests where the target is the initial z-stream entry point for the minor
# (e.g. 4.21.0). OLM's upgrade graph often has a direct 'replaces' edge from the latest 4.20.z to
# the first 4.21.z. Catalogs may skip that first z-stream (e.g. 4.21.17 → 4.22.6, not 4.22.0);
# PrepareCnvOlmForUpgradeTest retargets to the CSV OLM actually offers.
ResolveCnvFirstVersion() {
    typeset majorMinor="${1:?}" channel="${2:?}"
    oc get packagemanifest kubevirt-hyperconverged -n openshift-marketplace -o json \
        | jq -r --arg ch "${channel}" --arg prefix "${majorMinor}." '
            .status.channels[]
            | select(.name == $ch)
            | .entries[]
            | select(.version | startswith($prefix))
            | .version' \
        | sort -V | head -n1
}

# CnvCsvNameToVersion: Print the x.y.z from a kubevirt-hyperconverged-operator CSV name.
CnvCsvNameToVersion() {
    typeset csvName="${1:?}"; (($#)) && shift
    typeset ver="${csvName#kubevirt-hyperconverged-operator.v}"
    [[ "${ver}" != "${csvName}" ]]
    [[ "${ver}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]
    printf '%s\n' "${ver}"
    true
}

# CnvSameMajorMinor: Return 0 when two x.y.z versions share the same major.minor.
CnvSameMajorMinor() {
    typeset left="${1:?}"; (($#)) && shift
    typeset right="${1:?}"; (($#)) && shift
    [[ "${left%.*}" == "${right%.*}" ]]
}

# CnvVersionGte: Return 0 when the first x.y.z version is greater than or equal to the second.
CnvVersionGte() {
    typeset left="${1:?}"; (($#)) && shift
    typeset right="${1:?}"; (($#)) && shift
    if [[ "$(printf '%s\n%s\n' "${left}" "${right}" | sort -V | tail -n1)" == "${left}" ]]; then
        return 0
    fi
    return 1
}

# WriteCnvTargetVersion: Export CNV_TARGET_VERSION and write it for the upgrade-tests step.
WriteCnvTargetVersion() {
    typeset ver="${1:?}"; (($#)) && shift
    export CNV_TARGET_VERSION="${ver}"
    printf '%s\n' "${CNV_TARGET_VERSION}" > "${SHARED_DIR}/cnv-target-version"
    : "CNV_TARGET_VERSION=${CNV_TARGET_VERSION} written to ${SHARED_DIR}/cnv-target-version"
    true
}

# True when planCsv is the same x.y as CNV_TARGET_VERSION and z >= the resolved first
# z-stream (catalog skipped older patches). Retargets CNV_TARGET_VERSION to planCsv.
IsCnvOfferedTargetPlan() {
    typeset planCsv="${1:?}"; (($#)) && shift
    typeset planVer='' firstVer="${CNV_TARGET_VERSION:?}"
    [[ "${planCsv}" == kubevirt-hyperconverged-operator.v* ]] || return 1
    planVer="$(CnvCsvNameToVersion "${planCsv}")"
    CnvSameMajorMinor "${planVer}" "${firstVer}" || return 1
    CnvVersionGte "${planVer}" "${firstVer}" || return 1
    if [[ "${planVer}" != "${firstVer}" ]]; then
        : "Catalog skipped ${firstVer}; OLM offered ${planVer} — retargeting"
        WriteCnvTargetVersion "${planVer}"
    fi
    return 0
}

# WaitForNewInstallPlan: Poll until OLM publishes an install plan other than the one just completed.
WaitForNewInstallPlan() {
    typeset subApi="${1:?}"; (($#)) && shift
    typeset ns="${1:?}"; (($#)) && shift
    typeset seenPlan="${1:?}"; (($#)) && shift
    typeset seenCsv="${1:?}"; (($#)) && shift
    typeset -i waitMax="${1:?}"; (($#)) && shift
    typeset -i waitInt="${1:?}"; (($#)) && shift
    (
        SECONDS=0
        typeset newPlan='' newCsv=''
        until [[ -n "${newPlan}" && ( "${newPlan}" != "${seenPlan}" || "${newCsv}" != "${seenCsv}" ) ]]; do
            (( SECONDS >= waitMax )) && {
                : "Timed out waiting for a new install plan after ${seenPlan}/${seenCsv}"
                exit 1
            }
            newPlan="$(oc get "${subApi}" -n "${ns}" \
                -o jsonpath='{.status.installplan.name}' || true)"
            newCsv=''
            if [[ -n "${newPlan}" ]]; then
                newCsv="$(oc get "installplan/${newPlan}" -n "${ns}" \
                    -o jsonpath='{.spec.clusterServiceVersionNames[0]}' || true)"
            fi
            [[ -n "${newPlan}" && ( "${newPlan}" != "${seenPlan}" || "${newCsv}" != "${seenCsv}" ) ]] && break
            : "Waiting for a new install plan after ${seenPlan}/${seenCsv} (${SECONDS}/${waitMax}s, current=${newPlan}/${newCsv})"
            sleep "${waitInt}"
        done
        true
    )
}

# Retry: Re-run a command until it succeeds or the time budget is spent.
Retry() {
    typeset -i maxSecs="${1:?}"; (($#)) && shift
    typeset -i delay="${1:?}"; (($#)) && shift

    (
        typeset -i lastExitCode=0
        SECONDS=0
        until "$@"; do
            lastExitCode=$?
            if (( SECONDS >= maxSecs )); then
                exit "${lastExitCode}"
            fi
            : "Command failed. Retrying in ${delay}s (${SECONDS}/${maxSecs}s)"
            sleep "${delay}"
        done
        true
    )
    true
}

# SetDefaultStorageClassForCnv: Mark one StorageClass as the default Kubernetes and KubeVirt class.
SetDefaultStorageClassForCnv() {
    typeset storageClassName="${1:?}"; (($#)) && shift
    oc get "storageclass/${storageClassName}" > /dev/null || {
        printf 'ERROR: StorageClass %s not found (interop-tests-deploy-odf must complete first)\n' \
            "${storageClassName}" >&2
        oc get sc || true
        exit 1
    }
    oc get storageclass -o name | xargs -trI{} oc patch {} -p \
        '{"metadata": {"annotations": {"storageclass.kubernetes.io/is-default-class": "false", "storageclass.kubevirt.io/is-default-virt-class": "false"}}}'
    oc patch storageclass "${storageClassName}" -p \
        '{"metadata": {"annotations": {"storageclass.kubernetes.io/is-default-class": "true", "storageclass.kubevirt.io/is-default-virt-class": "true"}}}'
    true
}

# Cnv__WaitRhelBootImportCronsUpToDate: Wait until RHEL and Windows boot-image DataImportCrons are UpToDate.
Cnv__WaitRhelBootImportCronsUpToDate() {
    typeset dvNamespace="${1:?}"; (($#)) && shift
    typeset waitTimeout="${CNV_BOOT_IMPORT_CRON_UPTODATE_WAIT_TIMEOUT}"
    typeset -i appearTimeoutSec=600
    typeset -i deadline=$((SECONDS + appearTimeoutSec))
    typeset -a bootCrons=()
    typeset cronName

    while (( SECONDS < deadline )); do
        bootCrons=()
        while read -r cronName; do
            [[ -n "${cronName}" ]] && bootCrons+=("${cronName}")
        done < <(
            oc get dataimportcron -n "${dvNamespace}" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' \
                | grep -E '^(rhel[0-9]+|windows[0-9]*)-image-cron$' || true
        )
        ((${#bootCrons[@]})) && break
        sleep 10
    done

    ((${#bootCrons[@]})) || {
        : "No RHEL/Windows DataImportCrons in ${dvNamespace} after ${appearTimeoutSec}s"
        Cnv__DumpBootImportCronFailureDiagnostics "${dvNamespace}"
        exit 1
    }

    for cronName in "${bootCrons[@]}"; do
        oc wait DataImportCron -n "${dvNamespace}" "${cronName}" \
            --for=condition=UpToDate --timeout="${waitTimeout}" || {
            Cnv__DumpBootImportCronFailureDiagnostics "${dvNamespace}" "${cronName}"
            exit 1
        }
    done
    true
}

# Cnv__RedactUrlCredentials: Strip URL userinfo and credential query parameters
# from stdin. Resource names and other query parameters stay. GNU sed; the cli
# image provides it. '#' is the delimiter because the pattern contains '|'.
# Userinfo stops at '/' so a digest reference (image@sha256:...) is kept, and
# the user:password form consumes a password that itself contains '@'.
# The scheme match is case-insensitive. The value match stops before a double
# quote or backslash so a credential at the end of a JSON string does not eat
# the closer.
# Twin: RedactUrlCredentials in
# interop-tests-openshift-virtualization-upgrade-tests-commands.sh.
# Update both when the credential names change.
Cnv__RedactUrlCredentials() {
    sed -E 's#(https?://)[^/?[:space:]@"\\]*:[^/[:space:]"\\]*@#\1REDACTED@#gI; s#(https?://)[^/?[:space:]@"\\]*@#\1REDACTED@#gI; s#([?&]([^=&[:space:]"\\]*[-_])?(token|password|passwd|secret|api_key|apikey|key|signature|sig|credential|security-token)=)[^&[:space:]"\\]*#\1REDACTED#gI'
}

# Cnv__DiagRequestTimeout: Print an oc --request-timeout value. Cnv__OnPrepExit
# sets CNV_DIAG_DEADLINE to an epoch second. Each call uses the seconds left,
# capped at 60, so one stalled apiserver cannot spend the whole grace period.
# Outside that trap the deadline is unset and the cap is 60s. Returns 1 when
# the deadline has passed; callers skip the oc call.
# Twin: DiagRequestTimeout in
# interop-tests-openshift-virtualization-upgrade-tests-commands.sh.
Cnv__DiagRequestTimeout() {
    typeset -i remaining=0
    typeset -i cap=60
    if [[ -z "${CNV_DIAG_DEADLINE:-}" ]]; then
        printf '%s\n' "${cap}s"
        return 0
    fi
    remaining=$(( CNV_DIAG_DEADLINE - $(date +%s) ))
    if (( remaining < 1 )); then
        return 1
    fi
    if (( remaining > cap )); then
        remaining=${cap}
    fi
    printf '%s\n' "${remaining}s"
}

# Set by Cnv__DumpCnvOnFailureDiagnostics so Cnv__OnPrepExit skips a second
# pass after boot-import failure paths that already collected CNV diagnostics.
typeset -i _cnvDiagCollected=0

# Cnv__DumpCnvOnFailureDiagnostics: Collect filtered PVC, VolumeSnapshot, HCO,
# VM, and VMI status for CNV failure root-cause analysis.
# Artifacts keep name plus status and conditions, including free-text messages
# so resource names in those messages remain. Messages pass through
# Cnv__RedactUrlCredentials. VM and VMI queries are cluster-wide. The projection
# keeps name, phase, and conditions, so spec and cloudInitNoCloud userData are
# not collected. oc stderr goes to a sibling .oc-err.txt. A failed query removes
# its JSON artifact: a missing file means collection failed, and [] or {} means
# the query succeeded. Writes artifacts to $ARTIFACT_DIR. All commands are
# best-effort. Sets _cnvDiagCollected so the EXIT trap does not re-run this
# collector after Cnv__DumpBootImportCronFailureDiagnostics. Request timeouts
# come from Cnv__DiagRequestTimeout.
# Twin: DumpCnvOnFailureDiagnostics in
# interop-tests-openshift-virtualization-upgrade-tests-commands.sh.
# Keep this collector's request timeout and redaction in step with that copy.
Cnv__DumpCnvOnFailureDiagnostics() {
    typeset dvNamespace="${1:-openshift-virtualization-os-images}"
    typeset requestTimeout=""
    # The EXIT trap calls this after the step has already failed. A stalled
    # API request must not hold the trap open until Prow kills the step.
    # Set before any oc call so a partial run still suppresses the trap's
    # second pass.
    _cnvDiagCollected=1

    if ! requestTimeout="$(Cnv__DiagRequestTimeout)"; then
        : "CNV diagnostic budget exhausted; skipping PVC collection"
    else
    oc get pvc -n "${dvNamespace}" --request-timeout="${requestTimeout}" -o json \
        2>>"${ARTIFACT_DIR}/cnv-pvcs-on-failure.oc-err.txt" \
        | jq '[.items[]? | {
            name: .metadata.name,
            namespace: .metadata.namespace,
            phase: .status.phase,
            capacity: .status.capacity.storage,
            accessModes: .status.accessModes,
            conditions: [(.status.conditions // [])[] | {type, status, reason, message}]
          }]' \
        | Cnv__RedactUrlCredentials \
        > "${ARTIFACT_DIR}/cnv-pvcs-on-failure.json" \
        || rm -f "${ARTIFACT_DIR}/cnv-pvcs-on-failure.json"
    fi
    if ! requestTimeout="$(Cnv__DiagRequestTimeout)"; then
        : "CNV diagnostic budget exhausted; skipping VolumeSnapshot collection"
    else
    oc get volumesnapshot -n "${dvNamespace}" --request-timeout="${requestTimeout}" -o json \
        2>>"${ARTIFACT_DIR}/cnv-volumesnapshots-on-failure.oc-err.txt" \
        | jq '[.items[]? | {
            name: .metadata.name,
            namespace: .metadata.namespace,
            readyToUse: .status.readyToUse,
            restoreSize: .status.restoreSize,
            error: .status.error.message,
            conditions: [(.status.conditions // [])[] | {type, status, reason, message}]
          }]' \
        | Cnv__RedactUrlCredentials \
        > "${ARTIFACT_DIR}/cnv-volumesnapshots-on-failure.json" \
        || rm -f "${ARTIFACT_DIR}/cnv-volumesnapshots-on-failure.json"
    fi
    if ! requestTimeout="$(Cnv__DiagRequestTimeout)"; then
        : "CNV diagnostic budget exhausted; skipping HCO collection"
    else
    oc get hco kubevirt-hyperconverged -n openshift-cnv --request-timeout="${requestTimeout}" -o json \
        2>>"${ARTIFACT_DIR}/cnv-hco-on-failure.oc-err.txt" \
        | jq '{
            name: .metadata.name,
            namespace: .metadata.namespace,
            observedGeneration: .status.observedGeneration,
            conditions: [(.status.conditions // [])[] | {type, status, reason, message}],
            versions: [.status.versions[]? | {name, version}]
          }' \
        | Cnv__RedactUrlCredentials \
        > "${ARTIFACT_DIR}/cnv-hco-on-failure.json" \
        || rm -f "${ARTIFACT_DIR}/cnv-hco-on-failure.json"
    fi
    # Name, run strategy, and status only, in every namespace. Omits spec,
    # annotations, and cloudInitNoCloud userData. oc stderr stays out of the
    # JSON file.
    if ! requestTimeout="$(Cnv__DiagRequestTimeout)"; then
        : "CNV diagnostic budget exhausted; skipping VM collection"
    else
    oc get vm -A --request-timeout="${requestTimeout}" -o json \
        2>>"${ARTIFACT_DIR}/cnv-vms-on-failure.oc-err.txt" \
        | jq '[.items[]? | {
            namespace: .metadata.namespace,
            name: .metadata.name,
            runStrategy: (.spec.runStrategy // .spec.running),
            printableStatus: .status.printableStatus,
            ready: .status.ready,
            conditions: [(.status.conditions // [])[] | {type, status, reason, message}]
        }]' \
        | Cnv__RedactUrlCredentials \
        > "${ARTIFACT_DIR}/cnv-vms-on-failure.json" \
        || rm -f "${ARTIFACT_DIR}/cnv-vms-on-failure.json"
    fi
    if ! requestTimeout="$(Cnv__DiagRequestTimeout)"; then
        : "CNV diagnostic budget exhausted; skipping VMI collection"
    else
    oc get vmi -A --request-timeout="${requestTimeout}" -o json \
        2>>"${ARTIFACT_DIR}/cnv-vmis-on-failure.oc-err.txt" \
        | jq '[.items[]? | {
            namespace: .metadata.namespace,
            name: .metadata.name,
            phase: .status.phase,
            conditions: [(.status.conditions // [])[] | {type, status, reason, message}]
        }]' \
        | Cnv__RedactUrlCredentials \
        > "${ARTIFACT_DIR}/cnv-vmis-on-failure.json" \
        || rm -f "${ARTIFACT_DIR}/cnv-vmis-on-failure.json"
    fi
    true
}

# Cnv__DumpBootImportCronFailureDiagnostics: Save filtered DataImportCron,
# DataVolume, DataSource, and pod status, redacted importer logs, and
# namespace Events. $2 may be empty when no cron was found. PVC, VolumeSnapshot,
# HCO, and VM snapshots are in Cnv__DumpCnvOnFailureDiagnostics.
# Event text, condition messages, and pod termination messages pass through
# Cnv__RedactUrlCredentials: importer errors repeat the source URL. Resource
# names in those messages stay. oc stderr goes to a sibling .oc-err.txt. A
# failed JSON query removes its artifact: a missing file means collection
# failed, and [] or {} means the query succeeded.
Cnv__DumpBootImportCronFailureDiagnostics() {
    typeset dvNamespace="${1:?}"; (($#)) && shift
    typeset cronName="${1:-}"
    # Same bound as Cnv__DumpCnvOnFailureDiagnostics. This runs before exit 1,
    # so a stalled events or log request would delay the EXIT trap.
    typeset requestTimeout="60s"

    # Status, conditions, and import-tracking timestamps. currentImports links
    # an in-progress import to its DataVolume. lastExecutionTimestamp is the
    # last poll; lastImportTimestamp is the last completed import. The cron
    # template can carry registry URLs and is omitted.
    if [[ -n "${cronName}" ]]; then
        oc get dataimportcron "${cronName}" -n "${dvNamespace}" --request-timeout="${requestTimeout}" -o json \
            2>>"${ARTIFACT_DIR}/cnv-dataimportcron-${cronName}-on-failure.oc-err.txt" \
            | jq '{
                name: .metadata.name,
                namespace: .metadata.namespace,
                managedDataSource: .spec.managedDataSource,
                schedule: .spec.schedule,
                conditions: [(.status.conditions // [])[] | {type, status, reason, message}],
                currentImports: [(.status.currentImports // [])[] | {
                    dataVolumeName: (.dataVolumeName // .DataVolumeName),
                    digest: (.digest // .Digest)
                }],
                lastExecutionTimestamp: .status.lastExecutionTimestamp,
                lastImportTimestamp: .status.lastImportTimestamp,
                lastImportedPVC: .status.lastImportedPVC.name
              }' \
            | Cnv__RedactUrlCredentials \
            > "${ARTIFACT_DIR}/cnv-dataimportcron-${cronName}-on-failure.json" \
            || rm -f "${ARTIFACT_DIR}/cnv-dataimportcron-${cronName}-on-failure.json"
    else
        oc get dataimportcron -n "${dvNamespace}" --request-timeout="${requestTimeout}" -o json \
            2>>"${ARTIFACT_DIR}/cnv-dataimportcrons-on-failure.oc-err.txt" \
            | jq '[.items[]? | {
                name: .metadata.name,
                namespace: .metadata.namespace,
                managedDataSource: .spec.managedDataSource,
                schedule: .spec.schedule,
                conditions: [(.status.conditions // [])[] | {type, status, reason, message}],
                currentImports: [(.status.currentImports // [])[] | {
                    dataVolumeName: (.dataVolumeName // .DataVolumeName),
                    digest: (.digest // .Digest)
                }],
                lastExecutionTimestamp: .status.lastExecutionTimestamp,
                lastImportTimestamp: .status.lastImportTimestamp,
                lastImportedPVC: .status.lastImportedPVC.name
              }]' \
            | Cnv__RedactUrlCredentials \
            > "${ARTIFACT_DIR}/cnv-dataimportcrons-on-failure.json" \
            || rm -f "${ARTIFACT_DIR}/cnv-dataimportcrons-on-failure.json"
    fi
    oc get datavolume -n "${dvNamespace}" --request-timeout="${requestTimeout}" -o json \
        2>>"${ARTIFACT_DIR}/cnv-datavolumes-on-failure.oc-err.txt" \
        | jq '[.items[]? | {
            name: .metadata.name,
            namespace: .metadata.namespace,
            sourceType: (
                if .spec.source then (.spec.source | keys[0] // "unknown")
                elif .spec.sourceRef then "sourceRef"
                else "unknown"
                end
            ),
            phase: .status.phase,
            conditions: [(.status.conditions // [])[] | {type, status, reason, message}],
            progress: .status.progress
          }]' \
        | Cnv__RedactUrlCredentials \
        > "${ARTIFACT_DIR}/cnv-datavolumes-on-failure.json" \
        || rm -f "${ARTIFACT_DIR}/cnv-datavolumes-on-failure.json"
    oc get datasource -n "${dvNamespace}" --request-timeout="${requestTimeout}" -o json \
        2>>"${ARTIFACT_DIR}/cnv-datasources-on-failure.oc-err.txt" \
        | jq '[.items[]? | {
            name: .metadata.name,
            namespace: .metadata.namespace,
            # Full source object. Cnv__RedactUrlCredentials on this JSON stream
            # strips URL userinfo and credential query parameters.
            sourceRef: .spec.source,
            conditions: [(.status.conditions // [])[] | {type, status, reason, message}]
          }]' \
        | Cnv__RedactUrlCredentials \
        > "${ARTIFACT_DIR}/cnv-datasources-on-failure.json" \
        || rm -f "${ARTIFACT_DIR}/cnv-datasources-on-failure.json"
    # Current and previous termination for app and init containers. Keeps
    # CrashLoopBackOff together with the prior OOMKilled/exit code. Omits env,
    # volume mounts, and the pod spec.
    oc get pods -n "${dvNamespace}" --request-timeout="${requestTimeout}" -o json \
        2>>"${ARTIFACT_DIR}/cnv-boot-image-pods-on-failure.oc-err.txt" \
        | jq '
            def terminated: {
                reason, exitCode, signal, message, startedAt, finishedAt
            };
            def containerPhase:
                if .waiting then {waiting: {reason: .waiting.reason, message: .waiting.message}}
                elif .running then {running: {startedAt: .running.startedAt}}
                elif .terminated then {terminated: (.terminated | terminated)}
                else null end;
            def containerDiag: {
                name, ready, restartCount,
                state: (if .state then (.state | containerPhase) else null end),
                lastState: (if .lastState then (.lastState | containerPhase) else null end)
            };
            [.items[]? | {
                name: .metadata.name,
                phase: .status.phase,
                containerStatuses: [(.status.containerStatuses // [])[] | containerDiag],
                initContainerStatuses: [(.status.initContainerStatuses // [])[] | containerDiag],
                conditions: [(.status.conditions // [])[] | {type, status, reason, message}]
            }]' \
        | Cnv__RedactUrlCredentials \
        > "${ARTIFACT_DIR}/cnv-boot-image-pods-on-failure.json" \
        || rm -f "${ARTIFACT_DIR}/cnv-boot-image-pods-on-failure.json"
    oc get events -n "${dvNamespace}" --request-timeout="${requestTimeout}" --sort-by='.metadata.creationTimestamp' \
        2>>"${ARTIFACT_DIR}/cnv-boot-image-events-on-failure.oc-err.txt" \
        | Cnv__RedactUrlCredentials \
        > "${ARTIFACT_DIR}/cnv-boot-image-events-on-failure.txt" || true
    Cnv__DumpCnvOnFailureDiagnostics "${dvNamespace}"

    # Capture importer pod logs (current + previous) — best-effort, bounded.
    # Strip URL userinfo and credential query parameters before writing the artifact.
    typeset podName
    while read -r podName; do
        [[ -z "${podName}" ]] && continue
        oc logs "${podName}" -n "${dvNamespace}" --request-timeout="${requestTimeout}" --tail=500 2>&1 \
            | Cnv__RedactUrlCredentials \
            > "${ARTIFACT_DIR}/cnv-importer-log-${podName}.txt" || true
        oc logs "${podName}" -n "${dvNamespace}" --request-timeout="${requestTimeout}" --previous --tail=200 2>&1 \
            | Cnv__RedactUrlCredentials \
            >> "${ARTIFACT_DIR}/cnv-importer-log-${podName}.txt" || true
    done < <(
        oc get pods -n "${dvNamespace}" --request-timeout="${requestTimeout}" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' \
            | grep -E 'importer' || true
    )
    true
}

# Cnv__ToggleCommonBootImageImport: Set HCO enableCommonBootImageImport and wait until HCO is Available.
Cnv__ToggleCommonBootImageImport() {
    typeset status="${1:?}"; (($#)) && shift
    Retry 25 5 oc patch hco kubevirt-hyperconverged -n openshift-cnv \
        --type=merge \
        -p "$(jq -cn --argjson v "${status}" '{"spec":{"enableCommonBootImageImport":$v}}')"

    oc scale deployment hco-operator --replicas 1 -n openshift-cnv

    oc wait hco kubevirt-hyperconverged -n openshift-cnv \
        --for=condition='Available' \
        --timeout='5m'
    true
}

# Cnv__WaitNamespacePvcsIdle: Wait until no PVC in the namespace is Pending,
# Lost, or Terminating. On timeout, calls
# Cnv__DumpBootImportCronFailureDiagnostics — callers today pass only the
# boot-image DV namespace; a non-boot-image namespace would get empty import
# artifacts (DataImportCron / importer pods) and is not an intended use.
Cnv__WaitNamespacePvcsIdle() {
    typeset ns="${1:?}"; (($#)) && shift
    typeset -i wMax="${1:?}"; (($#)) && shift
    (
        typeset -i wInt=10
        typeset pending
        SECONDS=0
        # Query before entering the loop so the until condition reflects real
        # cluster state on the very first check (pending='' would exit immediately).
        pending="$(oc get pvc -n "${ns}" -o jsonpath-as-json='{.items[*]}' \
            | jq -r '.[] | select(.status.phase | test("Terminating|Pending|Lost")) | .metadata.name' || true)"
        until [[ -z "${pending}" ]]; do
            if (( SECONDS >= wMax )); then
                oc get pvc -n "${ns}" -o wide \
                    > "${ARTIFACT_DIR}/cnv-stuck-pvcs-${ns}.txt" || true
                Cnv__DumpBootImportCronFailureDiagnostics "${ns}"
                : "PVCs still not idle in ${ns} after ${wMax}s: ${pending:-<see artifact>}"
                exit 1
            fi
            : "Waiting for PVCs in ${ns} to be idle (${SECONDS}/${wMax}s)"
            sleep "${wInt}"
            pending="$(oc get pvc -n "${ns}" -o jsonpath-as-json='{.items[*]}' \
                | jq -r '.[] | select(.status.phase | test("Terminating|Pending|Lost")) | .metadata.name' || true)"
        done
        true
    )
    true
}

# Cnv__ForceDeleteStuckPvcs: Drop finalizers from PVCs that are stuck deleting.
Cnv__ForceDeleteStuckPvcs() {
    typeset ns="${1:?}"; (($#)) && shift
    typeset pvcName
    while read -r pvcName; do
        [[ -n "${pvcName}" ]] || continue
        : "Removing finalizers from stuck PVC ${ns}/${pvcName}"
        oc patch pvc "${pvcName}" -n "${ns}" \
            -p '{"metadata":{"finalizers":null}}' --type=merge || true
    done < <(
        oc get pvc -n "${ns}" -o jsonpath-as-json='{.items[*]}' \
            | jq -r '.[] | select(.metadata.deletionTimestamp != null) | .metadata.name' || true
    )
    true
}

# Cnv__WaitBootImagesUpToDate: Enable common boot-image import and wait for crons and PVCs to settle.
Cnv__WaitBootImagesUpToDate() {
    typeset dvNamespace="openshift-virtualization-os-images"
    typeset -i pvcWaitTimeout="${CNV_DV_NAMESPACE_PVC_WAIT_TIMEOUT}"
    typeset importEnabled=''

    SetDefaultStorageClassForCnv "${CNV_TARGET_STORAGE_CLASS}"

    importEnabled="$(oc get hco kubevirt-hyperconverged -n openshift-cnv \
        -o jsonpath='{.spec.enableCommonBootImageImport}')"
    if [[ "${importEnabled}" != "true" ]]; then
        Cnv__ToggleCommonBootImageImport "true"
    else
        : "enableCommonBootImageImport already true"
    fi

    Cnv__WaitRhelBootImportCronsUpToDate "${dvNamespace}"

    if ! Cnv__WaitNamespacePvcsIdle "${dvNamespace}" "${pvcWaitTimeout}"; then
        Cnv__ForceDeleteStuckPvcs "${dvNamespace}"
        Cnv__WaitNamespacePvcsIdle "${dvNamespace}" "${CNV_DV_NAMESPACE_PVC_RETRY_WAIT_TIMEOUT}"
    fi

    oc get pvc -n "${dvNamespace}"
    true
}

# ConfigureOdfVolumeSnapshotClass: Mark the ODF RBD VolumeSnapshotClass as the default snapshot class.
ConfigureOdfVolumeSnapshotClass() {
    typeset -r snapClass='ocs-storagecluster-rbdplugin-snapclass'
    typeset -r snapCtrlNs='openshift-cluster-storage-operator'
    typeset -r snapDeploy='csi-snapshot-controller'

    if ! oc get volumesnapshotclass "${snapClass}" 1>/dev/null; then
        : "VolumeSnapshotClass ${snapClass} not found; skipping default snapshot class setup"
        return 0
    fi

    oc get volumesnapshotclass -o name \
        | xargs -rI{} oc annotate {} snapshot.storage.kubernetes.io/is-default-class- --overwrite
    oc annotate volumesnapshotclass "${snapClass}" \
        snapshot.storage.kubernetes.io/is-default-class=true --overwrite

    if oc -n "${snapCtrlNs}" get deployment "${snapDeploy}" 1>/dev/null; then
        oc -n "${snapCtrlNs}" rollout restart "deployment/${snapDeploy}"
        oc -n "${snapCtrlNs}" rollout status "deployment/${snapDeploy}" --timeout=5m
    fi
    true
}

# EnsureCdiStorageProfileRwx: Put ReadWriteMany Block first on the CDI StorageProfile claim sets.
EnsureCdiStorageProfileRwx() {
    typeset storageClassName="${1:?}"; (($#)) && shift

    if ! oc get storageprofile "${storageClassName}" 1>/dev/null; then
        : "StorageProfile ${storageClassName} not found; skipping RWX patch"
        return 0
    fi

    oc patch storageprofile "${storageClassName}" --type=merge -p \
        "$(jq -cn '{
            "spec": {
                "claimPropertySets": [
                    {"accessModes": ["ReadWriteMany"], "volumeMode": "Block"},
                    {"accessModes": ["ReadWriteOnce"], "volumeMode": "Block"},
                    {"accessModes": ["ReadWriteOnce"], "volumeMode": "Filesystem"}
                ]
            }
        }')"

    : "StorageProfile ${storageClassName} patched — RWX Block is now the first claimPropertySet"
    oc get storageprofile "${storageClassName}" \
        -o jsonpath='{.spec.claimPropertySets}' | jq .
    true
}

# WaitOdfCsiHealthy: Restart the ODF RBD CSI controller and node plugin and wait until they roll out.
WaitOdfCsiHealthy() {
    typeset -r odfNs="openshift-storage"
    typeset -r rbdDeploy="openshift-storage.rbd.csi.ceph.com-ctrlplugin"
    typeset -r rbdNodeDs="openshift-storage.rbd.csi.ceph.com-nodeplugin"
    : "Restarting ODF RBD CSI controller and node plugin to flush stale volume locks"
    oc -n "${odfNs}" rollout restart "deployment/${rbdDeploy}"
    oc -n "${odfNs}" rollout status "deployment/${rbdDeploy}" --timeout=5m
    oc -n "${odfNs}" rollout restart "daemonset/${rbdNodeDs}"
    oc -n "${odfNs}" rollout status "daemonset/${rbdNodeDs}" --timeout=10m
    true
}

# Wait for the ODF StorageCluster and underlying Ceph cluster to be fully healthy
# after an OCP upgrade. The OCP node drain/reboot cycle causes Ceph OSDs to restart
# and PGs to enter recovery/rebalancing state. Performing large writes (e.g. 70 GiB
# Windows DV import) or CSI clone operations while Ceph is still recovering causes
# severe I/O slowdown and DV timeout failures. This function waits for:
#   1. StorageCluster phase = Ready
#   2. CephCluster health = HEALTH_OK or HEALTH_WARN (not ERROR / UNKNOWN)
WaitOdfStorageClusterHealthy() {
    typeset -r odfNs="openshift-storage"
    typeset -r scName="ocs-storagecluster"
    typeset -i waitMaxSec=1800  # 30 min — OSD recovery after full upgrade can take 10–20 min
    typeset -i pollIntervalSec=30

    (
        typeset scPhase=''
        SECONDS=0
        : "Waiting for ODF StorageCluster ${scName} to be Ready (max ${waitMaxSec}s)"
        until [[ "${scPhase}" == "Ready" ]]; do
            scPhase="$(oc get storagecluster "${scName}" -n "${odfNs}" \
                -o jsonpath='{.status.phase}' || true)"
            [[ "${scPhase}" == "Ready" ]] && break
            (( SECONDS >= waitMaxSec )) && {
                oc get storagecluster "${scName}" -n "${odfNs}" -o yaml \
                    > "${ARTIFACT_DIR}/odf-storagecluster-not-ready.yaml" || true
                : "Timed out waiting for StorageCluster ${scName} to be Ready (phase=${scPhase})"
                exit 1
            }
            : "StorageCluster phase=${scPhase:-<empty>}; waiting (${SECONDS}/${waitMaxSec}s)"
            sleep "${pollIntervalSec}"
        done
        : "StorageCluster ${scName} is Ready"

        typeset cephHealth=''
        : "Waiting for CephCluster health to be HEALTH_OK or HEALTH_WARN"
        until [[ "${cephHealth}" == "HEALTH_OK" || "${cephHealth}" == "HEALTH_WARN" ]]; do
            cephHealth="$(oc get cephcluster -n "${odfNs}" \
                -o jsonpath='{.items[0].status.ceph.health}' || true)"
            [[ "${cephHealth}" == "HEALTH_OK" || "${cephHealth}" == "HEALTH_WARN" ]] && break
            (( SECONDS >= waitMaxSec )) && {
                oc get cephcluster -n "${odfNs}" -o yaml \
                    > "${ARTIFACT_DIR}/odf-cephcluster-unhealthy.yaml" || true
                : "Timed out waiting for CephCluster to be HEALTH_OK/WARN (health=${cephHealth})"
                exit 1
            }
            : "CephCluster health=${cephHealth:-<empty>}; waiting (${SECONDS}/${waitMaxSec}s)"
            sleep "${pollIntervalSec}"
        done
        : "CephCluster health=${cephHealth} — ODF storage cluster is ready for I/O"
        true
    )
    true
}
# Retry a read that prints its result to stdout, propagating failure.
# Distinct from the shared Retry helper above, which ends in an unconditional
# `true` and so reports success even when its retries are exhausted. A readiness
# gate cannot use that: an exhausted read would look like a successful empty
# result, which is exactly the "passes on absence" failure this gate exists to
# prevent.
Hpp__RetryRead() {
    typeset -i maxSecs="${1:?}"; (($#)) && shift
    typeset -i delay="${1:?}"; (($#)) && shift
    typeset -i deadline=$(( SECONDS + maxSecs ))
    typeset out=''
    while :; do
        if out="$("$@")"; then
            printf '%s\n' "${out}"
            return 0
        fi
        if (( SECONDS >= deadline )); then
            return 1
        fi
        : "Read failed; retrying in ${delay}s"
        sleep "${delay}"
    done
}

# As Hpp__RetryRead, but for a command whose result is a side effect rather than
# stdout. Used for the snapshot, which writes to a file precisely so that a
# large document never reaches argv or an xtrace line.
Hpp__RetryCmd() {
    typeset -i maxSecs="${1:?}"; (($#)) && shift
    typeset -i delay="${1:?}"; (($#)) && shift
    typeset -i deadline=$(( SECONDS + maxSecs ))
    while ! "$@"; do
        if (( SECONDS >= deadline )); then
            return 1
        fi
        : "Command failed; retrying in ${delay}s"
        sleep "${delay}"
    done
}

# Report whether a resource exists, distinguishing absence from a failed read.
# Prints "present" or "absent"; returns non-zero when the API call itself fails,
# so a transient error is never mistaken for "this component is not installed"
# and silently skipped.
Hpp__ResourceState() {
    typeset out
    out="$(oc get "$@" --ignore-not-found -o name)" || return 1
    if [[ -n "${out//[[:space:]]/}" ]]; then printf 'present\n'; else printf 'absent\n'; fi
}

# One consistent view per poll, written to ${outFile}: the hpp-pool-*
# deployments and the CSI DaemonSet pods, fetched together so the completeness
# check and the readiness check cannot be computed from two different moments.
#
# These documents stay in files and are never passed as arguments. openshift-cnv
# is large enough that `jq --argjson "$(oc get ... -o json)"` fails with
# "Argument list too long", and under set -x every byte of such an argument is
# also copied into the build log once per poll.
#
# The label is the operator's own: getNodesByDaemonSet selects CSI pods with it,
# and storagePoolDeploymentsByStoragePool selects pool deployments with it, so
# filtering server-side matches what the operator itself considers in scope and
# keeps both documents small.
# Returns non-zero when either API call or the merge fails.
Hpp__Snapshot() {
    typeset ns="${1:?}"; (($#)) && shift
    typeset outFile="${1:?}"; (($#)) && shift
    typeset -r label='k8s-app=hostpath-provisioner'
    typeset scratch
    typeset -i rc=0
    scratch="$(mktemp -d)" || return 1
    {
        oc get deployment -n "${ns}" -l "${label}" -o json > "${scratch}/deployments.json" \
            && oc get pods -n "${ns}" -l "${label}" -o json > "${scratch}/pods.json" \
            && jq -n --slurpfile d "${scratch}/deployments.json" \
                     --slurpfile p "${scratch}/pods.json" \
                     '{deployments: ($d[0].items // []), pods: ($p[0].items // [])}' \
                 > "${outFile}"
    } || rc=1
    rm -rf "${scratch}"
    return "${rc}"
}

# Names of the hpp-pool-* deployments in a snapshot file, one per line.
Hpp__SnapshotPoolNames() {
    jq -r '.deployments[] | select(.metadata.name | startswith("hpp-pool-")) | .metadata.name' \
        "${1:?}"
}

# {uid: generation} for the hpp-pool-* deployments in a snapshot, written to
# ${outFile}. Recorded before the rollout restart so the gate can require each
# deployment's generation to have moved past it, which is what proves the
# restart reached the API rather than the deployment merely looking healthy on
# the revision it already had. Keyed by uid, not name, so a pool deleted and
# recreated under the same name is treated as new rather than held to the old
# generation forever.
Hpp__WritePoolGenerations() {
    typeset snapshotFile="${1:?}"; (($#)) && shift
    typeset outFile="${1:?}"; (($#)) && shift
    jq '[.deployments[]
         | select(.metadata.name | startswith("hpp-pool-"))
         | {key: (.metadata.uid // ""), value: (.metadata.generation // 0)}]
        | from_entries' "${snapshotFile}" > "${outFile}"
}

# Blockers describing an incomplete pool set.
#
# The expected set is established independently of the pool deployments
# themselves. The HPP operator creates one pool deployment per storage pool per
# node on which the CSI DaemonSet has a live pod (reconcileStoragePools iterates
# getNodesByDaemonSet), and labels each deployment with its pool and pins it to
# its node through a required nodeAffinity on kubernetes.io/hostname. Counting
# those CSI pods therefore yields the number and identity of pool deployments
# that ought to exist, derived from something other than the deployments.
#
# HPP's own .status.storagePoolStatuses cannot serve here: it reports
# DesiredReady as len(deployments) — the pools it found, not the pools it wants
# — so two healthy deployments report 2/2 while a third is missing entirely.
#
# Each declared pool is matched by its exact label rather than counted, because
# a leftover group covering every node would otherwise stand in for a declared
# pool that has no deployments at all.
#
# The operator labels a pool's deployments
# getResourceNameWithMaxLength(poolName, "hpp", 63), which is "<poolName>-hpp"
# while that fits in 63 characters and otherwise
# "<poolName[0:50]>-<fnv1a32(poolName)>-hpp" — note the hash covers the pool
# name alone, and the suffix follows it. Reproducing that exactly, FNV-1a and
# all, is what keeps long names honest: a prefix match would both accept a
# stale group whose hash differs and reject two legitimately deployed pools
# that happen to share their first 50 characters.
#
# When the expected set cannot be established at all, the gate stays blocked
# rather than assuming completeness.
Hpp__ListCompletenessBlockers() {
    typeset snapshotFile="${1:?}"; (($#)) && shift
    typeset csiDs="${1:?}"; (($#)) && shift
    typeset declaredPools="${1:?}"; (($#)) && shift
    jq -r --arg csiDs "${csiDs}" --arg declaredPools "${declaredPools}" '
        def poolOf: .metadata.labels["kubevirt.io.hostpath-provisioner/storagePool"] // "<unlabelled>";
        def nodeOf:
            (try .spec.template.spec.affinity.nodeAffinity
                 .requiredDuringSchedulingIgnoredDuringExecution
                 .nodeSelectorTerms[0].matchExpressions[0].values[0]
             catch null) // empty;

        # FNV-1a (32-bit), as the operator uses. XOR only ever touches the low
        # byte here, and the multiply is split into 16-bit halves so no
        # intermediate exceeds the 2^53 that doubles represent exactly.
        # Pool names are DNS labels, so codepoints and bytes coincide.
        def xor8($a; $b):
            reduce range(0;8) as $i (0;
                . + (if ((($a / pow(2;$i)) | floor) % 2) != ((($b / pow(2;$i)) | floor) % 2)
                     then pow(2;$i) else 0 end));
        def fnv1a32:
            reduce (explode[]) as $c (2166136261;
                ((. - (. % 256)) + xor8(. % 256; $c % 256)) as $h
                | (($h / 65536) | floor) as $hi
                | ($h % 65536) as $lo
                | ((($hi * 16777619) % 65536) * 65536 + $lo * 16777619) % 4294967296);
        def tohex8:
            . as $n | [range(7;-1;-1) | ((($n / pow(16;.)) | floor) % 16)]
            | map("0123456789abcdef"[.:.+1]) | join("");
        def labelOf($n):
            if (($n | length) + 4) <= 63 then $n + "-hpp"
            else $n[0:50] + "-" + ($n | fnv1a32 | tohex8) + "-hpp" end;

        ($declaredPools | split("\n") | map(select(length > 0))) as $declared
        | ( .pods
            | map(select(.metadata.deletionTimestamp == null))
            | map(select(any((.metadata.ownerReferences // [])[];
                             .kind == "DaemonSet" and .name == $csiDs)))
            | map(.spec.nodeName // empty)
            | unique ) as $expectedNodes
        | ( .deployments | map(select(.metadata.name | startswith("hpp-pool-"))) ) as $pools
        | if ($expectedNodes | length) == 0 then
              ["no live \($csiDs) DaemonSet pod found, so the expected pool set cannot be established"]
          else
              $declared | map(
                  . as $n
                  | labelOf($n) as $label
                  | ($pools | map(select(poolOf == $label))) as $mine
                  | if ($mine | length) == 0 then
                        "declared pool \($n) has no deployment at all"
                    else
                        ($mine | map(nodeOf) | unique) as $covered
                        | ($expectedNodes - $covered) as $missing
                        | if ($missing | length) > 0 then
                              "pool \($n) has no deployment on node(s): \($missing | join(", "))"
                          else empty end
                    end)
          end
        | .[]' "${snapshotFile}"
}

# Names of the hpp-pool-* deployments in a snapshot that are not fully rolled
# out on the generation the restart created. A deployment counts as ready only
# once its generation has advanced past the pre-restart baseline, its controller
# has observed that generation, every replica is updated, ready and available,
# and no replica from the previous ReplicaSet survives.
#
# The baseline comparison matters because the rest of the check only describes
# whatever generation the deployment currently has. A deployment that was never
# restarted — because the restart call failed — but is healthy on its old
# revision would otherwise satisfy every other condition and pass the gate
# without the remount this step exists to perform. Deployments absent from the
# baseline were created after it was taken and carry no such requirement.
Hpp__ListNotReady() {
    typeset snapshotFile="${1:?}"; (($#)) && shift
    typeset baselineFile="${1:?}"; (($#)) && shift
    jq -r --slurpfile baseline "${baselineFile}" '
        ($baseline[0] // {}) as $base
        | .deployments[]
        | select(.metadata.name | startswith("hpp-pool-"))
        | . as $d
        | ($d.spec.replicas // 1) as $want
        | ($d.status.updatedReplicas // 0) as $updated
        | ($d.metadata.generation // 0) as $gen
        | ($base[$d.metadata.uid // ""]) as $wasGen
        | select(
            ($wasGen != null and $gen <= $wasGen)
            or ($d.status.observedGeneration // 0) < $gen
            or $updated < $want
            or ($d.status.replicas // 0) > $updated
            or ($d.status.readyReplicas // 0) < $want
            or ($d.status.availableReplicas // 0) < $want
            or ($d.status.unavailableReplicas // 0) > 0
          )
        | $d.metadata.name' "${snapshotFile}"
}

# Names of the storage pools the HostPathProvisioner CR declares with a
# pvcTemplate — the pools that produce hpp-pool-* deployments. Pools without a
# pvcTemplate provision straight from a host path and create no deployments.
# Returns non-zero when the API call fails.
Hpp__ListDeclaredPvcTemplatePools() {
    typeset crName="${1:?}"; (($#)) && shift
    typeset json
    json="$(oc get hostpathprovisioner "${crName}" -o json)" || return 1
    jq -r '(.spec.storagePools // [])[] | select(.pvcTemplate != null) | (.name // empty)' \
        <<< "${json}"
}

# Collect everything needed to tell apart the ways an HPP pool gets stuck:
# a pool pod that cannot attach its backing volume, a pool whose PVC never
# bound, and a pool the operator never created on a node.
Hpp__DumpPoolDiagnostics() {
    typeset ns="${1:?}"; (($#)) && shift
    typeset reason="${1:?}"; (($#)) && shift
    typeset out="${ARTIFACT_DIR}/hpp-pool-deployments-stuck.txt"
    {
        printf '=== reason ===\n%s\n' "${reason}"
        printf '\n=== hostpathprovisioner ===\n'
        oc get hostpathprovisioner -o yaml 2>&1
        printf '\n=== deployments in %s ===\n' "${ns}"
        oc get deployment -n "${ns}" -o wide 2>&1
        printf '\n=== pods in %s (wide) ===\n' "${ns}"
        oc get pods -n "${ns}" -o wide 2>&1
        printf '\n=== hpp pool pod descriptions ===\n'
        oc describe pods -n "${ns}" -l 'k8s-app=hostpath-provisioner' 2>&1
        printf '\n=== pvcs in %s ===\n' "${ns}"
        oc get pvc -n "${ns}" -o wide 2>&1
        printf '\n=== volumeattachments ===\n'
        oc get volumeattachment -o wide 2>&1
        printf '\n=== events in %s ===\n' "${ns}"
        oc get events -n "${ns}" --sort-by=.lastTimestamp 2>&1
    } > "${out}" || true
    : "HPP pool diagnostics written to ${out}"
    true
}

# Restart the HPP operator deployment and CSI DaemonSet to flush any stale
# in-flight volume operation locks that can accumulate after OCP node upgrades
# (drain/reboot cycle). Mirrors WaitOdfCsiHealthy for the HPP storage stack.
# Also force-restarts every hpp-pool-* deployment so each pool pod remounts the
# PVC backing its storage pool against the freshly restarted CSI node plugin,
# then gates on the pool set being both complete and fully rolled out.
#
# The gate must not pass on absence. A pool the operator has not created yet, a
# pool between ReplicaSets, and a failed API list all look identical to a check
# that merely asks "is anything unready?" — nothing is, so an incomplete pool
# set passes and the test step starts against a broken pool. Readiness is
# therefore established positively:
#   * completeness against an expected pool set derived from the CSI DaemonSet's
#     live pods, which is independent of the pool deployments being checked;
#   * per-generation rollout readiness that also requires the previous
#     ReplicaSet to be gone, so an old replica cannot supply readiness;
#   * both computed from a single snapshot per poll, so they cannot disagree;
#   * the same clean result repeated across consecutive polls; and
#   * every read failure blocking the gate, never skipping it.
# Guard: no-op when HPP is genuinely not installed (not all clusters use HPP).
WaitHppCsiHealthy() {
    typeset -r hppNs="openshift-cnv"
    typeset -r hppOperatorDeploy="hostpath-provisioner-operator"
    typeset -r hppCsiDs="hostpath-provisioner-csi"
    typeset -r hppCr="hostpath-provisioner"
    typeset -ri readRetryMaxSec=120
    typeset -ri readRetryDelaySec=10
    typeset state declaredPools poolDeployments snapshotFile baselineFile

    state="$(Hpp__RetryRead "${readRetryMaxSec}" "${readRetryDelaySec}" \
        Hpp__ResourceState deployment "${hppOperatorDeploy}" -n "${hppNs}")" || {
        printf 'ERROR: could not determine whether the HPP operator is installed in %s\n' \
            "${hppNs}" >&2
        exit 1
    }
    if [[ "${state}" == "absent" ]]; then
        : "HPP operator not present in ${hppNs} — skipping WaitHppCsiHealthy"
        return 0
    fi

    : "Restarting HPP operator and CSI DaemonSet to flush stale volume locks"
    oc -n "${hppNs}" rollout restart "deployment/${hppOperatorDeploy}"
    oc -n "${hppNs}" rollout status "deployment/${hppOperatorDeploy}" --timeout=5m
    oc -n "${hppNs}" rollout restart "daemonset/${hppCsiDs}"
    oc -n "${hppNs}" rollout status "daemonset/${hppCsiDs}" --timeout=10m

    state="$(Hpp__RetryRead "${readRetryMaxSec}" "${readRetryDelaySec}" \
        Hpp__ResourceState hostpathprovisioner "${hppCr}")" || {
        printf 'ERROR: could not determine whether HostPathProvisioner/%s exists\n' "${hppCr}" >&2
        exit 1
    }
    if [[ "${state}" == "absent" ]]; then
        : "HostPathProvisioner/${hppCr} not present — no storage pools to wait for"
        return 0
    fi

    declaredPools="$(Hpp__RetryRead "${readRetryMaxSec}" "${readRetryDelaySec}" \
        Hpp__ListDeclaredPvcTemplatePools "${hppCr}")" || {
        Hpp__DumpPoolDiagnostics "${hppNs}" \
            "could not read .spec.storagePools from HostPathProvisioner/${hppCr}"
        printf 'ERROR: unable to read storage pools from HostPathProvisioner/%s\n' "${hppCr}" >&2
        exit 1
    }
    if [[ -z "${declaredPools//[[:space:]]/}" ]]; then
        : "HostPathProvisioner/${hppCr} declares no pvcTemplate storage pools — nothing to wait for"
        return 0
    fi
    : "HPP declares pvcTemplate storage pools: ${declaredPools//$'\n'/ }"

    snapshotFile="$(mktemp)"
    Hpp__RetryCmd "${readRetryMaxSec}" "${readRetryDelaySec}" \
        Hpp__Snapshot "${hppNs}" "${snapshotFile}" || {
        Hpp__DumpPoolDiagnostics "${hppNs}" "could not read ${hppNs} deployments and pods"
        printf 'ERROR: unable to read deployments and pods in %s\n' "${hppNs}" >&2
        exit 1
    }
    poolDeployments="$(Hpp__SnapshotPoolNames "${snapshotFile}")"

    # Baseline generations, taken before the restart so the gate can require
    # each deployment to have moved past them.
    baselineFile="$(mktemp)"
    Hpp__WritePoolGenerations "${snapshotFile}" "${baselineFile}"

    typeset hppPoolDeploy restartFailures=''
    while read -r hppPoolDeploy; do
        [[ -z "${hppPoolDeploy}" ]] && continue
        : "Rollout restarting HPP pool deployment ${hppPoolDeploy}"
        Hpp__RetryCmd "${readRetryMaxSec}" "${readRetryDelaySec}" \
            oc -n "${hppNs}" rollout restart "deployment/${hppPoolDeploy}" \
            || restartFailures+="  ${hppPoolDeploy}"$'\n'
    done <<< "${poolDeployments}"
    # A restart that never reached the API means the remount this step exists to
    # perform did not happen, however healthy the old revision looks.
    if [[ -n "${restartFailures//[[:space:]]/}" ]]; then
        Hpp__DumpPoolDiagnostics "${hppNs}" \
            "could not restart HPP pool deployment(s):"$'\n'"${restartFailures}"
        printf 'ERROR: could not restart HPP pool deployment(s):\n%s' "${restartFailures}" >&2
        exit 1
    fi

    (
        typeset -ri rolloutPhaseMaxSec=300
        typeset -ri waitMaxSec=600
        typeset -ri pollIntervalSec=15
        typeset -ri requiredStablePolls=3

        typeset -i stablePolls=0
        typeset -i rolloutTimeout=0
        typeset blockers notReady incomplete name

        # Per-pool rollout status first: it follows the specific revision the
        # restart created. Failures here are not fatal — the gate below is the
        # authority and owns the diagnostics.
        SECONDS=0
        while read -r name; do
            [[ -z "${name}" ]] && continue
            rolloutTimeout=$(( rolloutPhaseMaxSec - SECONDS ))
            # Stop at the budget rather than granting each remaining deployment
            # a fresh minimum wait, which would let this phase run well past it.
            # The readiness gate below waits on whatever is left anyway.
            if (( rolloutTimeout <= 0 )); then
                : "Rollout phase budget of ${rolloutPhaseMaxSec}s spent — leaving the rest to the readiness gate"
                break
            fi
            : "Waiting for rollout of ${name} (timeout ${rolloutTimeout}s)"
            oc -n "${hppNs}" rollout status "deployment/${name}" --timeout="${rolloutTimeout}s" \
                || : "Rollout of ${name} incomplete — deferring to the readiness gate"
        done <<< "${poolDeployments}"

        SECONDS=0
        while :; do
            blockers=''

            # One snapshot per poll, re-read every poll: the pool set itself
            # changes while HPP creates or recreates pools.
            if ! Hpp__Snapshot "${hppNs}" "${snapshotFile}"; then
                blockers+=$'\n'"  could not read ${hppNs} deployments and pods (retrying)"
            else
                if ! incomplete="$(Hpp__ListCompletenessBlockers \
                        "${snapshotFile}" "${hppCsiDs}" "${declaredPools}")"; then
                    blockers+=$'\n'"  could not evaluate pool completeness (retrying)"
                else
                    while read -r name; do
                        [[ -z "${name}" ]] && continue
                        blockers+=$'\n'"  ${name}"
                    done <<< "${incomplete}"
                fi

                if ! notReady="$(Hpp__ListNotReady "${snapshotFile}" "${baselineFile}")"; then
                    blockers+=$'\n'"  could not evaluate pool readiness (retrying)"
                else
                    while read -r name; do
                        [[ -z "${name}" ]] && continue
                        blockers+=$'\n'"  ${name} (rollout incomplete)"
                    done <<< "${notReady}"
                fi
            fi

            if [[ -z "${blockers}" ]]; then
                stablePolls+=1
                (( stablePolls >= requiredStablePolls )) && break
                : "HPP pools ready on poll ${stablePolls}/${requiredStablePolls}; confirming"
            else
                (( stablePolls > 0 )) && : "HPP pool readiness regressed — restarting the count"
                stablePolls=0
            fi

            if (( SECONDS >= waitMaxSec )); then
                # Reachable with no blockers when the budget runs out before the
                # repeat polls confirm a clean result.
                [[ -n "${blockers}" ]] \
                    || blockers=$'\n'"  ready but not stable for ${requiredStablePolls} consecutive polls"
                Hpp__DumpPoolDiagnostics "${hppNs}" \
                    "HPP storage pools not ready after ${waitMaxSec}s:${blockers}"
                printf 'ERROR: HPP storage pools not ready after %ds:%s\n' \
                    "${waitMaxSec}" "${blockers}" >&2
                exit 1
            fi

            : "Waiting for HPP storage pools (${SECONDS}/${waitMaxSec}s):${blockers}"
            sleep "${pollIntervalSec}"
        done

        : "All declared HPP storage pools are complete and ready: ${declaredPools//$'\n'/ }"
        true
    )
    rm -f "${snapshotFile}" "${baselineFile}"
    true
}

# Wait for HCO to report Available before operating on HCO-managed resources.
# The spoke-upgrade-healthcheck only verifies OCP ClusterOperators and nodes —
# it does not wait for CNV/HCO to re-stabilise after the OCP upgrade.
# Required before Cnv__WaitBootImagesUpToDate (DataImportCrons managed by HCO/CDI)
# and SlowDownHcoWorkloadUpdateForUpgradeTest (patches hyperconverged CR directly).
WaitCnvHcoAvailable() {
    typeset -r ns="openshift-cnv"
    typeset -i waitMaxSec=600  # 10 min — HCO reconciliation after OCP upgrade
    typeset -i pollIntervalSec=15
    (
        typeset cond=''
        SECONDS=0
        : "Waiting for HyperConverged kubevirt-hyperconverged Available (max ${waitMaxSec}s)"
        until [[ "${cond}" == "True" ]]; do
            cond="$(oc -n "${ns}" get hyperconverged kubevirt-hyperconverged \
                -o jsonpath='{range .status.conditions[?(@.type=="Available")]}{.status}{end}' \
                || true)"
            [[ "${cond}" == "True" ]] && break
            (( SECONDS >= waitMaxSec )) && {
                printf 'ERROR: HyperConverged not Available after %ds\n' "${waitMaxSec}" >&2
                oc get hyperconverged kubevirt-hyperconverged -n "${ns}" -o yaml \
                    > "${ARTIFACT_DIR}/hco-not-available.yaml" 2>&1 || true
                exit 1
            }
            : "HyperConverged Available=${cond:-<empty>}; waiting (${SECONDS}/${waitMaxSec}s)"
            sleep "${pollIntervalSec}"
        done
        : "HyperConverged Available=True"
        true
    )
    true
}

# InstallAndVerifyVirtctl: Download virtctl from the HCO CLI route and check that the client runs.
InstallAndVerifyVirtctl() {
    typeset baseURL
    if ! baseURL="$(oc get ingress.config.openshift.io/cluster -o jsonpath='{.spec.domain}' | tr -d '\n\r')"; then
        exit 1
    fi

    typeset dlURL="https://hyperconverged-cluster-cli-download-openshift-cnv.${baseURL}/amd64/linux/virtctl.tar.gz"
    typeset -a _virtFURL=()
    type -t wget 1>/dev/null && _virtFURL=(wget -q --no-check-certificate -O-) || _virtFURL=(curl -kfsSL)
    if ! "${_virtFURL[@]}" "${dlURL}" | tar -xzf - -C "${binFolder}"; then
        exit 1
    fi

    if [[ ! -x "${binFolder}/virtctl" ]]; then
        typeset virtctlPath
        virtctlPath="$(find "${binFolder}" -name virtctl -type f -executable | head -1)"
        if [[ -n "${virtctlPath}" ]]; then
            mv "${virtctlPath}" "${binFolder}/virtctl"
        fi
    fi

    if ! virtctl version --client; then
        exit 1
    fi
    true
}

# Ensure the subscription's pending install plan targets CNV_TARGET_VERSION before the
# pytest suite runs. In the standard one-hop upgrade case (4.20.z → 4.21.0) OLM has
# already created that plan with Manual approval, and this function returns immediately.
# The loop is retained as a safety net for graphs that require an intermediate step;
# any such intermediate plan is approved and waited on before checking for the target.
# If the catalog skips the packagemanifest first z-stream (4.22.0 listed, OLM offers
# 4.22.6), retarget CNV_TARGET_VERSION to the offered CSV and leave that plan pending.
PrepareCnvOlmForUpgradeTest() {
    typeset targetCsv="kubevirt-hyperconverged-operator.v${CNV_TARGET_VERSION:?}"
    typeset -r ns="openshift-cnv"
    typeset -r subApi="subscription.operators.coreos.com/hco-operatorhub"
    typeset -i maxHops=10
    # 10 min — OLM can briefly report ResolutionFailed/ConstraintsNotSatisfiable
    # right after an intermediate CSV installs, while the previous CSV is still
    # being garbage-collected. 180s was observed to be too short to ride out
    # that transient window during N+2 (multi-hop) upgrades.
    typeset -i planPollMax=600
    typeset -i planPollInt=10
    typeset -i csvInstallMax=1800  # 30 min per intermediate CSV install
    typeset -i csvInstallInt=30

    (
        typeset -i hop=0
        typeset subIp='' ipCsv='' ipPhase='' installedCsv=''

        while (( hop < maxHops )); do
            (( ++hop ))
            targetCsv="kubevirt-hyperconverged-operator.v${CNV_TARGET_VERSION}"

            subIp=''
            SECONDS=0
            until [[ -n "${subIp}" ]]; do
                subIp="$(oc get "${subApi}" -n "${ns}" \
                    -o jsonpath='{.status.installplan.name}' || true)"
                [[ -n "${subIp}" ]] && break
                (( SECONDS >= planPollMax )) && break
                sleep "${planPollInt}"
            done

            if [[ -z "${subIp}" ]]; then
                : "Hop ${hop}: no install plan found after ${planPollMax}s; proceeding to target wait"
                break
            fi

            ipCsv="$(oc get "installplan/${subIp}" -n "${ns}" \
                -o jsonpath='{.spec.clusterServiceVersionNames[0]}' || true)"

            if [[ -n "${ipCsv}" ]] && IsCnvOfferedTargetPlan "${ipCsv}"; then
                targetCsv="kubevirt-hyperconverged-operator.v${CNV_TARGET_VERSION}"
                : "Hop ${hop}: install plan ${subIp} already targets ${targetCsv}"
                break
            fi

            ipPhase="$(oc get "installplan/${subIp}" -n "${ns}" \
                -o jsonpath='{.status.phase}' || true)"
            installedCsv="$(oc get "${subApi}" -n "${ns}" \
                -o jsonpath='{.status.installedCSV}' || true)"

            if [[ "${ipPhase}" == "Complete" && -n "${ipCsv}" && "${installedCsv}" == "${ipCsv}" ]]; then
                : "Hop ${hop}: plan ${subIp} already Complete (${ipCsv}); waiting for next OLM plan"
                WaitForNewInstallPlan "${subApi}" "${ns}" "${subIp}" "${ipCsv}" \
                    "${planPollMax}" "${planPollInt}"
                continue
            fi

            : "Hop ${hop}: approving intermediate plan ${subIp} (${ipCsv}) phase=${ipPhase}"

            if [[ "${ipPhase}" == "RequiresApproval" ]]; then
                oc patch "installplan/${subIp}" -n "${ns}" --type merge \
                    -p '{"spec":{"approved":true}}'
            fi

            installedCsv=''
            SECONDS=0
            until [[ "${installedCsv}" == "${ipCsv}" ]]; do
                installedCsv="$(oc get "${subApi}" -n "${ns}" \
                    -o jsonpath='{.status.installedCSV}' || true)"
                [[ "${installedCsv}" == "${ipCsv}" ]] && break
                (( SECONDS >= csvInstallMax )) && {
                    oc get subscription.operators.coreos.com,installplan,csv -n "${ns}" -o yaml \
                        > "${ARTIFACT_DIR}/cnv-intermediate-install-wait-failure.yaml" || true
                    : "Timed out waiting for intermediate CSV ${ipCsv} to install (${SECONDS}s)"
                    exit 1
                }
                : "Hop ${hop}: waiting for ${ipCsv} to install (${SECONDS}/${csvInstallMax}s)"
                sleep "${csvInstallInt}"
            done
            : "Hop ${hop}: ${ipCsv} installed; waiting for OLM to resolve next plan"
            WaitForNewInstallPlan "${subApi}" "${ns}" "${subIp}" "${ipCsv}" \
                "${planPollMax}" "${planPollInt}"
        done

        typeset -i targetWaitMax=600
        SECONDS=0
        subIp=''
        ipCsv=''
        targetCsv="kubevirt-hyperconverged-operator.v${CNV_TARGET_VERSION}"
        until [[ -n "${ipCsv}" ]] && IsCnvOfferedTargetPlan "${ipCsv}"; do
            subIp="$(oc get "${subApi}" -n "${ns}" \
                -o jsonpath='{.status.installplan.name}' || true)"
            ipCsv=''
            if [[ -n "${subIp}" ]]; then
                ipCsv="$(oc get "installplan/${subIp}" -n "${ns}" \
                    -o jsonpath='{.spec.clusterServiceVersionNames[0]}' || true)"
            fi
            if [[ -n "${ipCsv}" ]] && IsCnvOfferedTargetPlan "${ipCsv}"; then
                targetCsv="kubevirt-hyperconverged-operator.v${CNV_TARGET_VERSION}"
                break
            fi
            (( SECONDS >= targetWaitMax )) && {
                oc get subscription.operators.coreos.com,installplan,csv -n "${ns}" -o yaml \
                    > "${ARTIFACT_DIR}/cnv-upgrade-installplan-wait-failure.yaml" || true
                : "Timed out waiting for ${targetCsv} install plan (current=${subIp}/${ipCsv})"
                exit 1
            }
            : "Waiting for ${targetCsv} install plan (${SECONDS}/${targetWaitMax}s, current=${subIp}/${ipCsv})"
            sleep 10
        done

        oc get subscription.operators.coreos.com,installplan,csv -n openshift-cnv -o wide \
            > "${ARTIFACT_DIR}/cnv-pre-upgrade-olm-state.txt" || true
        : "CNV OLM ready: hco-operatorhub points to ${targetCsv} plan ${subIp}"
        true
    )
    CNV_TARGET_VERSION="$(< "${SHARED_DIR}/cnv-target-version")"
    export CNV_TARGET_VERSION
    true
}

# Slow down the HCO workload update controller before the CNV upgrade so that
# VMIs created by the pre-upgrade observability test
# (test_metric_kubevirt_vmi_number_of_outdated_before_upgrade) remain outdated
# long enough for the post-upgrade metric checks to pass.
#
# Two-part problem this solves:
#  1. Default behaviour (~1m interval): the workload updater migrates the VMI
#     within ~30 min of the upgrade, clearing the outdatedLauncherImage label
#     and zeroing the Prometheus metric before tests 16-17 run.
#  2. workloadUpdateMethods: [] (previously tried): the workload updater still
#     labels the VMI (test_outdated_vmis_count passes) but does NOT publish the
#     kubevirt_vmi_number_of_outdated Prometheus metric — that metric is only
#     exported when at least one active workload update method is configured.
#
# Solution: keep LiveMigrate as the update method (so the metric IS published)
# but set batchEvictionInterval to 12 h so the first migration batch starts
# well after the test suite has finished.
SlowDownHcoWorkloadUpdateForUpgradeTest() {
    Retry 25 5 oc patch hco kubevirt-hyperconverged -n openshift-cnv \
        --type=merge \
        -p '{"spec":{"workloadUpdateStrategy":{"workloadUpdateMethods":["LiveMigrate"],"batchEvictionInterval":"12h0m0s","batchEvictionSize":1}}}'
    true
}

# shellcheck disable=SC2329
# EXIT trap. Saves the step status before any oc call: a successful diagnostic
# write must not turn a failed prep into a green step. Runs for every non-zero
# exit, including storage, HCO, OLM, virtctl, missing boot-image crons, and a
# VirtualMachine that never becomes ready.
# TERM, INT, and QUIT pass 143. An EXIT-only trap can see $? == 0 when the
# signal arrives during a foreground child, which would skip this collection
# on a step timeout. The traps are cleared on entry so exit does not collect
# twice. CNV_DIAG_DEADLINE is 240s, inside the 5m grace period.
#
# CNV must-gather is out of scope here. RunMustGather in the upgrade-tests step
# already runs when that step fails before pytest. A boot-image timeout stops in
# this step, and the filtered cron, PVC, DataVolume, and pod artifacts are the
# record of that failure. oc adm must-gather --vms_details also writes full
# VirtualMachine manifests, including cloud-init userData, into the public
# artifact directory, and it needs a gather image this step does not pin.
Cnv__OnPrepExit() {
    typeset -i rc="${1:-$?}"
    typeset ns
    typeset requestTimeout=""
    # One collection pass. exit below is final.
    trap - TERM INT QUIT EXIT
    if (( rc == 0 )); then
        exit 0
    fi
    # Whole-trap budget inside the 5m grace. Later oc calls shrink to the
    # seconds still left, capped at 60s.
    CNV_DIAG_DEADLINE=$(( $(date +%s) + 240 ))
    if ! requestTimeout="$(Cnv__DiagRequestTimeout)"; then
        : "CNV diagnostic budget exhausted; skipping ODF collection"
    else
        oc get storagecluster,cephcluster -n openshift-storage --request-timeout="${requestTimeout}" -o yaml \
            > "${ARTIFACT_DIR}/odf-state-on-failure.yaml" \
            2>>"${ARTIFACT_DIR}/odf-state-on-failure.oc-err.txt" || true
    fi
    # Boot-image, CNV, and ODF namespaces. A cluster-wide list is not required
    # to see the PVCs this step waits on.
    {
        for ns in openshift-virtualization-os-images openshift-cnv openshift-storage; do
            if requestTimeout="$(Cnv__DiagRequestTimeout)"; then
                oc get pvc -n "${ns}" --request-timeout="${requestTimeout}" -o wide || true
            else
                : "CNV diagnostic budget exhausted; skipping PVCs in ${ns}"
            fi
        done
    } > "${ARTIFACT_DIR}/pvcs-on-failure.txt" \
        2>>"${ARTIFACT_DIR}/pvcs-on-failure.oc-err.txt" || true
    if ! requestTimeout="$(Cnv__DiagRequestTimeout)"; then
        : "CNV diagnostic budget exhausted; skipping OLM collection"
    else
        oc get subscription.operators.coreos.com,installplan,csv -n openshift-cnv --request-timeout="${requestTimeout}" -o yaml \
            > "${ARTIFACT_DIR}/cnv-olm-state-on-failure.yaml" \
            2>>"${ARTIFACT_DIR}/cnv-olm-state-on-failure.oc-err.txt" || true
    fi
    # Boot-import failures already ran this via Cnv__DumpBootImportCronFailureDiagnostics.
    if (( !_cnvDiagCollected )); then
        Cnv__DumpCnvOnFailureDiagnostics
    fi
    exit "${rc}"
}

# ── main ──────────────────────────────────────────────────────────────────────

typeset binFolder
binFolder="$(mktemp -d /tmp/bin.XXXX)"
export PATH="${binFolder}:${PATH}"

[ -f "${SHARED_DIR}/managed-cluster-kubeconfig" ]
export KUBECONFIG="${SHARED_DIR}/managed-cluster-kubeconfig"

trap 'Cnv__OnPrepExit' EXIT
trap 'Cnv__OnPrepExit 143' TERM INT QUIT

if [[ -n "${CNV_TARGET_MAJOR_MINOR}" ]]; then
    typeset resolvedCnvVersion
    resolvedCnvVersion="$(ResolveCnvFirstVersion "${CNV_TARGET_MAJOR_MINOR}" "${CNV_CHANNEL}")"
    [[ -n "${resolvedCnvVersion}" ]]
    WriteCnvTargetVersion "${resolvedCnvVersion}"
    : "Resolved CNV ${CNV_TARGET_MAJOR_MINOR}.x -> ${CNV_TARGET_VERSION} (first z-stream) from packagemanifest/${CNV_CHANNEL}"
fi

if [[ ! -f "${SHARED_DIR}/cnv-target-version" ]]; then
    WriteCnvTargetVersion "${CNV_TARGET_VERSION}"
fi

oc whoami --show-console
oc get "subscription.operators.coreos.com/hco-operatorhub" -n openshift-cnv

: "CNV upgrade prep on spoke: target ${CNV_TARGET_VERSION} via ${CNV_CHANNEL}"

oc get sc
SetDefaultStorageClassForCnv "${CNV_TARGET_STORAGE_CLASS}"
ConfigureOdfVolumeSnapshotClass
EnsureCdiStorageProfileRwx "${CNV_TARGET_STORAGE_CLASS}"
oc get sc

WaitOdfStorageClusterHealthy
WaitOdfCsiHealthy
WaitHppCsiHealthy
WaitCnvHcoAvailable

printf '%s\n' 'wait_only' > "${ARTIFACT_DIR}/cnv-boot-image-prep-mode.txt"
Cnv__WaitBootImagesUpToDate
Cnv__WaitNamespacePvcsIdle openshift-virtualization-os-images "${CNV_DV_NAMESPACE_PVC_WAIT_TIMEOUT}"

InstallAndVerifyVirtctl

PrepareCnvOlmForUpgradeTest
SlowDownHcoWorkloadUpdateForUpgradeTest

true
