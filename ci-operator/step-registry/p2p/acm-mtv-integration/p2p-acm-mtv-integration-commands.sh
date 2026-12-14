#!/bin/bash
#
# Enable the ACM MultiClusterHub cnv-mtv-integrations component so ACM owns the MTV lifecycle:
# the mtv-operator add-on installs MTV on the hub (local-cluster) through an OperatorPolicy and
# a ForkliftController with feature_ocp_live_migration enabled; the mtv-integrations controller
# registers labeled managed clusters as MTV Providers and validates Plans with an admission webhook.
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

typeset mchNs="" mchName="" localCluster=""
typeset -i waitTimeoutSeconds=0

# Temp file accumulating tab-separated JUnit records (PASS/FAIL\tname\telapsed\t[msg]).
typeset -r junitFile="${TMPDIR:-/tmp}/acm-mtv-integration-junit-$$.tsv"
: > "${junitFile}"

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

# DumpDiagnosticsOnExit — best-effort diagnostics dump on script exit.
function DumpDiagnosticsOnExit () {
    DumpDiagnostics
}
trap DumpDiagnosticsOnExit EXIT

# ParseDurationSeconds — convert an oc-style duration (e.g. 2h, 15m, 90s, 1h30m, 1h0m0s) to seconds.
function ParseDurationSeconds () {
    typeset duration="${1:?}"; (($#)) && shift
    if [[ ! "${duration}" =~ ^(([0-9]+)h)?(([0-9]+)m)?(([0-9]+)s)?$ || -z "${duration}" ]]; then
        printf 'ERROR: unrecognised duration %s\n' "${duration}" >&2
        return 1
    fi
    printf '%d' $(( ${BASH_REMATCH[2]:-0} * 3600 + ${BASH_REMATCH[4]:-0} * 60 + ${BASH_REMATCH[6]:-0} ))
}

# ResolveMultiClusterHub — locate the single MultiClusterHub and the hub's self-managed cluster.
function ResolveMultiClusterHub () {
    typeset -a mchRefsArr=()
    mapfile -t mchRefsArr < <(oc get multiclusterhub -A \
        -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}')
    (( ${#mchRefsArr[@]} == 1 ))
    read -r mchNs mchName <<<"${mchRefsArr[0]}"
    [[ -n "${mchNs}" && -n "${mchName}" ]]

    localCluster="$(oc get managedcluster -l local-cluster=true \
        -o jsonpath='{.items[0].metadata.name}')"
    [[ -n "${localCluster}" ]]
}

# EnableMchComponents — set spec.overrides.components[name].enabled=true for each argument,
# preserving other entries.
function EnableMchComponents () {
    (($#))
    typeset components

    components="$(oc -n "${mchNs}" get "multiclusterhub/${mchName}" -o json |
        jq -c --args '
            reduce $ARGS.positional[] as $c ((.spec.overrides.components // []);
                if any(.[]; .name == $c)
                then map(if .name == $c then .enabled = true else . end)
                else . + [{"name": $c, "enabled": true}]
                end)' "$@")"

    oc -n "${mchNs}" patch "multiclusterhub/${mchName}" --type merge \
        -p "$(jq -cn --argjson comps "${components}" '{"spec": {"overrides": {"components": $comps}}}')"
}

# WaitMchRunning — MultiClusterHub must settle back to Running after the component change.
function WaitMchRunning () {
    oc -n "${mchNs}" wait "multiclusterhub/${mchName}" \
        --for=jsonpath='{.status.phase}'=Running --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
}

# WaitMtvAddonAvailable — the mtv-operator add-on is placed on local-cluster only.
# Available alone is not enough for ACM-52359 (can be True while ManifestApplied=False).
function WaitMtvAddonAvailable () {
    oc wait clustermanagementaddon/mtv-operator --for=create --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
    oc -n "${localCluster}" wait managedclusteraddon/mtv-operator --for=create \
        --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
    oc -n "${localCluster}" wait managedclusteraddon/mtv-operator --for=condition=Available \
        --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
}

# MtvAddonManifestAppliedStatus — print ManifestApplied status (True/False/empty).
function MtvAddonManifestAppliedStatus () {
    OcWithRedactedStderr oc -n "${localCluster}" get managedclusteraddon/mtv-operator \
        -o jsonpath='{.status.conditions[?(@.type=="ManifestApplied")].status}' || true
}

# DumpMtvAddonManifestAppliedFailure — print ACM-52359 fingerprint + ManifestWork denials.
function DumpMtvAddonManifestAppliedFailure () {
    typeset status reason message
    status="$(MtvAddonManifestAppliedStatus)"
    reason="$(OcWithRedactedStderr oc -n "${localCluster}" get managedclusteraddon/mtv-operator \
        -o jsonpath='{.status.conditions[?(@.type=="ManifestApplied")].reason}' || true)"
    message="$(OcWithRedactedStderr oc -n "${localCluster}" get managedclusteraddon/mtv-operator \
        -o jsonpath='{.status.conditions[?(@.type=="ManifestApplied")].message}' || true)"
    printf 'ERROR: mtv-operator ManifestApplied=%s reason=%s (ACM-52359: MTV add-on fails to apply ForkliftController due to missing work-agent RBAC). message=%s\n' \
        "${status:-unknown}" "${reason:-}" "${message:-}" >&2
    oc -n "${localCluster}" get manifestwork -o wide >&2 || true
    OcWithRedactedStderr oc -n "${localCluster}" get manifestwork -o json |
        jq -r --arg addon mtv-operator '
            .items[]
            | select(.metadata.name | test($addon; "i"))
            | . as $mw
            | ($mw.status.resourceStatus.manifests // [])[]
            | select((.conditions // [])[]? | .type == "Applied" and .status == "False")
            | "ManifestWork \($mw.metadata.name) resource=\(.resourceMeta.group)/\(.resourceMeta.version)/\(.resourceMeta.kind) \(.resourceMeta.name // "") Applied=False: \((.conditions[] | select(.type=="Applied")).message // "")"
        ' >&2 || true
}

# WaitMtvAddonManifestApplied — ACM-52359 gate: work-agent must apply add-on manifests
# (including ForkliftController). Available=True with ManifestApplied=False is a known failure mode.
function WaitMtvAddonManifestApplied () {
    typeset -i deadline
    typeset status=""
    deadline=$(( SECONDS + waitTimeoutSeconds ))

    while (( SECONDS < deadline )); do
        status="$(MtvAddonManifestAppliedStatus)"
        if [[ "${status}" == "True" ]]; then
            return 0
        fi
        sleep 10
    done

    DumpMtvAddonManifestAppliedFailure
    return 1
}

# WaitForkliftController — ACM-applied ForkliftController reconciled with CCLM enabled.
function WaitForkliftController () {
    oc wait crd/forkliftcontrollers.forklift.konveyor.io --for=create --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
    oc wait crd/forkliftcontrollers.forklift.konveyor.io --for=condition=Established \
        --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
    oc -n "${MTV__INSTALL_NAMESPACE}" wait "forkliftcontroller/${MTV__FORKLIFT_CONTROLLER_NAME}" \
        --for=create --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
    oc -n "${MTV__INSTALL_NAMESPACE}" wait "deployment/${MTV__FORKLIFT_CONTROLLER_NAME}" \
        --for=create --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
    oc -n "${MTV__INSTALL_NAMESPACE}" wait "deployment/${MTV__FORKLIFT_CONTROLLER_NAME}" \
        --for=condition=Available --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"

    typeset gate
    gate="$(oc -n "${MTV__INSTALL_NAMESPACE}" get "forkliftcontroller/${MTV__FORKLIFT_CONTROLLER_NAME}" \
        -o jsonpath='{.spec.feature_ocp_live_migration}')"
    [[ "${gate}" == "true" ]] || {
        printf 'ERROR: ACM ForkliftController feature_ocp_live_migration=%s (expected true)\n' "${gate}" >&2
        return 1
    }
}

# WaitControllerLiveMigrationEnv — forklift-controller pod template must carry FEATURE_OCP_LIVE_MIGRATION=true.
function WaitControllerLiveMigrationEnv () {
    typeset -i deadline
    typeset envVal=""
    deadline=$(( SECONDS + waitTimeoutSeconds ))

    while (( SECONDS < deadline )); do
        envVal="$(oc -n "${MTV__INSTALL_NAMESPACE}" get "deployment/${MTV__FORKLIFT_CONTROLLER_NAME}" \
            -o jsonpath='{.spec.template.spec.containers[*].env[?(@.name=="FEATURE_OCP_LIVE_MIGRATION")].value}' \
            || true)"
        if [[ "${envVal}" == "true" ]]; then
            oc -n "${MTV__INSTALL_NAMESPACE}" rollout status "deployment/${MTV__FORKLIFT_CONTROLLER_NAME}" \
                --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
            return 0
        fi
        sleep 10
    done
    printf 'ERROR: FEATURE_OCP_LIVE_MIGRATION not true on %s\n' "${MTV__FORKLIFT_CONTROLLER_NAME}" >&2
    return 1
}

# WaitPlanWebhookServing — the Plan webhook is failurePolicy=Fail, so Plans cannot be created
# until its service has ready endpoints.
function WaitPlanWebhookServing () {
    typeset -i deadline
    typeset svcNs ready=""
    deadline=$(( SECONDS + waitTimeoutSeconds ))

    oc wait "validatingwebhookconfiguration/${MTV__PLAN_WEBHOOK_CONFIG_NAME}" --for=create \
        --timeout="${P2P__ACM__MTV_WAIT_TIMEOUT}"
    svcNs="$(oc get "validatingwebhookconfiguration/${MTV__PLAN_WEBHOOK_CONFIG_NAME}" \
        -o jsonpath='{.webhooks[0].clientConfig.service.namespace}')"
    [[ -n "${svcNs}" ]]

    while (( SECONDS < deadline )); do
        ready="$(oc -n "${svcNs}" get endpointslice \
            -l "kubernetes.io/service-name=${MTV__PLAN_WEBHOOK_SERVICE_NAME}" -o json |
            jq -r '[.items[].endpoints[]? | select(.conditions.ready == true)] | length' || true)"
        [[ "${ready}" =~ ^[1-9][0-9]*$ ]] && return 0
        sleep 10
    done
    printf 'ERROR: %s has no ready endpoints in %s\n' "${MTV__PLAN_WEBHOOK_SERVICE_NAME}" "${svcNs}" >&2
    return 1
}

# DumpDiagnostics — MCH, add-on, and MTV state to ARTIFACT_DIR (best-effort).
# ARTIFACT_DIR is public: write allowlisted status fields only, never raw objects.
function DumpDiagnostics () {
    [[ -n "${ARTIFACT_DIR}" ]] || return 0
    typeset diagDir="${ARTIFACT_DIR}/acm-mtv-integration-diagnostics"
    mkdir -p "${diagDir}"
    [[ -n "${mchNs}" ]] && oc -n "${mchNs}" get "multiclusterhub/${mchName}" -o json |
        jq '{components: .spec.overrides.components, phase: .status.phase,
             conditions: [.status.conditions[]? | {type, status, reason, message}]}' \
        > "${diagDir}/multiclusterhub-status.json" 2>&1 || true
    oc get clustermanagementaddon > "${diagDir}/clustermanagementaddons.txt" 2>&1 || true
    [[ -n "${localCluster}" ]] && oc -n "${localCluster}" get managedclusteraddon -o json |
        jq '[.items[] | {name: .metadata.name,
             conditions: [.status.conditions[]? | {type, status, reason, message}]}]' \
        > "${diagDir}/local-cluster-addons-status.json" 2>&1 || true
    [[ -n "${localCluster}" ]] && OcWithRedactedStderr oc -n "${localCluster}" get manifestwork -o json |
        jq --arg addon mtv-operator '
            [.items[]
             | select(.metadata.name | test($addon; "i"))
             | {name: .metadata.name,
                conditions: [.status.conditions[]? | {type, status, reason, message}],
                failedManifests: [
                    (.status.resourceStatus.manifests // [])[]
                    | select((.conditions // [])[]? | .type == "Applied" and .status == "False")
                    | {gvk: "\(.resourceMeta.group)/\(.resourceMeta.version)/\(.resourceMeta.kind)",
                       name: (.resourceMeta.name // ""),
                       namespace: (.resourceMeta.namespace // ""),
                       message: ((.conditions[] | select(.type=="Applied")).message // "")}
                ]}]' \
        > "${diagDir}/mtv-manifestworks-status.json" 2>&1 || true
    oc get operatorpolicy -A > "${diagDir}/operatorpolicies.txt" 2>&1 || true
    oc -n "${MTV__INSTALL_NAMESPACE}" get subscription,csv,forkliftcontroller,deploy,pods \
        > "${diagDir}/mtv-install-namespace.txt" 2>&1 || true
}

# JStep — run a function, append PASS/FAIL record to junitFile.
# On failure, exit the enclosing subshell so later JSteps do not run.
# Use --allow-fail to record FAIL and continue (return 0) only for non-product soft probes.
# ACM-52359 ManifestApplied is a hard fail (no workaround).
function JStep () {
    typeset isFailAllowed=false
    if [[ "${1:-}" == '--allow-fail' ]]; then
        isFailAllowed=true
        shift
    fi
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
    printf 'FAIL\t%s\t%d\tFailed (rc=%d); see diagnostics in acm-mtv-integration-diagnostics/\n' \
        "${name}" "${elapsed}" "${rc}" >> "${junitFile}"
    if [[ "${isFailAllowed}" == 'true' ]]; then
        return 0
    fi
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

# WriteJunit — emit JUnit XML from accumulated junitFile records.
function WriteJunit () {
    [[ -n "${ARTIFACT_DIR}" ]] || return 0
    [[ -f "${junitFile}" ]] || return 0

    typeset xmlFile="${ARTIFACT_DIR}/junit_cclm_acm_mtv_integration.xml"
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
        typeset suiteName="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}cclm-acm-mtv-integration"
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

# EnableAndWaitMch — enable MTV MCH components then wait Running.
function EnableAndWaitMch () {
    typeset -a mchComponentsArr=()
    read -r -a mchComponentsArr <<<"${MTV__MCH_COMPONENTS}"
    EnableMchComponents "${mchComponentsArr[@]}"
    WaitMchRunning
}

waitTimeoutSeconds="$(ParseDurationSeconds "${P2P__ACM__MTV_WAIT_TIMEOUT}")"
ResolveMultiClusterHub

typeset -i stepRc=0
# Not `( ... ) || rc=$?`: the LHS of || runs with errexit disabled.
set +e
(
    set -e
    JStep "MCH: cnv-mtv-integrations Running" EnableAndWaitMch
    JStep "Add-on: mtv-operator Available" WaitMtvAddonAvailable

    # ACM-52359: hard-fail immediately when ManifestApplied is not True (no RBAC workaround).
    JStep "Add-on: mtv-operator ManifestApplied (ACM-52359)" WaitMtvAddonManifestApplied

    JStep "ForkliftController: created with CCLM gate" WaitForkliftController
    JStep "ForkliftController: FEATURE_OCP_LIVE_MIGRATION env" WaitControllerLiveMigrationEnv
    JStep "Plan webhook: ready endpoints" WaitPlanWebhookServing
    true
)
stepRc=$?
set -e

# Always write JUnit XML — on success and on failure.
WriteJunit

if [[ -n "${ARTIFACT_DIR}" ]]; then
    oc -n "${MTV__INSTALL_NAMESPACE}" get csv,forkliftcontroller \
        > "${ARTIFACT_DIR}/acm-mtv-integration-status.txt" 2>&1 || true
fi

if (( stepRc != 0 )); then
    exit "${stepRc}"
fi
true
