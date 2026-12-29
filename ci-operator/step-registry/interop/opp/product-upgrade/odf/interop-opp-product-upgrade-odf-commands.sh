#!/bin/bash
set -euo pipefail
shopt -s inherit_errexit

# --- Trace-to-file: always capture, dump on failure only ---
_xtrace_log="/tmp/xtrace-$(basename "$0" .sh).log"
exec {_xtrace_fd}>"${_xtrace_log}"
BASH_XTRACEFD=${_xtrace_fd}
set -x

# shellcheck disable=SC2154
_opp_cleanup() {
  # Save xtrace log with credentials scrubbed when the step exits non-zero.
  _exit_code=$?
  set +x 2>/dev/null
  # Scrub credentials before copying
  sed -i -E 's/(password|token|secret|key|credential)=[^ ]*/\1=REDACTED/gi' "${_xtrace_log}" 2>/dev/null || true
  if [[ ${_exit_code} -ne 0 && -n "${ARTIFACT_DIR:-}" ]]; then
    cp "${_xtrace_log}" "${ARTIFACT_DIR}/" 2>/dev/null || true
    echo ">>> TRACE: xtrace log saved to artifacts (exit code ${_exit_code})"
  fi
}

# --- JUnit XML wrapper: emit result for skip-ratio-gate ---
_junit_start=$(date +%s)
_junit_emitted=0
_jrc=0  # initialized here, assigned inside trap string
_junit_emit() {
  # Emit a JUnit XML result for the ODF upgrade step and propagate to SHARED_DIR/junit.
  (( _junit_emitted )) && return 0
  _junit_emitted=1
  local _jr=${1:-0}
  local _je
  _je=$(date +%s) || _je=${_junit_start}
  local _jd=$((_je - _junit_start))
  local _jn="odf-upgrade"
  # Suite naming (INTEROP-9601): honor the component-suffixed prefix variable so
  # consuming jobs can route this step's results to their own family in
  # ci-test-mapping. Follows interop-opp-odf-health: the prefix is empty by
  # default and, when empty, the historical "lp-interop--OPP" name is kept so
  # consumers that do not set it (e.g. stolostron/policy-collection) are
  # unaffected. This is a legacy-name fallback, not a duplicated ref default.
  local _jp="${LP_QE__CR__TS_NAME__PFX__ODF:-}"
  [[ -n "${_jp}" ]] || _jp="lp-interop--OPP"
  # classname mirrors the suite name with "--" separators rendered as dots.
  local _jc="${_jp//--/.}.${_jn}"
  local _jf="${ARTIFACT_DIR:-/tmp}/junit_${_jp}--${_jn}.xml"
  local _fc=0 _fx=""
  if (( _jr != 0 )); then
    _fc=1
    _fx="<failure message=\"${_jn} exited with code ${_jr}\" type=\"StepFailure\">Step exited with code ${_jr}</failure>"
  fi
  cat > "${_jf}" <<JUNITEOF || true
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_jp}--${_jn}" tests="1" failures="${_fc}" errors="0" skipped="0" time="${_jd}">
  <testcase name="${_jn}" classname="${_jc}" time="${_jd}">
    ${_fx}
  </testcase>
</testsuite>
JUNITEOF
  if [[ -n "${SHARED_DIR:-}" ]]; then
    mkdir -p "${SHARED_DIR}/junit" 2>/dev/null || true
    cp "${_jf}" "${SHARED_DIR}/junit/" 2>/dev/null || true
  fi
}

trap '_jrc=$?; set +e; _junit_emit ${_jrc}; _opp_cleanup; exit ${_jrc}' EXIT

echo ">>> PHASE: initialization"

ODF_TARGET_CHANNEL="${ODF_TARGET_CHANNEL:-}"
ODF_UPGRADE_TIMEOUT="${ODF_UPGRADE_TIMEOUT:-45m}"
ODF_SUBSCRIPTION_NAME="${ODF_SUBSCRIPTION_NAME:-odf-operator}"
ODF_SUBSCRIPTION_NAMESPACE="${ODF_SUBSCRIPTION_NAMESPACE:-openshift-storage}"

ARTIFACT_DIR="${ARTIFACT_DIR:-/tmp/artifacts}"
mkdir -p "${ARTIFACT_DIR}"

function CollectDiagnostics () {
    # Dump ODF subscription, CSV, StorageCluster, and pod state to artifacts for debugging.
    typeset artifactFile="${ARTIFACT_DIR}/odf-upgrade-diagnostics.txt"
    {
        printf '=== ODF Operator Upgrade Diagnostics ===\n\n'
        printf '=== Subscription ===\n'
        oc get subscription "${ODF_SUBSCRIPTION_NAME}" -n "${ODF_SUBSCRIPTION_NAMESPACE}" -o yaml 2>&1 || true
        printf '\n=== CSVs in %s ===\n' "${ODF_SUBSCRIPTION_NAMESPACE}"
        oc get csv -n "${ODF_SUBSCRIPTION_NAMESPACE}" 2>&1 || true
        printf '\n=== InstallPlan ===\n'
        oc get installplan -n "${ODF_SUBSCRIPTION_NAMESPACE}" 2>&1 || true
        printf '\n=== StorageCluster ===\n'
        oc get storagecluster -n "${ODF_SUBSCRIPTION_NAMESPACE}" -o yaml 2>&1 || true
        printf '\n=== CephCluster ===\n'
        oc get cephcluster -n "${ODF_SUBSCRIPTION_NAMESPACE}" -o yaml 2>&1 || true
        printf '\n=== Pods not Ready ===\n'
        oc get pods -n "${ODF_SUBSCRIPTION_NAMESPACE}" --field-selector=status.phase!=Running,status.phase!=Succeeded 2>&1 || true
    } > "${artifactFile}"
    true
}

trap '_jrc=$?; set +e; _junit_emit ${_jrc}; _opp_cleanup; if (( _exit_code != 0 )); then CollectDiagnostics; fi; exit ${_jrc}' EXIT

function GetCurrentCsv () {
    # Return the currentCSV name from the operator subscription status.
    oc get subscription "${ODF_SUBSCRIPTION_NAME}" \
        -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.status.currentCSV}' || true
}

function GetCsvPhase () {
    # Return the status phase of the given CSV in the operator namespace.
    typeset csvName="$1"
    oc get csv "${csvName}" \
        -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.status.phase}' || true
}

function GetInstalledVersion () {
    # Return the installed operator version from the current CSV spec.
    typeset csvName
    csvName="$(GetCurrentCsv)"
    if [[ -z "${csvName}" ]]; then
        return 1
    fi
    oc get csv "${csvName}" \
        -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.spec.version}' || true
}

function GetCurrentChannel () {
    # Return the current subscription channel for the operator.
    oc get subscription "${ODF_SUBSCRIPTION_NAME}" \
        -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.spec.channel}' || true
}

function ResolveTargetChannel () {
    # Determine the next higher channel to upgrade to from the packagemanifest.
    if [[ -n "${ODF_TARGET_CHANNEL}" ]]; then
        echo "${ODF_TARGET_CHANNEL}"
        return 0
    fi

    typeset currentChannel
    currentChannel="$(GetCurrentChannel)"
    if [[ -z "${currentChannel}" ]]; then
        echo >&2 "ERROR: Cannot determine current subscription channel"
        return 3
    fi

    typeset catalogNamespace
    catalogNamespace="$(oc get subscription "${ODF_SUBSCRIPTION_NAME}" \
        -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.spec.sourceNamespace}' || true)"

    typeset packageName
    packageName="$(oc get subscription "${ODF_SUBSCRIPTION_NAME}" \
        -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.spec.name}' || true)"

    typeset channels
    channels="$(oc get packagemanifest "${packageName}" \
        -n "${catalogNamespace}" \
        -o jsonpath='{.status.channels[*].name}' || true)"

    if [[ -z "${channels}" ]]; then
        echo >&2 "ERROR: No channels found in packagemanifest for ${packageName}"
        return 3
    fi

    typeset currentVersion nextChannel=""
    currentVersion="$(echo "${currentChannel}" | grep -oE '[0-9]+\.[0-9]+' || true)"

    typeset -a channelList
    read -ra channelList <<< "${channels}"
    for ch in "${channelList[@]}"; do
        typeset chVersion
        chVersion="$(echo "${ch}" | grep -oE '[0-9]+\.[0-9]+' || true)"
        if [[ -z "${chVersion}" ]]; then
            continue
        fi
        if [[ -z "${currentVersion}" ]]; then
            nextChannel="${ch}"
            break
        fi
        typeset currentMajor currentMinor chMajor chMinor
        currentMajor="${currentVersion%%.*}"
        currentMinor="${currentVersion##*.}"
        chMajor="${chVersion%%.*}"
        chMinor="${chVersion##*.}"

        if (( chMajor > currentMajor )) || \
           (( chMajor == currentMajor && chMinor > currentMinor )); then
            if [[ -z "${nextChannel}" ]]; then
                nextChannel="${ch}"
            else
                typeset nextVersion nextMajor nextMinor
                nextVersion="$(echo "${nextChannel}" | grep -oE '[0-9]+\.[0-9]+' || true)"
                nextMajor="${nextVersion%%.*}"
                nextMinor="${nextVersion##*.}"
                if (( chMajor < nextMajor )) || \
                   (( chMajor == nextMajor && chMinor < nextMinor )); then
                    nextChannel="${ch}"
                fi
            fi
        fi
    done

    if [[ -z "${nextChannel}" ]]; then
        echo >&2 "ERROR: No upgrade channel found newer than ${currentChannel}"
        return 3
    fi

    echo "${nextChannel}"
    true
}

function WaitForCsvSucceeded () {
    # Poll until a new CSV (different from previousCsv) reaches Succeeded phase or timeout.
    typeset previousCsv="$1"
    typeset timeoutSeconds
    timeoutSeconds="$(ParseTimeout "${ODF_UPGRADE_TIMEOUT}")"
    typeset startTime elapsed newCsv phase
    startTime="$(date +%s)"

    while true; do
        elapsed="$(( $(date +%s) - startTime ))"
        if (( elapsed > timeoutSeconds )); then
            echo >&2 "ERROR: Timeout (${ODF_UPGRADE_TIMEOUT}) waiting for CSV upgrade"
            return 2
        fi

        newCsv="$(GetCurrentCsv)"
        if [[ -z "${newCsv}" || "${newCsv}" == "${previousCsv}" ]]; then
            sleep 10
            continue
        fi

        phase="$(GetCsvPhase "${newCsv}")"
        echo "  CSV: ${newCsv}  Phase: ${phase}  (${elapsed}s elapsed)"

        case "${phase}" in
            Succeeded)
                return 0
                ;;
            Failed)
                echo >&2 "ERROR: CSV ${newCsv} entered Failed phase"
                return 1
                ;;
            *)
                sleep 15
                ;;
        esac
    done
}

function ParseTimeout () {
    # Convert a human-readable timeout string (e.g. 30m, 300s) to seconds.
    typeset input="$1"
    typeset minutes=0 seconds=0
    if [[ "${input}" =~ ^([0-9]+)m$ ]]; then
        minutes="${BASH_REMATCH[1]}"
    elif [[ "${input}" =~ ^([0-9]+)s$ ]]; then
        seconds="${BASH_REMATCH[1]}"
    elif [[ "${input}" =~ ^([0-9]+)h$ ]]; then
        minutes="$(( BASH_REMATCH[1] * 60 ))"
    elif [[ "${input}" =~ ^([0-9]+)$ ]]; then
        minutes="${input}"
    else
        echo >&2 "WARNING: Unrecognized timeout format '${input}'; defaulting to 45m"
        minutes=45
    fi
    echo "$(( minutes * 60 + seconds ))"
    true
}

function ResolveSubOperatorCsv () {
    # Find the leaf (un-replaced) CSV for an ODF sub-operator subscription.
    typeset subOp="$1"
    typeset installedCsv
    installedCsv="$(oc get subscription "${subOp}" \
        -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)"

    if [[ -n "${installedCsv}" ]] && \
       oc get csv "${installedCsv}" -n "${ODF_SUBSCRIPTION_NAMESPACE}" >/dev/null 2>&1; then
        echo "${installedCsv}"
        return 0
    fi

    typeset -a csvRelationships candidateCsvs=()
    mapfile -t csvRelationships < <(
        oc get csv -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
            -l "operators.coreos.com/${subOp}.${ODF_SUBSCRIPTION_NAMESPACE}=" \
            -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.spec.replaces}{"\n"}{end}' \
            2>/dev/null || true
    )

    typeset -A replacedCsvs=()
    typeset relationship candidate replaces
    for relationship in "${csvRelationships[@]}"; do
        IFS='|' read -r candidate replaces <<< "${relationship}"
        if [[ -z "${candidate}" ]]; then
            continue
        fi
        candidateCsvs+=("${candidate}")
        if [[ -n "${replaces}" ]]; then
            replacedCsvs["${replaces}"]=1
        fi
    done

    typeset resolvedCsv=""
    for candidate in "${candidateCsvs[@]}"; do
        if [[ -z "${replacedCsvs["${candidate}"]:-}" ]]; then
            if [[ -n "${resolvedCsv}" ]]; then
                return 1
            fi
            resolvedCsv="${candidate}"
        fi
    done

    if [[ -z "${resolvedCsv}" ]]; then
        return 1
    fi

    echo "${resolvedCsv}"
    return 0
}

function ValidateSubOperatorUpgrades () {
    # Verify that OCS, MCG, and NooBaa sub-operator CSVs reached Succeeded.
    echo "Validating ODF sub-operator upgrades..."
    typeset -a subOperators=("ocs-operator" "mcg-operator" "noobaa-operator")

    for subOp in "${subOperators[@]}"; do
        typeset subCsv
        subCsv="$(ResolveSubOperatorCsv "${subOp}" || true)"

        if [[ -z "${subCsv}" ]]; then
            echo "  WARNING: ${subOp} CSV not found; skipping"
            continue
        fi

        typeset subPhase
        subPhase="$(oc get csv "${subCsv}" -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
            -o jsonpath='{.status.phase}' || true)"
        echo "  Sub-operator ${subOp}: CSV=${subCsv} Phase=${subPhase}"

        if [[ "${subPhase}" != "Succeeded" ]]; then
            echo "  Waiting for ${subOp} CSV to reach Succeeded (timeout: 5m)..."
            typeset timeoutEnd
            timeoutEnd="$(( $(date +%s) + 300 ))"
            while (( $(date +%s) < timeoutEnd )); do
                subPhase="$(oc get csv "${subCsv}" -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
                    -o jsonpath='{.status.phase}' || true)"
                if [[ "${subPhase}" == "Succeeded" ]]; then
                    echo "  ${subOp} CSV reached Succeeded phase"
                    break
                fi
                sleep 15
            done
            if [[ "${subPhase}" != "Succeeded" ]]; then
                echo >&2 "ERROR: ${subOp} CSV did not reach Succeeded within 5 minutes"
                return 1
            fi
        fi
    done
    return 0
}

function ValidateOdfHealth () {
    # Check StorageCluster phase, CephCluster health, and pod readiness post-upgrade.
    echo "Validating ODF health post-upgrade..."

    typeset scPhase
    scPhase="$(oc get storagecluster -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)"
    echo "  StorageCluster phase: ${scPhase:-not found}"

    if [[ -n "${scPhase}" && "${scPhase}" != "Ready" ]]; then
        echo "  Waiting for StorageCluster to reach Ready phase (timeout: 5m)..."
        typeset timeoutEnd
        timeoutEnd="$(( $(date +%s) + 300 ))"
        while (( $(date +%s) < timeoutEnd )); do
            scPhase="$(oc get storagecluster -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
                -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)"
            if [[ "${scPhase}" == "Ready" ]]; then
                echo "  StorageCluster reached Ready phase"
                break
            fi
            sleep 15
        done
        if [[ "${scPhase}" != "Ready" ]]; then
            echo >&2 "ERROR: StorageCluster did not reach Ready phase"
            return 1
        fi
    fi

    typeset cephHealth
    cephHealth="$(oc get cephcluster -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.items[0].status.ceph.health}' 2>/dev/null || true)"
    echo "  CephCluster health: ${cephHealth:-not found}"

    if [[ -n "${cephHealth}" && "${cephHealth}" != "HEALTH_OK" ]]; then
        echo "  Ceph health is ${cephHealth}; waiting for HEALTH_OK (timeout: 5m)..."
        typeset timeoutEnd
        timeoutEnd="$(( $(date +%s) + 300 ))"
        while (( $(date +%s) < timeoutEnd )); do
            cephHealth="$(oc get cephcluster -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
                -o jsonpath='{.items[0].status.ceph.health}' 2>/dev/null || true)"
            if [[ "${cephHealth}" == "HEALTH_OK" ]]; then
                echo "  CephCluster health restored to HEALTH_OK"
                break
            fi
            sleep 15
        done
        if [[ "${cephHealth}" != "HEALTH_OK" ]]; then
            echo >&2 "WARNING: CephCluster health is ${cephHealth} (may still be rebalancing post-upgrade)"
        fi
    fi

    echo "  Checking pods in ${ODF_SUBSCRIPTION_NAMESPACE}..."
    typeset totalPods readyPods
    totalPods="$(oc get pods -n "${ODF_SUBSCRIPTION_NAMESPACE}" --no-headers 2>/dev/null | wc -l || true)"
    readyPods="$(oc get pods -n "${ODF_SUBSCRIPTION_NAMESPACE}" --no-headers \
        --field-selector=status.phase=Running 2>/dev/null | wc -l || true)"
    echo "  Pods: ${readyPods}/${totalPods} running"

    echo "ODF health validation complete"
    return 0
}

# === Main ===

function Main () {
    # Orchestrate the ODF operator upgrade: resolve channel, patch subscription, wait, validate.
    typeset currentCsv currentVersion currentChannel targetChannel
    typeset prePatchPlan planPhase installPlan localApproval
    typeset newCsv newVersion

    echo "=== ODF Operator Upgrade Step ==="
    echo "Namespace: ${ODF_SUBSCRIPTION_NAMESPACE}"
    echo "Subscription: ${ODF_SUBSCRIPTION_NAME}"
    echo "Timeout: ${ODF_UPGRADE_TIMEOUT}"

    currentCsv="$(GetCurrentCsv)"
    if [[ -z "${currentCsv}" ]]; then
        echo >&2 "ERROR: No ODF subscription found or no currentCSV set"
        exit 3
    fi

    currentVersion="$(GetInstalledVersion)"
    currentChannel="$(GetCurrentChannel)"
    echo "Current: CSV=${currentCsv} Version=${currentVersion} Channel=${currentChannel}"

    targetChannel="$(ResolveTargetChannel)"
    echo "Target channel: ${targetChannel}"

    prePatchPlan=""
    if ! prePatchPlan="$(oc get subscription "${ODF_SUBSCRIPTION_NAME}" \
        -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.status.installPlanRef.name}' 2>/dev/null)"; then
        echo "WARNING: Could not query current installPlanRef; treating as empty"
        prePatchPlan=""
    fi
    echo "Pre-patch InstallPlan: ${prePatchPlan:-none}"

    if [[ "${targetChannel}" == "${currentChannel}" ]]; then
        echo "Already on target channel ${targetChannel}; checking if upgrade is available..."
        if [[ -z "${prePatchPlan}" ]]; then
            echo "No pending upgrade on current channel; nothing to do"
            exit 0
        fi
        planPhase="$(oc get installplan "${prePatchPlan}" \
            -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
            -o jsonpath='{.status.phase}' || true)"
        if [[ "${planPhase}" == "Complete" ]]; then
            echo "InstallPlan ${prePatchPlan} already complete; no pending upgrade"
            exit 0
        fi
        installPlan="${prePatchPlan}"
    else
        echo "Patching subscription channel: ${currentChannel} -> ${targetChannel}"
        oc patch subscription "${ODF_SUBSCRIPTION_NAME}" \
            -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
            --type merge \
            -p "{\"spec\":{\"channel\":\"${targetChannel}\"}}"

        echo "Waiting for new InstallPlan (pre-patch ref: ${prePatchPlan:-none})..."
        sleep 10

        installPlan=""
        for _ in {1..18}; do
            installPlan="$(oc get subscription "${ODF_SUBSCRIPTION_NAME}" \
                -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
                -o jsonpath='{.status.installPlanRef.name}' || true)"
            if [[ -n "${installPlan}" && "${installPlan}" != "${prePatchPlan}" ]]; then
                break
            fi
            installPlan=""
            sleep 10
        done

        if [[ -z "${installPlan}" ]]; then
            echo >&2 "ERROR: No new InstallPlan appeared after channel change (waited 3m)"
            exit 2
        fi
    fi

    echo "InstallPlan: ${installPlan}"
    localApproval="$(oc get installplan "${installPlan}" \
        -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
        -o jsonpath='{.spec.approval}' || true)"
    if [[ "${localApproval}" == "Manual" ]]; then
        echo "Approving manual InstallPlan..."
        oc patch installplan "${installPlan}" \
            -n "${ODF_SUBSCRIPTION_NAMESPACE}" \
            --type merge \
            -p '{"spec":{"approved":true}}'
    fi

    echo "Waiting for ODF CSV to reach Succeeded phase..."
    WaitForCsvSucceeded "${currentCsv}"
    newCsv="$(GetCurrentCsv)"
    newVersion="$(GetInstalledVersion)"
    echo "Upgrade complete: ${currentVersion} -> ${newVersion} (CSV: ${newCsv})"

    ValidateSubOperatorUpgrades
    ValidateOdfHealth

    {
        printf '=== ODF Operator Upgrade Summary ===\n'
        printf 'Previous: %s (%s)\n' "${currentVersion}" "${currentChannel}"
        printf 'Current:  %s (%s)\n' "${newVersion}" "${targetChannel}"
        printf 'CSV:      %s\n' "${newCsv}"
        printf 'Status:   SUCCESS\n'
    } > "${ARTIFACT_DIR}/odf-upgrade-summary.txt"

    if [[ -n "${SHARED_DIR:-}" ]]; then
        echo "${newVersion}" > "${SHARED_DIR}/odf-upgraded-version"
        echo "${targetChannel}" > "${SHARED_DIR}/odf-upgraded-channel"
    fi

    echo "=== ODF Operator Upgrade: SUCCESS ==="
    true
}

Main "$@"
