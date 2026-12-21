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
  _exit_code=${1:-$?}
  set +x 2>/dev/null
  # Scrub credentials before copying
  sed -i -E \
    -e 's/(password|token|secret|key|credential)=[^ ]*/\1=REDACTED/gi' \
    -e 's/Bearer [A-Za-z0-9._~+\/=-]+/Bearer [REDACTED]/g' \
    -e 's/password=[^ &]+/password=[REDACTED]/g' \
    -e 's/token=[^ &]+/token=[REDACTED]/g' \
    -e 's|://[^:@/]*:[^:@/]*@|://[REDACTED]:[REDACTED]@|g' \
    "${_xtrace_log}" 2>/dev/null || true
  if [[ ${_exit_code} -ne 0 && -n "${ARTIFACT_DIR:-}" ]]; then
    cp "${_xtrace_log}" "${ARTIFACT_DIR}/" 2>/dev/null || true
    echo ">>> TRACE: xtrace log saved to artifacts (exit code ${_exit_code})"
  fi
}
_jrc=0
trap '_jrc=$?; set +e; _opp_cleanup ${_jrc}' EXIT

echo ">>> PHASE: initialization"

OPP_OPERATORS="${OPP_OPERATORS:-advanced-cluster-management,rhacs-operator,odf-operator,quay-operator}"

export HOME="${HOME:-/tmp/home}"
export XDG_RUNTIME_DIR="${HOME}/run"
export REGISTRY_AUTH_PREFERENCE=podman
mkdir -p "${XDG_RUNTIME_DIR}"

if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
    set +x
    source "${SHARED_DIR}/proxy-conf.sh"
    set -x
fi

REPORT_DIR="${ARTIFACT_DIR}/preflight"
REPORT_FILE="${REPORT_DIR}/preflight-report.json"
mkdir -p "${REPORT_DIR}"

typeset -i CHECKS_FAILED=0
typeset -i EXIT_CODE=0

# shellcheck disable=SC2317
function DebugOnExit () {
    if (( EXIT_CODE != 0 )); then
        : "### DEBUG: Pre-flight failure diagnostics ###"
        : "# ClusterVersion"
        oc get clusterversion 2>/dev/null || : "unavailable"
        : "# ClusterOperators"
        oc get co 2>/dev/null || : "unavailable"
        : "# MachineConfigPools"
        oc get machineconfigpools 2>/dev/null || : "unavailable"
        : "# Nodes"
        oc get nodes 2>/dev/null || : "unavailable"
        : "# OPP Operator CSVs"
        oc get csv -A 2>/dev/null || : "unavailable"
        if [[ -f "${REPORT_FILE}" ]]; then
            : "# Pre-flight report:"
            cat "${REPORT_FILE}"
        fi
    fi
    true
}

trap '_jrc=$?; set +e; _opp_cleanup ${_jrc}; EXIT_CODE=${_jrc}; DebugOnExit' EXIT
trap 'exit 143' TERM

# ──────────────────────────────────────────────────────────────────────
#  Known removed / deprecated APIs per OCP minor version.
#  Each entry lists the API group/version and the resource kind that
#  was removed IN that minor version (i.e. no longer available).
#  Source: Kubernetes deprecation guide + OCP release notes.
# ──────────────────────────────────────────────────────────────────────
typeset -A REMOVED_APIS
REMOVED_APIS["12"]="batch/v1beta1/CronJob policy/v1beta1/PodDisruptionBudget policy/v1beta1/PodSecurityPolicy discovery.k8s.io/v1beta1/EndpointSlice events.k8s.io/v1beta1/Event autoscaling/v2beta1/HorizontalPodAutoscaler"
REMOVED_APIS["14"]="storage.k8s.io/v1beta1/CSIStorageCapacity"
REMOVED_APIS["17"]="flowcontrol.apiserver.k8s.io/v1beta2/FlowSchema flowcontrol.apiserver.k8s.io/v1beta2/PriorityLevelConfiguration"
REMOVED_APIS["18"]="flowcontrol.apiserver.k8s.io/v1beta3/FlowSchema flowcontrol.apiserver.k8s.io/v1beta3/PriorityLevelConfiguration"

# ──────────────────────────────────────────────────────────────────────
#  OPP operator compatibility matrix.
#  Maps OCP minor version to minimum required operator major.minor.
#  Format: "operator_csv_prefix:min_major.min_minor"
# ──────────────────────────────────────────────────────────────────────
typeset -A OPP_COMPAT
OPP_COMPAT["4.14"]="advanced-cluster-management:2.9 rhacs-operator:4.3 odf-operator:4.14 quay-operator:3.10"
OPP_COMPAT["4.15"]="advanced-cluster-management:2.10 rhacs-operator:4.4 odf-operator:4.15 quay-operator:3.11"
OPP_COMPAT["4.16"]="advanced-cluster-management:2.11 rhacs-operator:4.5 odf-operator:4.16 quay-operator:3.12"
OPP_COMPAT["4.17"]="advanced-cluster-management:2.12 rhacs-operator:4.6 odf-operator:4.17 quay-operator:3.13"
OPP_COMPAT["4.18"]="advanced-cluster-management:2.13 rhacs-operator:4.7 odf-operator:4.18 quay-operator:3.14"
OPP_COMPAT["4.19"]="advanced-cluster-management:2.13 rhacs-operator:4.8 odf-operator:4.19 quay-operator:3.14"
OPP_COMPAT["4.20"]="advanced-cluster-management:2.14 rhacs-operator:4.9 odf-operator:4.20 quay-operator:3.15"
OPP_COMPAT["4.21"]="advanced-cluster-management:2.15 rhacs-operator:4.10 odf-operator:4.21 quay-operator:3.15"
OPP_COMPAT["4.22"]="advanced-cluster-management:2.17 rhacs-operator:4.11 odf-operator:4.21 quay-operator:3.16"
OPP_COMPAT["5.0"]="advanced-cluster-management:2.17 quay-operator:3.17 odf-operator:4.22 rhacs-operator:4.11"
OPP_COMPAT["5.1"]="advanced-cluster-management:2.17 quay-operator:3.17 rhacs-operator:4.11"
OPP_COMPAT["5.2"]="advanced-cluster-management:2.17 quay-operator:3.17 rhacs-operator:4.11"

function InitReport () {
    cat > "${REPORT_FILE}" <<'EOFJSON'
{
  "preflight_checks": []
}
EOFJSON
    true
}

function AppendCheck () {
    typeset checkName="${1}" checkStatus="${2}" checkDetails="${3}"
    python3 -c "
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
data['preflight_checks'].append({'check': sys.argv[2], 'status': sys.argv[3], 'details': sys.argv[4]})
with open(sys.argv[1], 'w') as f:
    json.dump(data, f, indent=2)
" "${REPORT_FILE}" "${checkName}" "${checkStatus}" "${checkDetails}"
    true
}

function CheckApiDeprecations () {
    echo ">>> PHASE: Check 1 — API deprecation scan"

    typeset targetMinor="${1}"
    typeset ocpDisplay="${2:-4.${targetMinor}}"
    typeset targetMajor="${ocpDisplay%%.*}"
    typeset flagged="" foundCount=0

    typeset clusterApis
    clusterApis="$(oc api-resources --no-headers)" || {
        : "WARNING: Failed to list API resources"
        AppendCheck "api_deprecation_scan" "warn" "Could not list cluster API resources"
        return 0
    }

    for minor in "${!REMOVED_APIS[@]}"; do
        if (( targetMajor > 4 || minor <= targetMinor )); then
            for apiEntry in ${REMOVED_APIS[${minor}]}; do
                typeset apiVersion apiKind
                apiKind="${apiEntry##*/}"
                apiVersion="${apiEntry%/*}"

                if echo "${clusterApis}" | grep -qw "${apiKind}" && \
                   oc api-resources --api-group="${apiVersion%%/*}" 2>/dev/null | grep -q "${apiVersion#*/}"; then
                    typeset oppUsage
                    oppUsage="$(oc get "${apiKind}" -A --no-headers 2>/dev/null | head -5)" || true
                    if [[ -n "${oppUsage}" ]]; then
                        flagged="${flagged}  - ${apiVersion}/${apiKind} (removed in ${targetMajor}.${minor})\n"
                        (( foundCount += 1 ))
                    fi
                fi
            done
        fi
    done

    if (( foundCount > 0 )); then
        : "WARNING: Found ${foundCount} deprecated API(s) still in use"
        echo -e "${flagged}"
        AppendCheck "api_deprecation_scan" "warn" "Found ${foundCount} deprecated API(s) in use: ${flagged}"
    else
        : "No deprecated APIs detected for target version ${ocpDisplay}"
        AppendCheck "api_deprecation_scan" "pass" "No deprecated APIs detected for ${ocpDisplay}"
    fi
    true
}

function CheckOppCompatibility () {
    echo ">>> PHASE: Check 2 — OPP operator compatibility matrix"
    if [[ "${IGNORE_SECONDARY_POLICIES:-false}" == "true" ]]; then
        echo "SKIP: OPP compatibility matrix check (IGNORE_SECONDARY_POLICIES=true)"
        echo "opp_compatibility_matrix" >> "${ARTIFACT_DIR}/skipped-policies.json" 2>/dev/null || true
        AppendCheck "opp_compatibility_matrix" "skip" "Skipped (IGNORE_SECONDARY_POLICIES=true)"
        return 0
    fi

    typeset ocpKey="${1}"
    typeset compatSpec="${OPP_COMPAT[${ocpKey}]:-}"
    typeset allCsvs
    typeset unverifiable=0 belowFloor=0

    allCsvs="$(oc get csv -A --no-headers)" || {
        : "Failed to retrieve CSVs"
        AppendCheck "opp_compatibility_matrix" "fail" "Could not list CSVs"
        (( CHECKS_FAILED += 1 ))
        return 0
    }

    if [[ -z "${compatSpec}" ]]; then
        : "No compatibility matrix entry for OCP ${ocpKey}; skipping version check"
        AppendCheck "opp_compatibility_matrix" "skip" "No matrix entry for OCP ${ocpKey}"
        return 0
    fi

    # Post-upgrade floor enforcement contract (PRRT_kwDOBHvUUM65TpMz):
    # export the resolved floors for the target minor so interop-opp-smoke
    # can fail operators that remain below floor after the product upgrades.
    # Without SHARED_DIR there is nowhere to write, so the gate stays inert
    # (interop-opp-smoke skips it when the file is absent). With SHARED_DIR
    # set, a failed write is a failed check: the contract would otherwise be
    # claimed while unenforceable, so it logs one ERROR line naming the
    # reason, records a fail row, and reds the pre-flight (exit 3).
    if [[ -n "${SHARED_DIR:-}" ]]; then
        typeset -i _floorsWriteRc=0
        # Redirect stderr before stdout so a failed open does not also leak the
        # shell's own "No such file or directory" line: the ERROR line below is
        # the deliberate signal that the gate is inactive this run.
        {
            echo "# OPP_COMPAT floors for target OCP ${ocpKey} (written by interop-opp-preflight)"
            typeset _floorEntry
            for _floorEntry in ${compatSpec}; do
                printf '%s=%s\n' "${_floorEntry%%:*}" "${_floorEntry##*:}"
            done
        } 2>/dev/null > "${SHARED_DIR}/opp-compat-floors.env" || _floorsWriteRc=$?
        if (( _floorsWriteRc != 0 )); then
            # The post-upgrade floor gate cannot run without the exported
            # floors, so a failed export is a failed check: the lane must
            # not pass while the floor contract it claims is unenforceable.
            echo "ERROR: could not write ${SHARED_DIR}/opp-compat-floors.env (rc=${_floorsWriteRc}); the interop-opp-smoke post-upgrade floor gate stays inactive this run" >&2
            AppendCheck "opp_compatibility_matrix" "fail" "floors export to ${SHARED_DIR}/opp-compat-floors.env failed (rc=${_floorsWriteRc}); post-upgrade floor enforcement cannot run"
            (( CHECKS_FAILED += 1 ))
        fi
    fi

    typeset details=""
    for entry in ${compatSpec}; do
        typeset opPrefix="${entry%%:*}"
        typeset minVersion="${entry##*:}"

        # If OPP_OPERATORS is set, only check operators listed in it
        if [[ -n "${OPP_OPERATORS:-}" ]]; then
            # Exact membership test: the previous `grep -q ",${opPrefix},"`
            # built a regex from environment-derived text, the same lookup
            # this function stops doing for the CSV row below, so a `.` or
            # `[` inside an operator prefix matched more than itself.
            if [[ ",${OPP_OPERATORS}," != *",${opPrefix},"* ]]; then
                : "INFO: ${opPrefix}: Skipping (not in OPP_OPERATORS)"
                details="${details}${opPrefix}: skipped (not in OPP_OPERATORS); "
                continue
            fi
        fi

        typeset minMajor minMinor
        minMajor="${minVersion%%.*}"
        minMinor="${minVersion##*.}"

        typeset csvLine csvName installedVersion
        # Match the CSV name column only: a bare substring match on the whole
        # row can select an unrelated CSV (namespace, display name, or REPLACES
        # column), which would hide a missing operator CSV. Same prefix rule as
        # interop-opp-smoke.
        csvLine="$(awk -v prefix="${opPrefix}" '($2 == prefix || index($2, prefix ".") == 1) {print; exit}' <<< "${allCsvs}")"
        if [[ -z "${csvLine}" ]]; then
            : "Operator not found: ${opPrefix}"
            details="${details}${opPrefix}: NOT INSTALLED; "
            (( unverifiable += 1 ))  # missing CSV is a hard failure, not a floor question
            continue
        fi

        csvName="$(echo "${csvLine}" | awk '{print $2}')"
        # CSV names are `<package>.v<major>.<minor>.<patch>[-suffix]`. Anchor
        # on that shape: taking the first `M.N` token anywhere in the name
        # read `foo-3.1-operator.v1.2.3` as 3.1 and produced a wrong floor
        # verdict. The bash regex also drops the `grep -o | head -1` pair,
        # whose SIGPIPE under `set -o pipefail` needed the trailing `|| true`.
        installedVersion=""
        if [[ "${csvName}" =~ \.v([0-9]+)\.([0-9]+) ]]; then
            installedVersion="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
        else
            # Read version from CSV spec.version instead of inferring from name without .v
            typeset csvNs csvSpecVersion
            csvNs="$(echo "${csvLine}" | awk '{print $1}')"
            csvSpecVersion="$(oc get csv "${csvName}" -n "${csvNs}" -o jsonpath='{.spec.version}' 2>/dev/null || echo "")"
            if [[ "${csvSpecVersion}" =~ ^([0-9]+)\.([0-9]+) ]]; then
                installedVersion="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
            fi
        fi
        if [[ -z "${installedVersion}" ]]; then
            : "Operator ${opPrefix}: could not parse version from CSV ${csvName}"
            details="${details}${opPrefix}: version unparseable from ${csvName}; "
            (( unverifiable += 1 ))
            continue
        fi

        typeset instMajor instMinor
        instMajor="${installedVersion%%.*}"
        instMinor="${installedVersion##*.}"

        if (( instMajor < minMajor || (instMajor == minMajor && instMinor < minMinor) )); then
            : "Operator ${opPrefix} version ${installedVersion} is below minimum ${minVersion} for OCP ${ocpKey}"
            details="${details}${opPrefix}: ${installedVersion} < ${minVersion} (INCOMPATIBLE); "
            (( belowFloor += 1 ))
        else
            : "Operator ${opPrefix}: version ${installedVersion} >= ${minVersion} (OK)"
            details="${details}${opPrefix}: ${installedVersion} >= ${minVersion} (OK); "
        fi
    done

    if (( unverifiable > 0 )); then
        # A missing CSV or an unparseable version is not a floor question: the
        # operator could not be verified at all. Keep these fatal.
        : "${unverifiable} operator(s) missing or unparseable against the compatibility matrix"
        AppendCheck "opp_compatibility_matrix" "fail" "${details}"
        (( CHECKS_FAILED += 1 ))
    elif (( belowFloor > 0 )); then
        # Informational at pre-flight, not a gate. The OPP_COMPAT floors for
        # the target OCP minor describe the post-upgrade operator set: the
        # upgrade lanes intentionally install below the target floor
        # (rhacs-operator 4.10 via the versioned channel, openshift/release#87865)
        # and the product-upgrade steps move the operators forward mid-run.
        # The post-upgrade state is enforced where it is observable: the
        # product-upgrade steps require forward progress (no downgrades, no
        # no-forward-path upgrades) and interop-opp-smoke fails any operator
        # this lane upgraded that still sits below the exported floor
        # (PRRT_kwDOBHvUUM65TpMz; the exported floors file above is that
        # contract). Pre-flight itself stays informational because gating
        # here reds every upgrade lane on the pre-upgrade baseline.
        # (first seen after #87865 + #87963 combined).
        : "${belowFloor} operator(s) below the target-version compatibility floor (pre-upgrade baseline)"
        AppendCheck "opp_compatibility_matrix" "warn" "${details}"
        if [[ -n "${belowFloor}" ]]; then
            echo "WARN: operator below target floor ${ocpKey}; the post-upgrade floor is enforced by interop-opp-smoke for operators upgraded this run (floors exported to opp-compat-floors.env in SHARED_DIR)" > "${ARTIFACT_DIR}/compat-floor-preflight-warn.txt" 2>/dev/null || true
        fi
    else
        : "All OPP operators are compatible with OCP ${ocpKey}"
        AppendCheck "opp_compatibility_matrix" "pass" "${details}"
    fi
    true
}

function CheckClusterHealth () {
    echo ">>> PHASE: Check 3 — Cluster health baseline"

    typeset failed=0 details=""

    : "Checking node health..."
    typeset unreadyNodes
    if ! unreadyNodes="$(oc get node --no-headers | awk '$2 != "Ready" {print $1}')"; then
        : "Failed to query nodes"
        details="${details}nodes: query failed; "
        (( failed += 1 ))
    elif [[ -n "${unreadyNodes}" ]]; then
        : "Not-Ready nodes: ${unreadyNodes}"
        details="${details}unready_nodes: ${unreadyNodes}; "
        (( failed += 1 ))
    else
        typeset nodeCount
        nodeCount="$(oc get node --no-headers | wc -l)"
        : "All ${nodeCount} nodes Ready"
        details="${details}nodes: all ${nodeCount} ready; "
    fi

    : "Checking ClusterOperator health..."
    typeset unhealthyCo
    if ! unhealthyCo="$(oc get co --no-headers | awk '$3 != "True" || $4 != "False" || $5 != "False" {print $1}')"; then
        : "Failed to query ClusterOperators"
        details="${details}cluster_operators: query failed; "
        (( failed += 1 ))
    elif [[ -n "${unhealthyCo}" ]]; then
        : "Unhealthy ClusterOperators: ${unhealthyCo}"
        details="${details}unhealthy_co: ${unhealthyCo}; "
        (( failed += 1 ))
    else
        : "All ClusterOperators healthy"
        details="${details}cluster_operators: all healthy; "
    fi

    : "Checking ClusterVersion conditions..."
    typeset avail progressing degraded
    avail="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" || true
    progressing="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}')" || true
    degraded="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Degraded")].status}')" || true
    if [[ "${avail}" != "True" || ( -n "${progressing}" && "${progressing}" != "False" ) || ( -n "${degraded}" && "${degraded}" != "False" ) ]]; then
        : "CVO health check failed: Available=${avail} Progressing=${progressing} Degraded=${degraded}"
        details="${details}cvo: Available=${avail} Progressing=${progressing} Degraded=${degraded}; "
        (( failed += 1 ))
    else
        : "CVO: Available=True, Progressing=False, Degraded=False"
        details="${details}cvo: healthy; "
    fi

    : "Checking for firing alerts..."
    typeset firingAlerts=""
    if ! firingAlerts="$(oc -n openshift-monitoring exec -c prometheus prometheus-k8s-0 -- \
        curl -s 'http://localhost:9090/api/v1/alerts' | \
        python3 -c "
import json, sys
data = json.load(sys.stdin)
if data.get('status') != 'success':
    print('query returned non-success status', file=sys.stderr)
    sys.exit(1)
alerts = data.get('data', {}).get('alerts', [])
names = sorted(set(
    a['labels']['alertname'] for a in alerts
    if a.get('state') == 'firing'
    and a.get('labels', {}).get('alertname') not in ('Watchdog', 'AlertmanagerReceiversNotConfigured')
))
print('\n'.join(names))
")"; then
        : "Alert query failed or unavailable"
        details="${details}alerts: query failed; "
    elif [[ -n "${firingAlerts}" ]]; then
        typeset alertCount
        alertCount="$(echo "${firingAlerts}" | wc -l)"
        : "WARNING: ${alertCount} alert(s) firing: ${firingAlerts}"
        details="${details}firing_alerts: ${alertCount} (${firingAlerts}); "
    else
        : "No critical alerts firing"
        details="${details}alerts: none firing; "
    fi

    oc get nodes -o json > "${REPORT_DIR}/nodes-baseline.json" 2>/dev/null || true
    oc get co -o json > "${REPORT_DIR}/co-baseline.json" 2>/dev/null || true

    if (( failed > 0 )); then
        : "Cluster health baseline: ${failed} issue(s) found"
        AppendCheck "cluster_health_baseline" "fail" "${details}"
        (( CHECKS_FAILED += 1 ))
    else
        : "Cluster health baseline: all checks passed"
        AppendCheck "cluster_health_baseline" "pass" "${details}"
    fi
    true
}

function CheckMcpReadiness () {
    echo ">>> PHASE: Check 4 — MachineConfigPool readiness"

    typeset failed=0 details=""

    typeset mcpRaw=""
    if ! mcpRaw="$(oc get machineconfigpools --no-headers 2>&1)"; then
        : "Failed to query MachineConfigPools"
        details="machineconfigpools: query failed; "
        (( failed += 1 ))
    else
        typeset mcpIssues=""
        mcpIssues="$(echo "${mcpRaw}" | \
            awk '$3 != "True" || $4 != "False" || $5 != "False" {print $1}')" || true

        if [[ -n "${mcpIssues}" ]]; then
            : "Unhealthy MachineConfigPools: ${mcpIssues}"
            details="unhealthy_mcps: ${mcpIssues}; "
            (( failed += 1 ))

            for mcp in ${mcpIssues}; do
                : "### MCP ${mcp} ###"
                oc describe machineconfigpool "${mcp}" || true
            done
        else
            typeset mcpCount
            mcpCount="$(echo "${mcpRaw}" | wc -l)"
            : "All ${mcpCount} MachineConfigPools are updated and not degraded"
            details="all ${mcpCount} MCPs healthy (Updated=True, Updating=False, Degraded=False); "
        fi
    fi

    typeset mismatch=""
    if [[ -n "${mcpRaw:-}" ]]; then
        while IFS= read -r line; do
            typeset mcpName ready desired
            mcpName="$(echo "${line}" | awk '{print $1}')"
            ready="$(echo "${line}" | awk '{print $7}')"
            desired="$(echo "${line}" | awk '{print $6}')"
            if [[ -n "${ready}" && -n "${desired}" && "${ready}" != "${desired}" ]]; then
                mismatch="${mismatch}${mcpName} (ready=${ready}, desired=${desired}); "
            fi
        done <<< "${mcpRaw}"
    fi

    if [[ -n "${mismatch}" ]]; then
        : "MCP machine count mismatch: ${mismatch}"
        details="${details}machine_count_mismatch: ${mismatch}"
        (( failed += 1 ))
    fi

    oc get machineconfigpools -o json > "${REPORT_DIR}/mcp-baseline.json" 2>/dev/null || true

    if (( failed > 0 )); then
        : "MachineConfigPool readiness: ${failed} issue(s) found"
        AppendCheck "mcp_readiness" "fail" "${details}"
        (( CHECKS_FAILED += 1 ))
    else
        : "MachineConfigPool readiness: all checks passed"
        AppendCheck "mcp_readiness" "pass" "${details}"
    fi
    true
}

function Main () {
    if [[ -f "${SHARED_DIR}/kubeconfig" ]]; then
        export KUBECONFIG="${SHARED_DIR}/kubeconfig"
    fi

    typeset target="${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE:-}"
    if [[ -z "${target}" ]]; then
        : "OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE is not set; cannot determine upgrade target"
        exit 3
    fi
    : "Target release image: ${target}"

    set +x
    KUBECONFIG="" oc registry login
    set -x

    typeset targetVersion targetMajor targetMinor ocpXy
    targetVersion="$(oc adm release info "${target}" -o jsonpath='{.metadata.version}')"
    targetMajor="$(echo "${targetVersion}" | cut -f1 -d.)"
    targetMinor="$(echo "${targetVersion}" | cut -f2 -d.)"
    ocpXy="${targetMajor}.${targetMinor}"
    : "Target OCP version: ${targetVersion} (${ocpXy})"

    typeset sourceVersion
    sourceVersion="$(oc get clusterversion --no-headers | awk '{print $2}')"
    : "Source OCP version: ${sourceVersion}"

    echo ">>> PHASE: Starting OPP pre-flight validation"

    InitReport

    python3 -c "
import json, sys, time
with open(sys.argv[1]) as f:
    data = json.load(f)
data['target_version'] = sys.argv[2]
data['source_version'] = sys.argv[3]
data['target_image'] = sys.argv[4]
data['timestamp'] = str(time.time())
with open(sys.argv[1], 'w') as f:
    json.dump(data, f, indent=2)
" "${REPORT_FILE}" "${targetVersion}" "${sourceVersion}" "${target}"

    CheckApiDeprecations "${targetMinor}" "${ocpXy}"
    CheckOppCompatibility "${ocpXy}"
    CheckClusterHealth
    CheckMcpReadiness

    : "=== Pre-flight summary ==="
    python3 -m json.tool "${REPORT_FILE}"

    if (( CHECKS_FAILED > 0 )); then
        : "Pre-flight validation FAILED: ${CHECKS_FAILED} check(s) did not pass"
        : "Review ${REPORT_FILE} for details"
        exit 3
    fi

    : "Pre-flight validation PASSED: all checks succeeded"
    true
}

SUITE_NAME="${SUITE_NAME:-preflight}"
# --- JUnit wrapper ---
# shellcheck disable=SC2317  # invoked via trap
WriteJunit() {
  local rc=${1:-0}
  TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  JUNIT_FILE="${ARTIFACT_DIR}/junit_${SUITE_NAME}.xml"
  if [[ $rc -eq 0 ]]; then
    cat > "${JUNIT_FILE}" <<JEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${SUITE_NAME}" tests="1" failures="0" time="0">
  <testcase name="${SUITE_NAME}" classname="interop.opp">
    <system-out>Step completed successfully at ${TIMESTAMP}</system-out>
  </testcase>
</testsuite>
JEOF
  else
    cat > "${JUNIT_FILE}" <<JEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${SUITE_NAME}" tests="1" failures="1" time="0">
  <testcase name="${SUITE_NAME}" classname="interop.opp">
    <failure message="${SUITE_NAME} failed with exit code ${rc}">
Step failed at ${TIMESTAMP} with exit code ${rc}
    </failure>
  </testcase>
</testsuite>
JEOF
  fi
}

trap '_jrc=$?; set +e; _opp_cleanup ${_jrc}; EXIT_CODE=${_jrc}; DebugOnExit; WriteJunit ${_jrc}; exit "${_jrc}"' EXIT
Main "$@"
