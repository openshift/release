#!/bin/bash
set -euo pipefail; shopt -s inherit_errexit

# --- Trace-to-file: always capture, dump on failure only ---
_xtrace_log="/tmp/xtrace-$(basename "$0" .sh).log"
exec {_xtrace_fd}>"${_xtrace_log}"
BASH_XTRACEFD=${_xtrace_fd}
set -x

# shellcheck disable=SC2154
_opp_cleanup() {
  _exit_code="${1:-$?}"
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
  rm -rf "${_opp_smoke_tmp:-}" 2>/dev/null || true
}
trap '_opp_cleanup' EXIT

echo ">>> PHASE: initialization"

# ---------------------------------------------------------------------------
# Ensure jq is available (the "cli" image may not include it)
# ---------------------------------------------------------------------------
if ! command -v jq &>/dev/null; then
    echo "INFO: jq not found in PATH; installing static binary..."
    case "$(uname -m)" in
        x86_64)  _jq_arch="amd64"; _jq_sha256="5942c9b0934e510ee61eb3e30273f1b3fe2590df93933a93d7c58b81d19c8ff5" ;;
        aarch64) _jq_arch="arm64"; _jq_sha256="4dd2d8a0661df0b22f1bb9a1f9830f06b6f3b8f7d91211a1ef5d7c4f06a8b4a5" ;;
        *)       echo "FATAL: unsupported architecture $(uname -m) for jq bootstrap" >&2; exit 1 ;;
    esac
    curl -fsSL -o /tmp/jq \
        "https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-${_jq_arch}"
    echo "${_jq_sha256}  /tmp/jq" | sha256sum --check --strict --quiet
    chmod +x /tmp/jq
    export PATH="/tmp:${PATH}"
    echo "INFO: jq installed → $(jq --version) [${_jq_arch}, checksum verified]"
fi

# ---------------------------------------------------------------------------
# OPP post-upgrade smoke tests
#
# Validates that OPP bundle components (ACM, ACS, ODF, Quay) are healthy
# after an OCP upgrade.  Produces JUnit XML consumed by Prow / Sippy /
# TestGrid.
# ---------------------------------------------------------------------------

# Step-config-declared variables (CIOP-4 double-underscore names). Values live
# only in the step ref YAML (CIOP-5.3: no script-side defaults).
: "${INTEROP__OPP__SMOKE__OPERATORS:?}"
: "${INTEROP__OPP__SMOKE__SETTLE_SECONDS:?}"

typeset junitFile="${ARTIFACT_DIR}/junit_opp_smoke.xml"
# Scratch space for oc stderr captures (CRD-absence classification).
_opp_smoke_tmp="$(mktemp -d)"

# Accumulators for JUnit generation
typeset -a tcNamesArr=()
typeset -a tcResultsArr=()    # "pass" or "fail"
typeset -a tcMessagesArr=()   # failure message (empty when pass)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

AddResult() {
    typeset name="${1:-}"; (($#)) && shift
    typeset result="${1:-}"; (($#)) && shift
    typeset message="${1:-}"; (($#)) && shift
    tcNamesArr+=("${name}")
    tcResultsArr+=("${result}")
    tcMessagesArr+=("${message}")
    true
}

# XmlEscape: Required for bash 5.x where patsub_replacement is enabled
# by default, changing how ${var//pattern/replacement} handles & and \ in
# the replacement string. Without escaping, JUnit XML output is malformed.
XmlEscape() {
    typeset text="${1:-}"; (($#)) && shift
    if shopt -q patsub_replacement 2>/dev/null; then
        shopt -u patsub_replacement
        local _restore_patsub=true
    fi
    text="${text//&/&amp;}"
    text="${text//</&lt;}"
    text="${text//>/&gt;}"
    text="${text//\"/&quot;}"
    text="${text//\'/&apos;}"
    [[ "${_restore_patsub:-}" == true ]] && shopt -s patsub_replacement
    printf '%s' "${text}"
}

WriteJunit() {
    typeset -i total=${#tcNamesArr[@]}
    typeset -i failCount=0
    typeset -i skipCount=0
    for r in "${tcResultsArr[@]}"; do
        if [[ "${r}" == "fail" ]]; then
            (( failCount++ )) || true
        elif [[ "${r}" == "skip" ]]; then
            (( skipCount++ )) || true
        fi
    done

    {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo "<testsuite name=\"lp-interop--OPP--smoke\" tests=\"${total}\" failures=\"${failCount}\" skipped=\"${skipCount}\">"
        # Effective configuration in the JUnit carrier: publish what actually ran.
        # Lane-level overrides have been observed not reaching this step
        # (runs 2118373032635404288 / 2118380423871467520 checked operators
        # outside the configured list); lane overrides must use the CIOP-4
        # names asserted above; the pre-rename OPP_OPERATORS and
        # SMOKE_SETTLE_SECONDS no longer reach this step.
        echo "  <properties>"
        echo "    <property name=\"opp_operators\" value=\"$(XmlEscape "${INTEROP__OPP__SMOKE__OPERATORS}")\"/>"
        echo "    <property name=\"smoke_settle_seconds\" value=\"$(XmlEscape "${INTEROP__OPP__SMOKE__SETTLE_SECONDS}")\"/>"
        echo "  </properties>"
        for i in "${!tcNamesArr[@]}"; do
            typeset name=""
            name="$(XmlEscape "${tcNamesArr[$i]}")"
            echo "  <testcase classname=\"lp-interop--OPP--smoke\" name=\"${name}\">"
            if [[ "${tcResultsArr[$i]}" == "fail" ]]; then
                typeset msg=""
                msg="$(XmlEscape "${tcMessagesArr[$i]}")"
                echo "    <failure message=\"${msg}\"></failure>"
            elif [[ "${tcResultsArr[$i]}" == "skip" ]]; then
                typeset msg=""
                msg="$(XmlEscape "${tcMessagesArr[$i]}")"
                echo "    <skipped message=\"${msg}\"/>"
            fi
            echo "  </testcase>"
        done
        echo "</testsuite>"
    } > "${junitFile}"
    : "JUnit XML written to ${junitFile}"
}

# shellcheck disable=SC2317  # invoked via trap
CollectExitArtifacts() {
    : "Collecting exit diagnostics..."
    oc get clusteroperators -o yaml > "${ARTIFACT_DIR}/clusteroperators.yaml" || true
    oc get csv --all-namespaces -o yaml > "${ARTIFACT_DIR}/csvs.yaml" || true
    oc get nodes -o yaml > "${ARTIFACT_DIR}/nodes.yaml" || true
}

# shellcheck disable=SC2317
_propagate_junit () {
    local _step_prefix
    # Use BASH_SOURCE[0] (the current script) rather than [1] (the caller)
    _step_prefix="$(basename "${BASH_SOURCE[0]:-$0}" .sh)"
    find "${ARTIFACT_DIR}" -name '*.xml' -print0 2>/dev/null | while IFS= read -r -d '' _xf; do
        cp "${_xf}" "${SHARED_DIR}/${_step_prefix}--$(basename "${_xf}")" 2>/dev/null || true
    done
}

# shellcheck disable=SC2154  # _jrc is assigned at trap entry in the same string
trap '_jrc=$?; set +e; _opp_cleanup "${_jrc}"; CollectExitArtifacts; _propagate_junit; exit "${_jrc}"' EXIT

ApiEndpointState() {
    # Prints served, absent, or unknown for an API endpoint path. The probe
    # is a direct `oc get --raw`, which bypasses the RESTMapper: a 404 here
    # distinguishes an endpoint the server genuinely does not serve from the
    # partial-discovery artifact that also produces
    # "the server doesn't have a resource type" while the resource is
    # actually served. Every caller treats unknown as failure, so an
    # unusable probe can never turn a red lane green.
    typeset path="${1:-}"
    typeset raw=""
    if [[ -z "${path}" ]]; then
        echo unknown
        return 0
    fi
    raw="$(oc get --raw "${path}" 2>&1)" || true
    if printf '%s' "${raw}" | grep -q '"versions"\|"groupVersion"\|"resources"'; then
        echo served
        return 0
    fi
    if printf '%s' "${raw}" | grep -qi '404 page not found\|could not find the requested resource'; then
        echo absent
        return 0
    fi
    echo unknown
    return 0
}

# ---------------------------------------------------------------------------
# Test 1: cluster-health
# ---------------------------------------------------------------------------

TestClusterHealth() {
    echo ">>> PHASE: Test — cluster-health"
    typeset failMsg=""

    # ClusterOperators: Available=True, Degraded!=True
    typeset coProblems=""
    if ! coProblems="$(oc get clusteroperators -o json | jq -r '
        .items[]
        | select(
            (.status.conditions // [] | map(select(.type=="Available")) | first | .status) != "True"
            or
            (.status.conditions // [] | map(select(.type=="Degraded")) | first | .status) == "True"
        )
        | .metadata.name
    ')"; then
        AddResult "cluster-health" "fail" "Failed to query ClusterOperators"
        return
    fi

    if [[ -n "${coProblems}" ]]; then
        failMsg="Unhealthy ClusterOperators: ${coProblems//$'\n'/, }"
        : "FAIL: ${failMsg}"
    else
        : "PASS: All ClusterOperators healthy"
    fi

    # Nodes: all Ready
    typeset nodeProblems=""
    if ! nodeProblems="$(oc get nodes -o json | jq -r '
        .items[]
        | select(
            (.status.conditions // [] | map(select(.type=="Ready")) | first | .status) != "True"
        )
        | .metadata.name
    ')"; then
        AddResult "cluster-health" "fail" "Failed to query nodes"
        return
    fi

    if [[ -n "${nodeProblems}" ]]; then
        typeset nodeMsg="Not-Ready nodes: ${nodeProblems//$'\n'/, }"
        if [[ -n "${failMsg}" ]]; then
            failMsg="${failMsg}; ${nodeMsg}"
        else
            failMsg="${nodeMsg}"
        fi
        : "FAIL: ${nodeMsg}"
    else
        : "PASS: All nodes Ready"
    fi

    # ClusterVersion: Available=True
    typeset cvAvailable=""
    if ! cvAvailable="$(oc get clusterversion version -o json | jq -r '
        .status.conditions // [] | map(select(.type=="Available")) | first | .status
    ')"; then
        AddResult "cluster-health" "fail" "Failed to query ClusterVersion"
        return
    fi

    if [[ "${cvAvailable}" != "True" ]]; then
        typeset cvMsg="ClusterVersion Available=${cvAvailable:-unknown}"
        if [[ -n "${failMsg}" ]]; then
            failMsg="${failMsg}; ${cvMsg}"
        else
            failMsg="${cvMsg}"
        fi
        : "FAIL: ${cvMsg}"
    else
        : "PASS: ClusterVersion Available=True"
    fi

    if [[ -z "${failMsg}" ]]; then
        AddResult "cluster-health" "pass"
    else
        AddResult "cluster-health" "fail" "${failMsg}"
    fi
}

# ---------------------------------------------------------------------------
# Test 2: opp-operators
# ---------------------------------------------------------------------------

TestOppOperators() {
    echo ">>> PHASE: Test — opp-operators"
    if [[ "${IGNORE_SECONDARY_POLICIES:-false}" == "true" ]]; then
        echo "SKIP: opp-operators check (IGNORE_SECONDARY_POLICIES=true)"
        echo "opp-operators" >> "${ARTIFACT_DIR}/skipped-policies.json" 2>/dev/null || true
        AddResult "opp-operators" "skip" "Skipped (IGNORE_SECONDARY_POLICIES=true)"
        return 0
    fi
    typeset failMsg=""

    typeset -a operatorsArr=()
    IFS=',' read -ra operatorsArr <<< "${INTEROP__OPP__SMOKE__OPERATORS}"
    for op in "${operatorsArr[@]}"; do
        op="$(echo "${op}" | xargs)"  # trim whitespace
        : "Checking operator: ${op}"

        # Find CSV matching this operator. The name must be the exact
        # package or the package plus a dot-delimited suffix (the same rule
        # as interop-opp-preflight): a bare startswith($prefix) also matched
        # a different operator sharing the prefix (for example
        # rhacs-operator-canary), which could satisfy the phase check and
        # the post-upgrade floor with the wrong CSV. The jq array + `first`
        # form is pipefail-safe: `jq | head -1` raced SIGPIPE under
        # `set -o pipefail` and surfaced as spurious "Failed to query CSVs"
        # on healthy clusters (INTEROP-9670).
        typeset csvInfo=""
        if ! csvInfo="$(oc get csv --all-namespaces -o json | jq -r --arg prefix "${op}" '
            [ .items[]
              | select(.metadata.name == $prefix or (.metadata.name | startswith($prefix + ".")))
              | select(.status.reason != "Copied")
              | "\(.metadata.namespace)/\(.metadata.name)/\(.status.phase)" ]
            | first // empty
        ')"; then
            typeset apiMsg="Failed to query CSVs for ${op}"
            : "FAIL: ${apiMsg}"
            if [[ -n "${failMsg}" ]]; then failMsg="${failMsg}; ${apiMsg}"; else failMsg="${apiMsg}"; fi
            continue
        fi

        if [[ -z "${csvInfo}" ]]; then
            typeset notFoundMsg="CSV not found for ${op}"
            : "FAIL: ${notFoundMsg}"
            if [[ -n "${failMsg}" ]]; then
                failMsg="${failMsg}; ${notFoundMsg}"
            else
                failMsg="${notFoundMsg}"
            fi
            continue
        fi

        typeset csvNs="" csvName="" csvPhase=""
        csvNs="$(echo "${csvInfo}" | cut -d/ -f1)"
        csvName="$(echo "${csvInfo}" | cut -d/ -f2)"
        csvPhase="$(echo "${csvInfo}" | cut -d/ -f3)"

        if [[ "${csvPhase}" != "Succeeded" ]]; then
            typeset phaseMsg="CSV ${csvName} in phase ${csvPhase} (expected Succeeded)"
            : "FAIL: ${phaseMsg}"
            if [[ -n "${failMsg}" ]]; then
                failMsg="${failMsg}; ${phaseMsg}"
            else
                failMsg="${phaseMsg}"
            fi
        else
            : "PASS: CSV ${csvName} phase=Succeeded"
        fi

        # Post-upgrade compatibility floor (PRRT_kwDOBHvUUM65TpMz): an
        # operator this lane upgraded (interop-opp-product-upgrade-* writes
        # ${SHARED_DIR}/<key>-upgraded-version on success) must not remain
        # below the OPP_COMPAT floor for the target OCP minor, which
        # interop-opp-preflight exports to ${SHARED_DIR}/opp-compat-floors.env.
        # Install lanes carry no upgrade marker and lanes without a matrix
        # entry carry no floors file, so the gate is inert there. An operator
        # with no usable floor row is traced, not failed (the phase check
        # above already owns presence); a CSV version that cannot be
        # determined while a floor row applies fails, because an unreadable
        # version must never satisfy the gate.
        if [[ "${csvPhase}" == "Succeeded" && -n "${SHARED_DIR:-}" && -f "${SHARED_DIR}/opp-compat-floors.env" ]]; then
            typeset floorVersion="" floorMajor="" floorMinor=""
            floorVersion="$(awk -F= -v op="${op}" '$1 == op {print $2; exit}' "${SHARED_DIR}/opp-compat-floors.env" 2>/dev/null)" || floorVersion=""
            # The floor file is M.N by construction; parse defensively so a
            # truncated or hand-edited row reads as "no floor", never as a
            # silent pass against a bogus 0.0.
            if [[ "${floorVersion}" =~ ^([0-9]+)\.([0-9]+) ]]; then
                floorMajor="${BASH_REMATCH[1]}"
                floorMinor="${BASH_REMATCH[2]}"
            else
                : "INFO: ${op}: no usable OPP_COMPAT floor row (found '${floorVersion}'); post-upgrade floor not checked"
            fi
            if [[ -n "${floorMajor}" ]]; then
                typeset upgradeKey=""
                case "${op}" in
                    rhacs-operator) upgradeKey="acs" ;;
                    advanced-cluster-management) upgradeKey="acm" ;;
                    odf-operator) upgradeKey="odf" ;;
                    quay-operator) upgradeKey="quay" ;;
                    *) upgradeKey="${op}" ;;
                esac
                if [[ -f "${SHARED_DIR}/${upgradeKey}-upgraded-version" ]]; then
                    typeset csvMajor="" csvMinor="" csvSpecVersion=""
                    if [[ "${csvName}" =~ \.v([0-9]+)\.([0-9]+) ]]; then
                        csvMajor="${BASH_REMATCH[1]}"
                        csvMinor="${BASH_REMATCH[2]}"
                    else
                        # Same fallback as interop-opp-preflight: a CSV name
                        # without the .vM.N shape still carries spec.version.
                        csvSpecVersion="$(oc get csv "${csvName}" -n "${csvNs}" -o jsonpath='{.spec.version}' 2>/dev/null)" || csvSpecVersion=""
                        if [[ "${csvSpecVersion}" =~ ^([0-9]+)\.([0-9]+) ]]; then
                            csvMajor="${BASH_REMATCH[1]}"
                            csvMinor="${BASH_REMATCH[2]}"
                        fi
                    fi
                    if [[ -n "${csvMajor}" ]]; then
                        if (( csvMajor < floorMajor || (csvMajor == floorMajor && csvMinor < floorMinor) )); then
                            typeset upgradedVersion=""
                            upgradedVersion="$(cat "${SHARED_DIR}/${upgradeKey}-upgraded-version" 2>/dev/null)" || upgradedVersion=""
                            typeset floorMsg="CSV ${csvName} version ${csvMajor}.${csvMinor} is below the post-upgrade floor ${floorVersion} (OPP_COMPAT; upgraded this run to ${upgradedVersion:-unknown})"
                            : "FAIL: ${floorMsg}"
                            if [[ -n "${failMsg}" ]]; then
                                failMsg="${failMsg}; ${floorMsg}"
                            else
                                failMsg="${floorMsg}"
                            fi
                        else
                            : "PASS: ${op} ${csvMajor}.${csvMinor} meets post-upgrade floor ${floorVersion}"
                        fi
                    else
                        # The floor check is applicable (upgrade marker plus a
                        # floor row), so an undeterminable version is a
                        # failure, not a trace: a CSV whose version cannot be
                        # read must not silently pass the gate.
                        typeset floorVerMsg="post-upgrade floor ${floorVersion} applies to ${op} but the version of CSV ${csvName} could not be determined (name shape and spec.version both unparsable)"
                        : "FAIL: ${floorVerMsg}"
                        if [[ -n "${failMsg}" ]]; then
                            failMsg="${failMsg}; ${floorVerMsg}"
                        else
                            failMsg="${floorVerMsg}"
                        fi
                    fi
                fi
            fi
        fi

        # Check pods are Ready in the operator namespace (with settling window)
        : "Waiting ${INTEROP__OPP__SMOKE__SETTLE_SECONDS}s settling window for pods in ${csvNs}..."
        sleep "${INTEROP__OPP__SMOKE__SETTLE_SECONDS}"

        typeset notReadyPods=""
        if ! notReadyPods="$(oc get pods -n "${csvNs}" -o json | jq -r '
            .items[]
            | select(.status.phase != "Succeeded")
            | select(
                (.status.containerStatuses // [] | map(select(.ready != true)) | length) > 0
            )
            | .metadata.name
        ')"; then
            typeset podApiMsg="Failed to query pods in ${csvNs}"
            : "FAIL: ${podApiMsg}"
            if [[ -n "${failMsg}" ]]; then failMsg="${failMsg}; ${podApiMsg}"; else failMsg="${podApiMsg}"; fi
            continue
        fi

        if [[ -n "${notReadyPods}" ]]; then
            typeset podMsg="Not-ready pods in ${csvNs}: ${notReadyPods//$'\n'/, }"
            : "FAIL: ${podMsg}"
            if [[ -n "${failMsg}" ]]; then
                failMsg="${failMsg}; ${podMsg}"
            else
                failMsg="${podMsg}"
            fi
        else
            : "PASS: All pods ready in ${csvNs}"
        fi
    done

    if [[ -z "${failMsg}" ]]; then
        AddResult "opp-operators" "pass"
    else
        AddResult "opp-operators" "fail" "${failMsg}"
    fi
}

# ---------------------------------------------------------------------------
# Test 3: acm-connectivity
# ---------------------------------------------------------------------------

TestAcmConnectivity() {
    echo ">>> PHASE: Test — acm-connectivity"
    if [[ "${IGNORE_SECONDARY_POLICIES:-false}" == "true" ]]; then
        echo "SKIP: acm-connectivity check (IGNORE_SECONDARY_POLICIES=true)"
        echo "acm-connectivity" >> "${ARTIFACT_DIR}/skipped-policies.json" 2>/dev/null || true
        AddResult "acm-connectivity" "skip" "Skipped (IGNORE_SECONDARY_POLICIES=true)"
        return 0
    fi
    typeset failMsg=""

    # Check if ManagedCluster resources exist. A resource type the API
    # server does not serve is a skip, not a failure (INTEROP-9670).
    typeset -i mcCount=0
    if ! mcCount="$(oc get managedclusters -o json 2>"${_opp_smoke_tmp}/mc.err" | jq '.items | length')"; then
        if grep -q "the server doesn't have a resource type" "${_opp_smoke_tmp}/mc.err"; then
            # A resource-type error alone does not prove the API is absent:
            # partial discovery produces the same message while the group is
            # served. Skip only when a direct group-endpoint probe confirms
            # the group is not served; a served group or an unusable probe
            # is a failure.
            typeset _mcGroupState=""
            _mcGroupState="$(ApiEndpointState "/apis/cluster.open-cluster-management.io")"
            case "${_mcGroupState}" in
                absent)
                    : "SKIP: managedclusters API group not served by this cluster"
                    AddResult "acm-connectivity" "skip" "managedclusters API group not served by this cluster"
                    return
                    ;;
                served)
                    AddResult "acm-connectivity" "fail" "ManagedClusters lookup failed although the API group is served (partial discovery?): $(head -c 300 "${_opp_smoke_tmp}/mc.err")"
                    return
                    ;;
                *)
                    AddResult "acm-connectivity" "fail" "Failed to query ManagedClusters and could not confirm the API group state"
                    return
                    ;;
            esac
        fi
        AddResult "acm-connectivity" "fail" "Failed to query ManagedClusters"
        return
    fi

    if [[ "${mcCount}" -eq 0 ]]; then
        : "SKIP: No ManagedCluster resources found"
        AddResult "acm-connectivity" "skip" "No ManagedCluster resources found"
        return
    fi

    typeset mcProblems=""
    if ! mcProblems="$(oc get managedclusters -o json | jq -r '
        .items[]
        | select(
            (.status.conditions // [] | map(select(.type=="ManagedClusterConditionAvailable")) | first | .status) != "True"
        )
        | .metadata.name
    ')"; then
        AddResult "acm-connectivity" "fail" "Failed to query ManagedCluster conditions"
        return
    fi

    if [[ -n "${mcProblems}" ]]; then
        failMsg="ManagedClusters not available: ${mcProblems//$'\n'/, }"
        : "FAIL: ${failMsg}"
    else
        : "PASS: All ManagedClusters available"
    fi

    if [[ -z "${failMsg}" ]]; then
        AddResult "acm-connectivity" "pass"
    else
        AddResult "acm-connectivity" "fail" "${failMsg}"
    fi
}

# ---------------------------------------------------------------------------
# Test 4: acs-sensors
# ---------------------------------------------------------------------------

TestAcsSensors() {
    echo ">>> PHASE: Test — acs-sensors"
    if [[ "${IGNORE_SECONDARY_POLICIES:-false}" == "true" ]]; then
        echo "SKIP: acs-sensors check (IGNORE_SECONDARY_POLICIES=true)"
        echo "acs-sensors" >> "${ARTIFACT_DIR}/skipped-policies.json" 2>/dev/null || true
        AddResult "acs-sensors" "skip" "Skipped (IGNORE_SECONDARY_POLICIES=true)"
        return 0
    fi
    typeset failMsg=""

    # Check SecuredCluster CR status first. A resource type the API server
    # does not serve is a skip; the jq array + `first` form keeps the query
    # pipefail-safe (INTEROP-9670).
    typeset scStatus=""
    if ! scStatus="$(oc get securedclusters.platform.stackrox.io --all-namespaces -o json 2>"${_opp_smoke_tmp}/sc.err" | jq -r '
        [ .items[]
          | "\(.metadata.namespace)/\(.metadata.name)/\(.status.conditions // [] | map(select(.type=="Deployed" or .type=="Initialized")) | map(.status) | join(","))" ]
        | first // empty
    ')"; then
        if grep -q "the server doesn't have a resource type" "${_opp_smoke_tmp}/sc.err"; then
            # Same rule as the managedclusters branch above: the
            # resource-type message can come from partial discovery while
            # the CRD-backed group is served. Skip only on a confirmed
            # absent group endpoint; served or unknown is a failure.
            typeset _scGroupState=""
            _scGroupState="$(ApiEndpointState "/apis/platform.stackrox.io")"
            case "${_scGroupState}" in
                absent)
                    : "SKIP: securedclusters API group not served by this cluster"
                    AddResult "acs-sensors" "skip" "securedclusters API group not served by this cluster"
                    return
                    ;;
                served)
                    AddResult "acs-sensors" "fail" "SecuredCluster lookup failed although the API group is served (partial discovery?): $(head -c 300 "${_opp_smoke_tmp}/sc.err")"
                    return
                    ;;
                *)
                    AddResult "acs-sensors" "fail" "Failed to query SecuredCluster resources and could not confirm the API group state"
                    return
                    ;;
            esac
        fi
        AddResult "acs-sensors" "fail" "Failed to query SecuredCluster resources"
        return
    fi

    if [[ -n "${scStatus}" ]]; then
        typeset scNs="" scName="" scConds=""
        scNs="$(echo "${scStatus}" | cut -d/ -f1)"
        scName="$(echo "${scStatus}" | cut -d/ -f2)"
        scConds="$(echo "${scStatus}" | cut -d/ -f3)"
        : "SecuredCluster ${scName} in ${scNs}: conditions=${scConds}"

        # Verify sensor pods are Running in the SecuredCluster namespace.
        # A failed query is classified separately from an empty list: the
        # previous `|| true` collapsed an API error and a genuinely empty
        # result into the same "No sensor pods found" verdict, which is the
        # masked failure the SecuredCluster query above already avoids.
        typeset sensorStatus=""
        if ! sensorStatus="$(oc get pods -n "${scNs}" -l app=sensor -o json 2>"${_opp_smoke_tmp}/sensor.err" | jq -r '
            .items[] | "\(.metadata.name):\(.status.phase)"
        ')"; then
            if grep -q "the server doesn't have a resource type" "${_opp_smoke_tmp}/sensor.err"; then
                # Confirm absence with the direct core-API probe (the same
                # rule as the two branches above): the old
                # `oc api-resources` confirmation shared discovery with the
                # failing lookup, so a partial discovery result could skip
                # the sensor check while pods are served.
                typeset _coreState=""
                _coreState="$(ApiEndpointState "/api/v1")"
                case "${_coreState}" in
                    absent)
                        AddResult "acs-sensors" "skip" "pods resource not served by this cluster"
                        return
                        ;;
                    served)
                        AddResult "acs-sensors" "fail" "Failed to query sensor pods in ${scNs} although the core API is served (partial discovery?): $(head -c 300 "${_opp_smoke_tmp}/sensor.err")"
                        return
                        ;;
                    *)
                        AddResult "acs-sensors" "fail" "Failed to query sensor pods in ${scNs} and could not confirm the core API state"
                        return
                        ;;
                esac
            fi
            AddResult "acs-sensors" "fail" "Failed to query sensor pods in ${scNs}"
            return
        fi

        if [[ -z "${sensorStatus}" ]]; then
            failMsg="No sensor pods found in ${scNs}"
            : "FAIL: ${failMsg}"
        else
            typeset badSensors=""
            badSensors="$(echo "${sensorStatus}" | grep -v ':Running$' || true)"
            if [[ -n "${badSensors}" ]]; then
                failMsg="Sensor pods not running: ${badSensors//$'\n'/, }"
                : "FAIL: ${failMsg}"
            else
                : "PASS: Sensor pods running in ${scNs}"
            fi
        fi
    else
        # No SecuredCluster CR; check if ACS operator is even installed
        typeset acsCsv=""
        typeset -i _acsCsvRc=0
        # Same identity rule as the opp-operators CSV match above: the exact
        # package or the package plus a dot-delimited suffix, so a CSV such as
        # rhacs-operator-canary does not read as the ACS operator.
        acsCsv="$(oc get csv --all-namespaces -o json 2>"${_opp_smoke_tmp}/acs-csv.err" | jq -r '
            [ .items[] | select(.metadata.name == "rhacs-operator" or (.metadata.name | startswith("rhacs-operator."))) | .metadata.name ] | first // empty
        ')" || _acsCsvRc=$?
        if (( _acsCsvRc != 0 )); then
            if grep -q "the server doesn't have a resource type" "${_opp_smoke_tmp}/acs-csv.err" 2>/dev/null; then
                : "SKIP: csvs CRD not served"
                AddResult "acs-sensors" "skip" "csvs CRD not served by this cluster"
                return
            fi
            AddResult "acs-sensors" "fail" "Failed to query CSVs for ACS operator"
            return
        fi
        if [[ -z "${acsCsv}" ]]; then
            : "SKIP: ACS operator not installed"
            AddResult "acs-sensors" "skip" "ACS operator not installed"
            return
        fi

        # ACS operator installed but no SecuredCluster CR
        : "SKIP: ACS operator installed but no SecuredCluster CR found"
        AddResult "acs-sensors" "skip" "ACS operator installed but no SecuredCluster CR found"
        return
    fi

    if [[ -z "${failMsg}" ]]; then
        AddResult "acs-sensors" "pass"
    else
        AddResult "acs-sensors" "fail" "${failMsg}"
    fi
}

# ---------------------------------------------------------------------------
# Test 5: quay-pull
# ---------------------------------------------------------------------------

TestQuayPull() {
    echo ">>> PHASE: Test — quay-pull"
    if [[ "${IGNORE_SECONDARY_POLICIES:-false}" == "true" ]]; then
        echo "SKIP: quay-pull check (IGNORE_SECONDARY_POLICIES=true)"
        echo "quay-pull" >> "${ARTIFACT_DIR}/skipped-policies.json" 2>/dev/null || true
        AddResult "quay-pull" "skip" "Skipped (IGNORE_SECONDARY_POLICIES=true)"
        return 0
    fi
    typeset failMsg=""

    # Find the Quay registry route
    typeset quayRoute=""
    set +x  # suppress xtrace — route hostnames are sensitive
    if ! quayRoute="$(oc get routes --all-namespaces -o json | jq -r '
        [ .items[]
          | select(.metadata.name | test("quay"; "i"))
          | select(.spec.host | test("quay"; "i"))
          | .spec.host ]
        | first // empty
    ')"; then
        : "Route query failed, trying QuayRegistry CR..."
    fi
    set -x

    if [[ -z "${quayRoute}" ]]; then
        # Try looking for QuayRegistry CR to find the route
        set +x  # suppress xtrace — registry endpoint URLs are sensitive
        if ! quayRoute="$(oc get quayregistries.quay.redhat.com --all-namespaces -o json 2>"${_opp_smoke_tmp}/qr.err" | jq -r '
            .items[0].status.registryEndpoint // empty
        ' | sed 's|^https://||')"; then
            : "QuayRegistry CR query failed"
        fi
        set -x
    fi

    if [[ -z "${quayRoute}" ]]; then
        # Distinguish "no QuayRegistry CR deployed on this lane" (operator-
        # only install: nothing to pull - skip) from "registry deployed but
        # route missing" (genuine failure) (INTEROP-9670).
        typeset -i qrCount=0
        typeset qrJson2=""
        # PRRT_kwDOBHvUUM65RJop: use second read for reconciled endpoint after status propagation
        sleep 1
        set +x
        typeset -i qr2Rc=0
        qrJson2="$(oc get quayregistries.quay.redhat.com --all-namespaces -o json 2>"${_opp_smoke_tmp}/qr2.err")" || qr2Rc=$?
        if (( qr2Rc != 0 )); then
            if grep -q "the server doesn't have a resource type" "${_opp_smoke_tmp}/qr2.err" 2>/dev/null; then
                typeset _qrConfirmOut=""
                typeset -i _qrConfirmRc=0
                _qrConfirmOut="$(oc api-resources --api-group=quay.redhat.com -o name 2>&1)" || _qrConfirmRc=$?
                if (( _qrConfirmRc != 0 )); then
                    set -x
                    AddResult "quay-pull" "fail" "Failed to query QuayRegistry resources: $(cat "${_opp_smoke_tmp}/qr2.err")"
                    return
                fi
                if printf '%s' "${_qrConfirmOut}" | grep -qw "quayregistries"; then
                    set -x
                    AddResult "quay-pull" "fail" "Failed to query QuayRegistry resources: $(cat "${_opp_smoke_tmp}/qr2.err")"
                    return
                fi
                qrJson2='{"items":[]}'
                qrCount=0
            else
                set -x
                AddResult "quay-pull" "fail" "Failed to query QuayRegistry resources"
                return
            fi
        elif ! qrCount="$(printf '%s' "${qrJson2}" | jq '.items | length')"; then
            set -x
            AddResult "quay-pull" "fail" "Failed to query QuayRegistry resources"
            return
        fi

        # Re-extract endpoint from the same snapshot to keep endpoint and presence consistent (PRRT 4622731202)
        typeset freshEndpoint=""
        freshEndpoint="$(printf '%s' "${qrJson2}" | jq -r '.items[0].status.registryEndpoint // empty' 2>/dev/null | sed 's|^https://||')" || freshEndpoint=""
        set +x  # suppress xtrace: the registry hostname is sensitive
        if [[ -n "${freshEndpoint}" ]]; then
            quayRoute="${freshEndpoint}"
        fi
        set -x
        if [[ -z "${quayRoute}" ]]; then
            if (( qrCount == 0 )); then
                # Check if Quay operator is even installed
                typeset quayCsv=""
                # Same identity rule as the opp-operators CSV match above.
                if ! quayCsv="$(oc get csv --all-namespaces -o json | jq -r '
                [ .items[] | select(.metadata.name == "quay-operator" or (.metadata.name | startswith("quay-operator."))) | .metadata.name ] | first // empty
            ')"; then
                    AddResult "quay-pull" "fail" "Failed to query CSVs for Quay operator"
                    return
                fi

                if [[ -z "${quayCsv}" ]]; then
                    : "SKIP: Quay operator not installed"
                    AddResult "quay-pull" "skip" "Quay operator not installed"
                    return
                fi

                failMsg="Quay operator installed but no QuayRegistry CR deployed on this lane"
                : "SKIP: ${failMsg}"
                AddResult "quay-pull" "skip" "${failMsg}"
                return
            fi

            failMsg="QuayRegistry present but no registry route found"
            : "FAIL: ${failMsg}"
            AddResult "quay-pull" "fail" "${failMsg}"
            return
        fi
    fi

    if [[ -z "${quayRoute}" ]]; then
        failMsg="QuayRegistry present but no registry route found"
        : "FAIL: ${failMsg}"
        AddResult "quay-pull" "fail" "${failMsg}"
        return
    fi

    : "Found Quay registry route"

    # Attempt to pull the Quay health endpoint (API check instead of image pull
    # since we may not have registry credentials configured)
    typeset httpCode=""
    set +x  # suppress xtrace — URL contains route hostname
    if ! httpCode="$(curl -sk -o /dev/null -w '%{http_code}' "https://${quayRoute}/api/v1/discovery" --max-time 30)"; then
        httpCode=""
    fi
    set -x

    if [[ "${httpCode}" =~ ^(200|401|403)$ ]]; then
        : "PASS: Quay registry responding (HTTP ${httpCode})"
    else
        failMsg="Quay registry unreachable (HTTP ${httpCode:-timeout})"
        : "FAIL: ${failMsg}"
    fi

    if [[ -z "${failMsg}" ]]; then
        AddResult "quay-pull" "pass"
    else
        AddResult "quay-pull" "fail" "${failMsg}"
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

Main() {
    if [[ -f "${SHARED_DIR}/kubeconfig" ]]; then
        export KUBECONFIG="${SHARED_DIR}/kubeconfig"
    fi

    echo ">>> PHASE: OPP Smoke Tests starting"
    : "Operators: ${INTEROP__OPP__SMOKE__OPERATORS}"
    : "Settle window: ${INTEROP__OPP__SMOKE__SETTLE_SECONDS}s"
    : "Artifacts dir: ${ARTIFACT_DIR}"

    TestClusterHealth      || true
    TestOppOperators       || true
    TestAcmConnectivity    || true
    TestAcsSensors         || true
    TestQuayPull           || true

    WriteJunit

    # Determine overall result
    typeset -i hasAnyFail=0
    for r in "${tcResultsArr[@]}"; do
        if [[ "${r}" == "fail" ]]; then
            hasAnyFail=1
            break
        fi
    done

    if (( hasAnyFail )); then
        : "OPP Smoke Tests: SOME TESTS FAILED"
        exit 1
    fi

    : "OPP Smoke Tests: ALL PASSED"
    exit 0
}

Main "$@"
