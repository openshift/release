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

# NOTE: UPGRADE_TIMEOUT, POLL_INTERVAL, STALL_WINDOW, OPP_OPERATORS are set via step config YAML
# (naming deviates from OPP__ convention)
UPGRADE_TIMEOUT="${UPGRADE_TIMEOUT:-130}"
POLL_INTERVAL="${POLL_INTERVAL:-60}"
STALL_WINDOW="${STALL_WINDOW:-10}"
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

typeset -i exitCode=0
typeset upgradeTarget=""
typeset targetVersion=""
typeset -i targetMinorVersion=0
typeset sourceVersion=""
typeset -i sourceMinorVersion=0
typeset isForceUpdate="false"

# ---------------------------------------------------------------------------
# OPP operator pod readiness predicate (INTEROP-9672).
#
# Single-shot CVO upgrade artifacts -- installer-N / installer-N-retry-N pods
# -- exit (often to Error) once their upgrade batch completes and are not OPP
# operator workload. They must not count against readiness: the 5.0 and 5.1
# upgrade lanes failed ValidateOppOperators on exactly these pods while CVO,
# ClusterOperators and MachineConfigPools were all healthy.
#
# The exclusion is keyed to the CVO artifacts' structural naming - a numeric
# batch id, an optional -retry-N, and the node hostname (installer-N
# [-retry-N]-ip-<host>) - NOT to the bare installer-/bootstrap- prefix: a
# genuinely failing OPP pod that merely starts with those words (e.g.
# installer-quay-helper) must stay visible to readiness. Bootstrap pods
# follow the same tightened shape when they carry it; a bootstrap-named pod
# without the hostname suffix stays visible.
# ---------------------------------------------------------------------------
function NotReadyOppPods () {
    # $1: `oc get pods --no-headers` output; prints the not-ready lines.
    #
    # `oc get pods --no-headers` columns: NAME READY STATUS RESTARTS AGE.
    # The decision is made from those columns, never from a row-wide word
    # match: STATUS `Running` alone does not mean ready, so a pod whose READY
    # count is short (0/1 with a failing readiness probe, 1/2 with a
    # crash-looping sidecar) must stay visible to the readiness check.
    # Completed/Succeeded rows are terminated work, not failure.
    # The CVO single-shot artifact exclusions (installer-N, bootstrap-N,
    # optional -retry-N, -ip-<node hostname>) are name-column only.
    awk '
        $1 ~ /^installer-[0-9]+(-retry-[0-9]+)?-ip-/ { next }
        $1 ~ /^bootstrap-[0-9]+(-retry-[0-9]+)?-ip-/ { next }
        $3 == "Completed" || $3 == "Succeeded" { next }
        $3 == "Running" && split($2, ready, "/") == 2 \
            && ready[1] + 0 == ready[2] + 0 && ready[2] + 0 > 0 { next }
        { print }
    ' <<< "$1"
}

# --- Offline predicate self-test (phase 0) ----------------------------------
# Pins the readiness predicate on fixtures so a later edit that changes the
# step semantics reports a FATAL log line and a failing JUnit row instead of
# silently re-reding or re-greening lanes. The installer/bootstrap lines
# reproduce the observed not-ready shape (numeric batch id, optional -retry-N,
# the -ip-<node hostname> suffix); the node hostnames are synthetic
# example.internal names, not the ones seen in those lanes, so no internal
# hostname is published here or traced below. Control lines are synthetic
# inputs too.
# shellcheck disable=SC2317  # invoked from Main
function PredicateSelfTest () {
    # BASH-3: typeset, not the non-POSIX `local` builtin, and initialised at
    # declaration so `set -u` cannot trip on a partially assigned set.
    typeset fixture='' expected='' got=''
    typeset -i failures=0

    fixture="installer-2-ip-10-0-0-11.example.internal                                 0/1   Error       0     65m
installer-2-retry-1-ip-10-0-0-11.example.internal                         0/1   Error       0     64m
installer-2-retry-2-ip-10-0-0-11.example.internal                         0/1   Error       0     63m
installer-3-ip-10-0-0-12.example.internal                                 0/1   Error       0     58m
installer-3-retry-1-ip-10-0-0-12.example.internal                         0/1   Error       0     57m
installer-3-retry-2-ip-10-0-0-12.example.internal                         0/1   Error       0     56m"
    expected=""
    got="$(NotReadyOppPods "${fixture}")"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: installer-only fixture must filter to empty; got:"
        echo "${got}"
        (( failures += 1 ))
    fi

    fixture="cluster-version-operator-864d9f7c5-abcde      1/1     Running            0     65m
bootstrap-1234567-deploy-pod                 0/1     Completed         0     58m
quay-operator-v4-9d8f7c6b5-x2k9l              0/1     CrashLoopBackOff   6     12m
rhacs-operator-controller-7f6d8b9c-pqrst      1/1     Running            0     60m
installer-3-ip-10-0-0-12.example.internal     0/1   Error       0     58m
installer-quay-helper-7c4d8e9f2-abcde         0/1     CrashLoopBackOff   3     21m
bootstrap-controller-5f8d2c6b9-pqrst          0/1     Error             2     9m"
    expected="quay-operator-v4-9d8f7c6b5-x2k9l              0/1     CrashLoopBackOff   6     12m
installer-quay-helper-7c4d8e9f2-abcde         0/1     CrashLoopBackOff   3     21m
bootstrap-controller-5f8d2c6b9-pqrst          0/1     Error             2     9m"
    got="$(NotReadyOppPods "${fixture}")"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: mixed fixture must keep the CrashLoopBackOff line and the similarly-named OPP pods; got:"
        echo "${got}"
        (( failures += 1 ))
    fi

    # Readiness case: STATUS `Running` is not proof of readiness. A pod whose
    # READY count is short (failing readiness probe, crash-looping sidecar)
    # must remain visible; only a fully ready x/y Running pod is filtered.
    fixture="rhacs-operator-controller-7f6d8b9c-k2wqz      0/1     Running     0     12m
rhacs-operator-controller-7f6d8b9c-t9m4c      1/2     Running     3     20m
rhacs-operator-controller-7f6d8b9c-r5v8d      2/2     Running     0     60m"
    expected="rhacs-operator-controller-7f6d8b9c-k2wqz      0/1     Running     0     12m
rhacs-operator-controller-7f6d8b9c-t9m4c      1/2     Running     3     20m"
    got="$(NotReadyOppPods "${fixture}")"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: partially ready Running pods must stay visible and a fully ready Running pod must be filtered; got:"
        echo "${got}"
        (( failures += 1 ))
    fi

    # Selection case: the Subscription names the CSV OLM is converging to, so the
    # superseded CSV that still reports Succeeded must not be selected.
    typeset _tab=$'\t'
    typeset _csvFixture='' _subFixture=''
    _csvFixture="$(printf 'ocm\trhacs-operator.v4.9.0\tSucceeded\nocm\trhacs-operator.v4.10.0\tInstalling')"
    _subFixture="$(printf 'ocm\trhacs-operator\trhacs-operator.v4.10.0\trhacs-operator.v4.9.0')"
    expected="rhacs-operator.v4.10.0${_tab}Installing"
    got="$(_select_target_csv 'rhacs-operator' "${_csvFixture}" "${_subFixture}")"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: subscription-selected CSV must win over superseded Succeeded; expected '${expected}' got '${got}'"
        (( failures += 1 ))
    fi

    # Cross-namespace case: the CSV listing is cluster-wide and holds a
    # same-named CSV in another namespace that reports the wrong phase. Only
    # the CSV in the Subscription's namespace may supply the phase.
    typeset _csvCross=""
    _csvCross="$(printf 'other\trhacs-operator.v4.10.0\tSucceeded\nocm\trhacs-operator.v4.10.0\tInstalling')"
    _subFixture="$(printf 'ocm\trhacs-operator\trhacs-operator.v4.10.0\trhacs-operator.v4.9.0')"
    expected="rhacs-operator.v4.10.0${_tab}Installing"
    got="$(_select_target_csv 'rhacs-operator' "${_csvCross}" "${_subFixture}")"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: a same-named CSV in another namespace must not supply the phase; expected '${expected}' got '${got}'"
        (( failures += 1 ))
    fi

    # Cross-namespace absence: the Subscription's namespace holds no such CSV,
    # so the name match elsewhere must not stand in for it.
    _csvCross="$(printf 'other\trhacs-operator.v4.10.0\tSucceeded')"
    expected="rhacs-operator.v4.10.0${_tab}TargetAbsent"
    got="$(_select_target_csv 'rhacs-operator' "${_csvCross}" "${_subFixture}")"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: a missing namespaced target must report TargetAbsent; expected '${expected}' got '${got}'"
        (( failures += 1 ))
    fi

    # Fallback case 1: no Subscription read (empty listing) keeps the prefix match.
    expected="rhacs-operator.v4.9.0${_tab}Succeeded"
    got="$(_select_target_csv 'rhacs-operator' "${_csvFixture}" '')"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: empty subscription list must fall back to prefix match; expected '${expected}' got '${got}'"
        (( failures += 1 ))
    fi

    # Named-but-absent case: the Subscription names a CSV that a successful CSV
    # listing does not hold. That is not the same as an unreadable Subscription:
    # the named CSV must be reported as TargetAbsent instead of its superseded
    # predecessor standing in for it, or the settle and the final validation
    # both accept a target OLM has not published yet.
    _subFixture="$(printf 'ocm\trhacs-operator\trhacs-operator.v4.11.9\trhacs-operator.v4.11.9')"
    expected="rhacs-operator.v4.11.9${_tab}TargetAbsent"
    got="$(_select_target_csv 'rhacs-operator' "${_csvFixture}" "${_subFixture}")"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: a named CSV absent from the listing must report TargetAbsent, not the superseded CSV; expected '${expected}' got '${got}'"
        (( failures += 1 ))
    fi

    # Fallback case 3: the CSV listing was not read (empty), so the named CSV
    # cannot be called absent: nothing is reported and both callers classify
    # the operator as unsettled.
    expected=""
    got="$(_select_target_csv 'rhacs-operator' '' "${_subFixture}")"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: an unreadable CSV listing must report nothing; expected '' got '${got}'"
        (( failures += 1 ))
    fi

    # Fallback case 4: the Subscription listing was read but holds no row for
    # this operator, so nothing names a target and the prefix match still
    # applies.
    _subFixture="$(printf 'ocm\tquay-operator\tquay-operator.v3.8.7\tquay-operator.v3.8.7')"
    expected="rhacs-operator.v4.9.0${_tab}Succeeded"
    got="$(_select_target_csv 'rhacs-operator' "${_csvFixture}" "${_subFixture}")"
    if [[ "${got}" != "${expected}" ]]; then
        echo "selftest FAIL: a Subscription naming another operator must keep the prefix match; expected '${expected}' got '${got}'"
        (( failures += 1 ))
    fi

    if (( failures > 0 )); then
        echo "FATAL: pod-readiness predicate self-test failed; step semantics are not the reviewed ones."
        return 1
    fi
    echo ">>> selftest: pod-readiness predicate OK (installer/bootstrap excluded, real failures kept, partially ready Running pods kept, subscription CSV selection OK (target present, named-but-absent TargetAbsent, cross-namespace name collision, unreadable listing, foreign Subscription))"
}

function DebugOnExit () {
    if (( exitCode != 0 )); then
        echo "### DEBUG: Upgrade failure diagnostics ###"
        if [[ -n "${targetMinorVersion:-}" ]] && (( targetMinorVersion >= 16 )); then
            echo "# oc adm upgrade status"
            env OC_ENABLE_CMD_UPGRADE_STATUS='true' oc adm upgrade status --details=all || true
        fi
        echo "# ClusterVersion YAML"
        oc get clusterversion/version -oyaml || echo "unavailable"
        echo "# MachineConfigs"
        oc get machineconfig || echo "unavailable"

        echo "# Abnormal nodes"
        typeset node=""
        for node in $(oc get node -o go-template='{{range .items}}{{$ready := ""}}{{range .status.conditions}}{{if eq .type "Ready"}}{{$ready = .status}}{{end}}{{end}}{{if ne $ready "True"}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' || true); do
            echo "### oc describe node ${node} ###"
            oc describe node "${node}" || true
        done

        echo "# Abnormal ClusterOperators"
        typeset co=""
        for co in $(oc get co -o go-template='{{range .items}}{{$avail := ""}}{{$prog := ""}}{{$deg := ""}}{{range .status.conditions}}{{if eq .type "Available"}}{{$avail = .status}}{{end}}{{if eq .type "Progressing"}}{{$prog = .status}}{{end}}{{if eq .type "Degraded"}}{{$deg = .status}}{{end}}{{end}}{{if or (ne $avail "True") (ne $prog "False") (ne $deg "False")}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' || true); do
            echo "### oc describe co ${co} ###"
            oc describe co "${co}" || true
        done

        echo "# Abnormal MachineConfigPools"
        typeset mcp=""
        for mcp in $(oc get machineconfigpools -o go-template='{{range .items}}{{$upd := ""}}{{$upting := ""}}{{$deg := ""}}{{range .status.conditions}}{{if eq .type "Updated"}}{{$upd = .status}}{{end}}{{if eq .type "Updating"}}{{$upting = .status}}{{end}}{{if eq .type "Degraded"}}{{$deg = .status}}{{end}}{{end}}{{if or (ne $upd "True") (ne $upting "False") (ne $deg "False")}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' || true); do
            echo "### oc describe mcp ${mcp} ###"
            oc describe mcp "${mcp}" || true
        done

        echo "# OPP Operator CSVs"
        oc get csv -A || echo "unavailable"
    fi
    true
}

trap '_jrc=$?; set +e; _opp_cleanup ${_jrc}; exitCode=${_jrc}; DebugOnExit' EXIT
trap 'exit 143' TERM

set +x
KUBECONFIG="" oc registry login
set -x

function ResolveTargetImage () {
    typeset image="${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE:-}"
    if [[ -z "${image}" ]]; then
        : "OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE is not set; cannot resolve upgrade target"
        exit 3
    fi
    : "Target image: ${image}"
    upgradeTarget="${image}"
    true
}

function CheckSigned () {
    typeset payload="${1:-}"; (($#)) && shift
    typeset digest="" algorithm="" hashValue=""
    typeset -i response=0 try=0 maxRetries=3
    if [[ "${payload}" =~ "@sha256:" ]]; then
        digest="$(echo "${payload}" | cut -f2 -d@)"
    else
        digest="$(oc image info "${payload}" -o jsonpath='{.digest}')"
    fi
    : "Image digest: ${digest}"
    algorithm="$(echo "${digest}" | cut -f1 -d:)"
    hashValue="$(echo "${digest}" | cut -f2 -d:)"
    while (( try < maxRetries && response != 200 )); do
        : "Signature check attempt #${try}"
        response=$(https_proxy="" HTTPS_PROXY="" curl -L --silent --output /dev/null \
            --connect-timeout 10 --max-time 30 \
            --write-out "%{http_code}" \
            "https://openshift-mirror-list.ci-systems.workers.dev/pub/openshift-v4/signatures/openshift/release/${algorithm}=${hashValue}/signature-1")
        (( try += 1 ))
        if (( response != 200 && try < maxRetries )); then
            sleep 60
        fi
    done
    if (( response == 200 )); then
        : "Image is signed"
        return 0
    else
        : "Image is not signed"
        return 1
    fi
}

function AdminAck () {
    typeset -i srcMinor="${1:-0}"; (($#)) && shift
    typeset -i tgtMinor="${1:-0}"; (($#)) && shift
    if (( srcMinor == tgtMinor )) || (( srcMinor < 8 )); then
        : "Admin ack not required (z-stream or pre-4.8)"
        return 0
    fi

    typeset gates=""
    if ! gates="$(oc -n openshift-config-managed get configmap admin-gates -o go-template='{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}' 2>&1)"; then
        if [[ "${gates}" == *"NotFound"* ]]; then
            : "No admin-gates configmap; no acks required"
            return 0
        fi
        : "Failed to query admin-gates configmap: ${gates}"
        return 1
    fi
    if [[ -z "${gates}" ]]; then
        : "admin-gates configmap exists but has no data keys"
        return 0
    fi
    : "Admin gates: ${gates}"

    if [[ ${gates} != *"ack-4.${srcMinor}"* ]]; then
        : "No acks required for source minor version ${srcMinor}"
        return 0
    fi

    : "Patching admin acks for 4.${srcMinor} -> 4.${tgtMinor}"
    typeset ack=""
    for ack in ${gates}; do
        if [[ "${ack}" == *"ack-4.${srcMinor}"* ]]; then
            : "Applying ack: ${ack}"
            oc -n openshift-config patch configmap admin-acks \
                --patch '{"data":{"'"${ack}"'": "true"}}' --type=merge
        fi
    done

    : "Waiting for admin acks to take effect (up to 5 minutes)"
    typeset -i elapsed=0
    while (( elapsed < 5 )); do
        sleep 1m
        (( elapsed += 1 ))
        typeset upgradeOutput=""
        upgradeOutput="$(oc adm upgrade 2>&1)" || true
        if [[ "${upgradeOutput}" != *"AdminAckRequired"* ]]; then
            : "Admin acks applied successfully"
            return 0
        fi
        : "Still waiting... (${elapsed}/5 min)"
    done
    : "Timed out waiting for admin acks"
    return 1
}

function UpdateCcoAnnotation () {
    typeset srcVersion="${1:-}"; (($#)) && shift
    typeset tgtVersion="${1:-}"; (($#)) && shift
    typeset -i srcMinor=0 tgtMinor=0
    srcMinor="$(echo "${srcVersion}" | cut -f2 -d.)"
    tgtMinor="$(echo "${tgtVersion}" | cut -f2 -d.)"

    if (( srcMinor == tgtMinor )) || (( srcMinor < 8 )); then
        : "CCO annotation not required (z-stream or pre-4.8)"
        return 0
    fi

    typeset ccoMode=""
    ccoMode="$(oc get cloudcredential cluster -o jsonpath='{.spec.credentialsMode}')" || true
    if [[ "${ccoMode}" != "Manual" ]]; then
        : "CCO annotation not required (mode: ${ccoMode:-default})"
        return 0
    fi

    typeset toVersion=""
    toVersion="$(echo "${tgtVersion}" | cut -f1 -d-)"
    : "Patching CCO upgradeable-to annotation: ${toVersion}"
    oc patch cloudcredential.operator.openshift.io/cluster \
        --patch '{"metadata":{"annotations": {"cloudcredential.openshift.io/upgradeable-to": "'"${toVersion}"'"}}}' \
        --type=merge

    : "Waiting for CCO annotation to take effect (up to 5 minutes)"
    typeset -i elapsed=0
    while (( elapsed < 5 )); do
        sleep 1m
        (( elapsed += 1 ))
        typeset upgradeOutput=""
        upgradeOutput="$(oc adm upgrade 2>&1)" || true
        if [[ "${upgradeOutput}" != *"MissingUpgradeableAnnotation"* ]]; then
            : "CCO annotation applied successfully"
            return 0
        fi
        : "Still waiting... (${elapsed}/5 min)"
    done
    : "Timed out waiting for CCO annotation"
    return 1
}

function InitiateUpgrade () {
    typeset isForce="${1:-}"; (($#)) && shift
    echo ">>> PHASE: Initiating upgrade"
    : "Initiating upgrade to ${upgradeTarget}"
    : "Force flag: ${isForce}"
    oc adm upgrade --to-image="${upgradeTarget}" --allow-explicit-upgrade --force="${isForce}"
    : "Upgrade command accepted at $(date '+%F %T')"

    sleep 10
    typeset progressing=""
    progressing="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}')" || true
    if [[ "${progressing}" != "True" ]]; then
        : "WARNING: CVO Progressing is not True after upgrade initiation (status: ${progressing})"
    else
        : "CVO confirmed Progressing=True"
    fi
    true
}

function MonitorUpgrade () {
    echo ">>> PHASE: Monitoring upgrade"
    typeset -i pollCount=0
    typeset -i lastProgressChange=0
    lastProgressChange=$(date +%s)

    typeset prevStatus=""
    typeset snapshotDir="${ARTIFACT_DIR:-/tmp}/upgrade-progress"
    mkdir -p "${snapshotDir}"

    : "Monitoring upgrade (timeout: ${UPGRADE_TIMEOUT}m, poll: ${POLL_INTERVAL}s)"
    : "Upgrade monitoring start: $(date '+%F %T')"
    typeset -i startTime=0 deadline=0
    startTime=$(date +%s)
    deadline=$(( startTime + UPGRADE_TIMEOUT * 60 ))

    while (( $(date +%s) < deadline )); do
        sleep "${POLL_INTERVAL}"
        (( pollCount += 1 ))

        typeset currentStatus=""
        if (( targetMinorVersion >= 16 )); then
            currentStatus="$(env OC_ENABLE_CMD_UPGRADE_STATUS=true oc adm upgrade status 2>&1 | grep -vE 'no token is currently in use|for additional description and links')" || currentStatus=""
        else
            currentStatus="$(oc adm upgrade 2>&1 | grep -vE 'Upstream is unset|Upstream: https|available channels|No updates available|^$')" || currentStatus=""
        fi
        if [[ -n "${currentStatus}" && "${currentStatus}" != "${prevStatus}" ]]; then
            : "=== Upgrade Status $(date '+%T') ==="
            echo "${currentStatus}"
            prevStatus="${currentStatus}"
            lastProgressChange=$(date +%s)
        fi

        if (( pollCount % 5 == 0 )); then
            oc get clusterversion version -o json > "${snapshotDir}/cv-$(date +%s).json" || true
        fi

        typeset avail="" progressing="" cvVersion=""
        avail="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" || continue
        progressing="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}')" || continue
        cvVersion="$(oc get clusterversion version -o jsonpath='{.status.desired.version}')" || continue

        if [[ "${avail}" == "True" && "${progressing}" == "False" && "${cvVersion}" == "${targetVersion}" ]]; then
            typeset -i endTime=0
            endTime=$(date +%s)
            : "Upgrade completed successfully at $(date '+%F %T')"
            : "Elapsed: $(( (endTime - startTime) / 60 ))m"
            return 0
        fi

        typeset -i now=0 stallSeconds=0
        now=$(date +%s)
        stallSeconds=$(( STALL_WINDOW * 60 ))
        if (( now - lastProgressChange > stallSeconds )); then
            : "WARNING: No upgrade progress change in ${STALL_WINDOW} minutes (possible stall)"
            oc get clusterversion version -o json > "${snapshotDir}/cv-stall-$(date +%s).json" || true
        fi
    done

    typeset -i endTime=0
    endTime=$(date +%s)
    : "Upgrade timed out after ${UPGRADE_TIMEOUT} minutes at $(date '+%F %T')"
    : "Elapsed: $(( (endTime - startTime) / 60 ))m"
    exit 2
}

function StabilizeCluster () {
    echo ">>> PHASE: Stabilizing cluster"
    : "Waiting for cluster stability (minimum-stable-period=5m, timeout=30m)"
    if ! oc adm wait-for-stable-cluster --minimum-stable-period=5m --timeout=30m; then
        : "Cluster stabilization failed; gathering diagnostics"
        oc get co || true
        oc get nodes || true
        oc get machineconfigpools || true
        exit 1
    fi
    : "Cluster is stable"
    true
}

function ValidatePlatformHealth () {
    echo ">>> PHASE: Validating platform health"
    echo "Validating platform health"

    typeset avail="" progressing="" degraded="" failing=""
    avail="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')"
    progressing="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}')"
    degraded="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Degraded")].status}')"
    failing="$(oc get clusterversion version -o jsonpath='{.status.conditions[?(@.type=="Failing")].status}')"
    if [[ "${avail}" != "True" || "${progressing}" != "False" ]]; then
        echo "CVO health check failed: Available=${avail} Progressing=${progressing}"
        return 1
    fi
    if [[ -n "${degraded}" && "${degraded}" != "False" ]] || [[ -n "${failing}" && "${failing}" != "False" ]]; then
        echo "CVO health check failed: Degraded=${degraded} Failing=${failing}"
        return 1
    fi
    if [[ -z "${degraded}" && -z "${failing}" ]]; then
        echo "CVO health check unjudgeable: neither Degraded nor Failing condition is published"
        return 1
    fi
    echo "CVO healthy: Available=${avail} Progressing=${progressing} Degraded=${degraded:-<absent>} Failing=${failing:-<absent>}"

    typeset unhealthyCo=""
    unhealthyCo="$(oc get co -o go-template='{{range .items}}{{$avail := ""}}{{$prog := ""}}{{$deg := ""}}{{range .status.conditions}}{{if eq .type "Available"}}{{$avail = .status}}{{end}}{{if eq .type "Progressing"}}{{$prog = .status}}{{end}}{{if eq .type "Degraded"}}{{$deg = .status}}{{end}}{{end}}{{if or (ne $avail "True") (ne $prog "False") (ne $deg "False")}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}')"
    if [[ -n "${unhealthyCo}" ]]; then
        echo "Unhealthy ClusterOperators: ${unhealthyCo}"
        return 1
    fi
    echo "All ClusterOperators healthy"

    typeset unreadyNodes=""
    unreadyNodes="$(oc get node -o go-template='{{range .items}}{{$ready := ""}}{{range .status.conditions}}{{if eq .type "Ready"}}{{$ready = .status}}{{end}}{{end}}{{if ne $ready "True"}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}')"
    if [[ -n "${unreadyNodes}" ]]; then
        echo "Not-Ready nodes: ${unreadyNodes}"
        return 1
    fi
    echo "All nodes Ready"

    typeset mcpIssues=""
    mcpIssues="$(oc get machineconfigpools -o go-template='{{range .items}}{{$upd := ""}}{{$upting := ""}}{{$deg := ""}}{{range .status.conditions}}{{if eq .type "Updated"}}{{$upd = .status}}{{end}}{{if eq .type "Updating"}}{{$upting = .status}}{{end}}{{if eq .type "Degraded"}}{{$deg = .status}}{{end}}{{end}}{{if or (ne $upd "True") (ne $upting "False") (ne $deg "False")}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}')"
    if [[ -n "${mcpIssues}" ]]; then
        echo "Unhealthy MachineConfigPools: ${mcpIssues}"
        return 1
    fi
    echo "All MachineConfigPools updated"
    true
}

# Print "<name>\t<phase>" for the CSV the operator's Subscription is converging
# to. The Subscription status.currentCSV (installedCSV as a fallback) names that
# CSV, and the Subscription's namespace names where to look for it: the CSV
# listing is cluster-wide, so the matched CSV must sit in that namespace or a
# same-named CSV elsewhere supplies the phase. A superseded CSV that still
# reports Succeeded cannot stand in for a target that is still Installing.
# When no Subscription names a CSV, or the
# Subscription listing came back empty (the read failed), the first name-prefix
# match is used, which keeps the previous behavior as a fallback. When the
# listing was read and a naming Subscription's CSV is not in the CSV listing,
# the named CSV is reported with the pseudo-phase TargetAbsent: OLM has not
# published that CSV yet, so its predecessor's Succeeded phase must not stand in
# for it. TargetAbsent is not a phase a CSV can report, so both callers treat
# the operator as unsettled. Exit status stays 0: the output is read in an
# assignment under `set -e`, where a non-zero status would abort the caller.
# shellcheck disable=SC2317  # invoked from SettleOppOperatorCsvs and ValidateOppOperators
function _select_target_csv () {
    typeset _selOp="${1}" _csvList="${2}" _subList="${3}"
    typeset _want='' _wantNs='' _hit=''
    if [[ -n "${_subList}" ]]; then
        # Namespace and CSV name travel together: the CSV listing is
        # cluster-wide, so a name-only match can select a same-named CSV from
        # another namespace and adopt its phase for this operator.
        _want="$(awk -F'\t' -v op="${_selOp}" '
            $3 != "" && index($3, op) == 1 { printf "%s\t%s", $1, $3; exit }
            $4 != "" && index($4, op) == 1 { printf "%s\t%s", $1, $4; exit }
        ' <<< "${_subList}")"
    fi
    if [[ -n "${_want}" ]]; then
        _wantNs="${_want%%$'\t'*}"
        _want="${_want#*$'\t'}"
        _hit="$(awk -F'\t' -v want="${_want}" -v wantNs="${_wantNs}" \
            '$1 == wantNs && $2 == want { printf "%s\t%s", $2, $3; exit }' <<< "${_csvList}")"
        if [[ -n "${_hit}" ]]; then
            printf '%s' "${_hit}"
            return 0
        fi
        if [[ -n "${_csvList}" ]]; then
            printf '%s\t%s' "${_want}" 'TargetAbsent'
            return 0
        fi
    fi
    awk -F'\t' -v op="${_selOp}" 'index($2, op) == 1 { printf "%s\t%s", $2, $3; exit }' <<< "${_csvList}"
}

function SettleOppOperatorCsvs () {
    # Best-effort bounded settle for the operators this step validates.
    # The previous form slept a fixed 300s unconditionally: 5 minutes of wall
    # clock on every run, including the runs where every CSV had already
    # reported a terminal phase, and it could not distinguish a converged
    # operator from one stuck mid-Replacing.  Poll the requested operators
    # only (an `oc wait --all` would block on unrelated CSVs that are
    # legitimately Replacing), require the same phase on two consecutive
    # reads, and never fail: ValidateOppOperators makes the verdict.
    typeset -i window="${1:-300}"
    typeset -i deadline=$((SECONDS + window))
    typeset -a settleOpsArr=()
    IFS=',' read -ra settleOpsArr <<< "${OPP_OPERATORS}"
    typeset -A settlePrevMap=()
    typeset -i stableCount=0
    typeset -i elapsed=0
    typeset settleCsvs='' settleSubs='' settleOp='' settlePhase='' settleObs=''
    while (( SECONDS < deadline )); do
        typeset -i _remaining=$(( deadline - SECONDS ))
        (( _remaining <= 0 )) && break
        settleCsvs="$(oc get csv -A --request-timeout="${_remaining}s" -o go-template='{{range .items}}{{.metadata.namespace}}{{"\t"}}{{.metadata.name}}{{"\t"}}{{with .status}}{{.phase}}{{end}}{{"\n"}}{{end}}' 2>/dev/null || true)"
        # Recompute the budget before the second read: the CSV listing above
        # spent part of it, so two reads must not each claim the whole window
        # and outlast the deadline the loop checks only at the top.
        _remaining=$(( deadline - SECONDS ))
        if (( _remaining <= 0 )); then
            : "Settle budget exhausted after the CSV listing; the Subscription read is skipped"
            break
        fi
        settleSubs="$(oc get subscriptions.operators.coreos.com -A --request-timeout="${_remaining}s" -o go-template='{{range .items}}{{.metadata.namespace}}{{"\t"}}{{.metadata.name}}{{"\t"}}{{with .status}}{{.currentCSV}}{{"\t"}}{{.installedCSV}}{{end}}{{"\n"}}{{end}}' 2>/dev/null || true)"
        stableCount=0
        for settleOp in "${settleOpsArr[@]}"; do
            # PRRT_kwDOBHvUUM65RJot: require consecutive identical currentCSV
            # observations (2x). The observation is the CSV name and its phase,
            # so two different matching CSVs that both report Succeeded on
            # successive reads are a name change, not a stable CSV.
            settleObs="$(_select_target_csv "${settleOp}" "${settleCsvs}" "${settleSubs}")"
            settlePhase="${settleObs#*$'\t'}"
            typeset _prevObs="${settlePrevMap[${settleOp}]:-}"
            if [[ "${_prevObs}" != "${settleObs}" ]]; then
                echo "CSV observation changed ${_prevObs:-none} -> ${settleObs:-none}, resetting consecutive" >&2
            fi
            # TargetAbsent (the Subscription names a CSV the listing does not
            # hold yet) is not terminal, so the window keeps running.
            # Only a terminal phase counts as settled: a CSV stuck in
            # Replacing/InstallReady must keep the full window (that is the
            # convergence tolerance the fixed sleep provided), while a CSV
            # already reporting Succeeded/Failed shortens the settle.
            if [[ "${settlePhase}" == "Succeeded" || "${settlePhase}" == "Failed" ]]; then
                if [[ "${_prevObs}" == "${settleObs}" ]]; then
                    (( stableCount += 1 ))
                fi
            fi
            settlePrevMap["${settleOp}"]="${settleObs}"
        done
        if (( stableCount == ${#settleOpsArr[@]} )); then
            elapsed=$(( window - (deadline - SECONDS) ))
            : "Operator CSVs stable after ${elapsed}s of the ${window}s settle window"
            # PRRT_kwDOBHvUUM65Mrko: a terminal CSV phase does not prove the
            # operator pods are Ready (Running 0/1 during a rollout), and
            # ValidateOppOperators runs straight after this window. Check the
            # same namespaces ValidateOppOperators checks, derived from the
            # CSV listing read above, with the same not-ready predicate. A
            # failed pod list keeps the window open (fail closed); the final
            # verdict stays with ValidateOppOperators.
            typeset -i _podsOk=1
            typeset _podNs='' _podList='' _notReady=''
            for _podNs in $(awk -F'\t' -v ops="${OPP_OPERATORS}" 'BEGIN{n=split(ops,arr,",")} {for(i=1;i<=n;i++) if(index($2,arr[i])==1){ns[$1]=1;break}} END{for(k in ns) print k}' <<< "${settleCsvs}"); do
                if ! _podList="$(oc get pods -n "${_podNs}" --no-headers --request-timeout=15s 2>/dev/null)"; then
                    echo "Pod list failed in ${_podNs}, continuing settle" >&2
                    _podsOk=0
                    continue
                fi
                _notReady="$(NotReadyOppPods "${_podList}")"
                if [[ -n "${_notReady}" ]]; then
                    echo "Non-ready pods in ${_podNs}, continuing settle" >&2
                    _podsOk=0
                fi
            done
            if (( _podsOk == 1 )); then
                return 0
            fi
        fi
        typeset -i _sleepFor=15
        _remaining=$(( deadline - SECONDS ))
        (( _sleepFor > _remaining )) && _sleepFor=${_remaining}
        (( _sleepFor > 0 )) && sleep "${_sleepFor}"
    done
    : "Operator CSV settle window (${window}s) expired; validating the phases as read"
    return 0
}

function ValidateOppOperators () {
    echo ">>> PHASE: Validating OPP operators"
    : "Validating OPP operator health"
    typeset -a operatorsArr=()
    IFS=',' read -ra operatorsArr <<< "${OPP_OPERATORS}"

    SettleOppOperatorCsvs 300

    typeset allCsvsJson=""
    typeset allSubsJson=""
    typeset -i failCount=0
    allCsvsJson="$(oc get csv -A --request-timeout=120s -o go-template='{{range .items}}{{.metadata.namespace}}{{"\t"}}{{.metadata.name}}{{"\t"}}{{with .status}}{{.phase}}{{end}}{{"\n"}}{{end}}' 2>/dev/null || true)" || {
        : "Failed to retrieve CSVs"
        return 1
    }
    allSubsJson="$(oc get subscriptions.operators.coreos.com -A --request-timeout=120s -o go-template='{{range .items}}{{.metadata.namespace}}{{"\t"}}{{.metadata.name}}{{"\t"}}{{with .status}}{{.currentCSV}}{{"\t"}}{{.installedCSV}}{{end}}{{"\n"}}{{end}}' 2>/dev/null || true)"

    typeset phase="" op="" targetCsv=""
    for op in "${operatorsArr[@]}"; do
        targetCsv="$(_select_target_csv "${op}" "${allCsvsJson}" "${allSubsJson}")"
        phase="${targetCsv#*$'\t'}"
        if [[ -z "${phase}" ]]; then
            : "CSV not found for operator: ${op}"
            (( failCount += 1 ))
            continue
        fi
        if [[ "${phase}" == 'TargetAbsent' ]]; then
            : "Operator ${op}: Subscription names ${targetCsv%%$'\t'*} which the CSV listing does not hold; not settled"
            (( failCount += 1 ))
            continue
        fi
        if [[ "${phase}" != "Succeeded" ]]; then
            : "Operator ${op} CSV phase: ${phase} (expected: Succeeded)"
            (( failCount += 1 ))
        else
            : "Operator ${op}: CSV phase Succeeded"
        fi
    done

    if (( failCount > 0 )); then
        : "${failCount} OPP operator(s) not healthy after upgrade"
        : "Full CSV listing:"
        echo "${allCsvsJson}"
        return 1
    fi

    : "Checking pod readiness for OPP operator namespaces"
    typeset notReady="" ns="" podList=""
    for ns in $(awk -F'\t' -v ops="${OPP_OPERATORS}" 'BEGIN{n=split(ops,arr,",")} {for(i=1;i<=n;i++) if(index($2,arr[i])==1){ns[$1]=1;break}} END{for(k in ns) print k}' <<< "${allCsvsJson}"); do
        if ! podList="$(oc get pods -n "${ns}" --no-headers)"; then
            : "Failed to list pods in ${ns}"
            (( failCount += 1 ))
            continue
        fi
        notReady="$(NotReadyOppPods "${podList}")"
        if [[ -n "${notReady}" ]]; then
            : "WARNING: Non-running pods in ${ns}:"
            echo "${notReady}"
            (( failCount += 1 ))
        else
            : "All pods healthy in ${ns}"
        fi
    done

    if (( failCount > 0 )); then
        : "${failCount} OPP operator issue(s) found after upgrade"
        return 1
    fi

    : "All OPP operators validated successfully"
    true
}

function Main () {
    echo ">>> PHASE: phase 0 - offline predicate self-test"
    # xtrace stays off around the self-test: the trace log is copied to
    # ARTIFACT_DIR when the step fails, and fixture content must not ride
    # along in it.
    set +x
    PredicateSelfTest
    set -x

    if [[ -f "${SHARED_DIR}/kubeconfig" ]]; then
        export KUBECONFIG="${SHARED_DIR}/kubeconfig"
    fi

    ResolveTargetImage

    targetVersion="$(oc adm release info "${upgradeTarget}" -o jsonpath='{.metadata.version}')"
    targetMinorVersion="$(echo "${targetVersion}" | cut -f2 -d.)"
    : "Target release: ${targetVersion} (minor: ${targetMinorVersion})"

    sourceVersion="$(oc get clusterversion version -o jsonpath='{.status.desired.version}')"
    sourceMinorVersion="$(echo "${sourceVersion}" | cut -f2 -d.)"
    : "Source release: ${sourceVersion} (minor: ${sourceMinorVersion})"

    echo ">>> PHASE: OCP upgrade starting"

    isForceUpdate="false"
    if ! CheckSigned "${upgradeTarget}"; then
        : "Target is unsigned; will use --force"
        isForceUpdate="true"
    fi

    if [[ "${isForceUpdate}" == "false" ]]; then
        AdminAck "${sourceMinorVersion}" "${targetMinorVersion}"
        UpdateCcoAnnotation "${sourceVersion}" "${targetVersion}"
    fi

    InitiateUpgrade "${isForceUpdate}"
    MonitorUpgrade
    StabilizeCluster
    ValidatePlatformHealth
    ValidateOppOperators
    : "OCP upgrade and OPP validation completed successfully"
    true
}

SUITE_NAME="${SUITE_NAME:-ocp-upgrade}"
# --- JUnit wrapper ---
# shellcheck disable=SC2317  # invoked via trap
WriteJunit() {
  typeset rc=${1:-0}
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

# Propagate the real exit code: Main exits nonzero on genuine check failure, so
# forcing exit 0 here masked it (the step rendered green while its JUnit reported failures).
trap '_jrc=$?; set +e; _opp_cleanup ${_jrc}; exitCode=${_jrc}; DebugOnExit; WriteJunit ${_jrc}; exit "${_jrc}"' EXIT
Main "$@"
