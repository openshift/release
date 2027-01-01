#!/bin/bash

set -euo pipefail; shopt -s inherit_errexit

# Read-only gate: wait until the worker MachineConfigPool has converged and
# stayed converged on one rendered configuration. Only "oc get" reaches the
# cluster; "oc config view" reads the local kubeconfig.

typeset -r poolName=worker
typeset -ri maxWaitSec=3600
typeset -ri maxIntervalSec=300
# Upper bounds for one API read; they keep a hung call from using up the step budget.
typeset -r requestTimeout=30s
typeset -r processTimeout=45s

function ToSeconds() {
    typeset value="${1}"; (($#)) && shift
    [[ "${value}" =~ ^([0-9]{1,6})([smh]?)$ ]] || return 1
    typeset -i number=$((10#${BASH_REMATCH[1]}))
    case "${BASH_REMATCH[2]}" in
        (h) echo "$((number * 3600))";;
        (m) echo "$((number * 60))";;
        (*) echo "${number}";;
    esac
}

function Fatal() {
    printf 'FATAL: %s\n' "$*" 1>&2
    exit 1
}

typeset -i waitSec intervalSec stableSamples
waitSec=$(ToSeconds "${LPC_LP_CNV__MCP__WAIT_TIMEOUT}") ||
    Fatal "LPC_LP_CNV__MCP__WAIT_TIMEOUT='${LPC_LP_CNV__MCP__WAIT_TIMEOUT}' is not <N>s, <N>m or <N>h."
intervalSec=$(ToSeconds "${LPC_LP_CNV__MCP__POLL_INTERVAL}") ||
    Fatal "LPC_LP_CNV__MCP__POLL_INTERVAL='${LPC_LP_CNV__MCP__POLL_INTERVAL}' is not <N>s, <N>m or <N>h."
[[ "${LPC_LP_CNV__MCP__STABLE_SAMPLES}" =~ ^[0-9]{1,3}$ ]] ||
    Fatal "LPC_LP_CNV__MCP__STABLE_SAMPLES='${LPC_LP_CNV__MCP__STABLE_SAMPLES}' is not an integer between 2 and 100."
stableSamples=$((10#${LPC_LP_CNV__MCP__STABLE_SAMPLES}))

((waitSec >= 1 && waitSec <= maxWaitSec)) ||
    Fatal "LPC_LP_CNV__MCP__WAIT_TIMEOUT must be between 1s and ${maxWaitSec}s (60m); got ${waitSec}s."
((intervalSec >= 1 && intervalSec <= maxIntervalSec && intervalSec <= waitSec)) ||
    Fatal "LPC_LP_CNV__MCP__POLL_INTERVAL must be between 1s and ${maxIntervalSec}s, and not above the wait timeout (${waitSec}s); got ${intervalSec}s."
((stableSamples >= 2 && stableSamples <= 100)) ||
    Fatal "LPC_LP_CNV__MCP__STABLE_SAMPLES must be between 2 and 100; got ${stableSamples}."
(((stableSamples - 1) * intervalSec < waitSec)) ||
    Fatal "${stableSamples} samples ${intervalSec}s apart cannot complete within ${waitSec}s."

# Reduce one MachineConfigPool object to the fields the gate evaluates and
# list every failed criterion. Missing or mistyped fields count as failures.
# shellcheck disable=SC2016 # jq variables, not shell expansions.
typeset -r summaryFilter='
def num: if type == "number" then . else -1 end;
def str: if type == "string" then . else "" end;
def cond($t):
    ([.status.conditions[]? | select(.type == $t)] | first // {})
    | {
        status: ((.status | str) | if . == "" then "Missing" else . end),
        reason: (.reason | str),
        message: (.message | str | .[0:300])
    };
{
    kind: (.kind | str),
    name: (.metadata.name | str),
    generation: (.metadata.generation | num),
    observedGeneration: (.status.observedGeneration | num),
    desired: (.spec.configuration.name | str),
    applied: (.status.configuration.name | str),
    machineCount: (.status.machineCount | num),
    readyMachineCount: (.status.readyMachineCount | num),
    updatedMachineCount: (.status.updatedMachineCount | num),
    unavailableMachineCount: (.status.unavailableMachineCount | num),
    degradedMachineCount: (.status.degradedMachineCount | num),
    conditions: {
        Updated: cond("Updated"),
        Updating: cond("Updating"),
        Degraded: cond("Degraded"),
        NodeDegraded: cond("NodeDegraded"),
        RenderDegraded: cond("RenderDegraded")
    }
}
| .problems = [
    (if .kind != "MachineConfigPool" or .name != $pool
        then "object is \(.kind)/\(.name), not MachineConfigPool/\($pool)" else empty end),
    (if .generation < 1 or .observedGeneration != .generation
        then "status.observedGeneration=\(.observedGeneration) does not match metadata.generation=\(.generation)" else empty end),
    (if .conditions.Updated.status != "True" then "Updated=\(.conditions.Updated.status)" else empty end),
    (if .conditions.Updating.status != "False" then "Updating=\(.conditions.Updating.status)" else empty end),
    (if .conditions.Degraded.status != "False" then "Degraded=\(.conditions.Degraded.status)" else empty end),
    (if .desired == "" then "spec.configuration.name is empty" else empty end),
    (if .applied == "" then "status.configuration.name is empty" else empty end),
    (if .desired != "" and .applied != "" and .desired != .applied
        then "desired config \(.desired) differs from applied config \(.applied)" else empty end),
    (if .machineCount < 1 then "machineCount=\(.machineCount) is not positive" else empty end),
    (if .readyMachineCount != .machineCount
        then "readyMachineCount=\(.readyMachineCount) of machineCount=\(.machineCount)" else empty end),
    (if .updatedMachineCount != .machineCount
        then "updatedMachineCount=\(.updatedMachineCount) of machineCount=\(.machineCount)" else empty end),
    (if .unavailableMachineCount != 0 then "unavailableMachineCount=\(.unavailableMachineCount)" else empty end),
    (if .degradedMachineCount != 0 then "degradedMachineCount=\(.degradedMachineCount)" else empty end)
]
| .healthy = (.problems | length == 0)
'

# One line per sample: state, applied config, log text and problems, separated
# by US (0x1f) so that empty fields survive "read".
typeset -r sampleFilter='
def orNone: if . == "" then "<none>" else . end;
[
    (if .healthy then "healthy" else "unhealthy" end),
    .applied,
    ("config=\(.applied | orNone) desired=\(.desired | orNone)"
        + " machines=\(.machineCount) ready=\(.readyMachineCount) updated=\(.updatedMachineCount)"
        + " unavailable=\(.unavailableMachineCount) degraded=\(.degradedMachineCount)"
        + " Updated=\(.conditions.Updated.status) Updating=\(.conditions.Updating.status)"
        + " Degraded=\(.conditions.Degraded.status)"),
    (.problems | join("; "))
] | join("\u001f")
'

typeset errFile
errFile=$(mktemp)
trap 'rm -f "${errFile}"' EXIT

typeset lastRaw='' lastSummary='' lastError='' lastFields=''
typeset lastGoodRaw='' lastGoodSummary=''
typeset -i lastGoodSampleNo=0 sampleNo=0 streak=0 sleepPid=0
typeset streakConfig='' redactDomain=''

# Find the cluster's base domain from the local kubeconfig (no API call) so
# that host names in it can be redacted from oc error text. Never printed.
function InitRedaction() {
    typeset server host domain
    server=$(oc config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2> /dev/null) || return 0
    host="${server#*://}"
    host="${host%%/*}"
    [[ "${host}" == \[* ]] && return 0
    host="${host%:*}"
    [[ -z "${host}" || "${host}" =~ ^[0-9.]+$ ]] && return 0
    # api.<cluster>.<base domain>: drop up to two leading labels while the rest
    # still has at least two labels.
    domain="${host}"
    [[ "${domain#*.}" == *.* ]] && domain="${domain#*.}"
    [[ "${domain#*.}" == *.* ]] && domain="${domain#*.}"
    # A single label (for example "localhost") is too generic to match safely.
    [[ "${domain}" == *.* ]] || return 0
    redactDomain=$(sed -E 's/[][\.^$*+?(){}|#\\/]/\\&/g' 0<<< "${domain}")
    true
}

# oc error text can name the API endpoint or cluster hosts; keep them out of
# the job log. Redact before truncating so that no partial host survives.
function RedactError() {
    typeset -a rules=(
        -e 's#[[:alpha:]][[:alnum:]+.-]*://[^[:space:]"]+#<redacted-url>#g'
        -e 's#\[[[:xdigit:]]*:[[:xdigit:]:.]*\](:[0-9]+)?#<redacted-host>#g'
        -e 's#([0-9]{1,3}\.){3}[0-9]{1,3}(:[0-9]+)?#<redacted-host>#g'
    )
    if [[ -n "${redactDomain}" ]]; then
        rules+=(-e "s#(^|[^[:alnum:]_.*-])([[:alnum:]_*-]+\\.)*${redactDomain}(:[0-9]+)?#\\1<redacted-host>#g")
    fi
    tr '\n' ' ' 0< "${errFile}" | sed -E "${rules[@]}" | cut -c1-400
}

# Take exactly one sample: one read of the pool, evaluated as a whole.
function TakeSample() {
    lastRaw=''; lastSummary=''; lastError=''; lastFields=''
    typeset -i rc=0
    lastRaw=$(
        timeout --kill-after=5s "${processTimeout}" \
            oc get "machineconfigpool/${poolName}" -o json --request-timeout="${requestTimeout}" 2> "${errFile}"
    ) || rc=$?
    if ((rc != 0)); then
        if ((rc == 124 || rc == 137)); then
            lastError="read timed out after ${processTimeout}"
        else
            lastError="read failed (exit ${rc}): $(RedactError)"
        fi
        return 1
    fi
    if ! lastSummary=$(jq -c --arg pool "${poolName}" "${summaryFilter}" 0<<< "${lastRaw}" 2> "${errFile}"); then
        lastSummary=''
        lastError="response is not a readable MachineConfigPool: $(RedactError)"
        return 1
    fi
    if [[ -z "${lastSummary}" || "${lastSummary}" == *$'\n'* ]]; then
        lastSummary=''
        lastError='response is not exactly one JSON document'
        return 1
    fi
    if ! lastFields=$(jq -r "${sampleFilter}" 0<<< "${lastSummary}" 2> "${errFile}"); then
        lastSummary=''
        lastFields=''
        lastError="sample could not be summarized: $(RedactError)"
        return 1
    fi
    lastGoodRaw="${lastRaw}"
    lastGoodSummary="${lastSummary}"
    lastGoodSampleNo=${sampleNo}
    true
}

function ReportNodes() {
    typeset nodes
    nodes=$(
        timeout --kill-after=5s "${processTimeout}" \
            oc get nodes -l "node-role.kubernetes.io/${poolName}" -o json --request-timeout="${requestTimeout}" 2> "${errFile}" |
        jq -r '
            def ann($k): (.metadata.annotations[("machineconfiguration.openshift.io/" + $k)] // "-");
            (["NODE", "READY", "SCHEDULABLE", "CURRENT_CONFIG", "DESIRED_CONFIG", "MCD_STATE"] | @tsv),
            (.items[] | [
                .metadata.name,
                (([.status.conditions[]? | select(.type == "Ready") | .status] | first) // "Unknown"),
                (if .spec.unschedulable then "false" else "true" end),
                ann("currentConfig"),
                ann("desiredConfig"),
                ann("state")
            ] | @tsv)
        ' 2>> "${errFile}"
    ) || {
        printf 'Worker node summary unavailable: %s\n' "$(RedactError)"
        return 0
    }
    printf 'Worker nodes:\n%s\n' "${nodes}"
    if [[ -n "${ARTIFACT_DIR:-}" ]]; then
        printf '%s\n' "${nodes}" 1> "${ARTIFACT_DIR}/mcp-${poolName}-nodes.tsv" || :
    fi
    true
}

# ReportFailure [--no-nodes] <reason>
function ReportFailure() {
    typeset queryNodes=true
    if [[ "${1:-}" == --no-nodes ]]; then
        queryNodes=false
        shift
    fi
    typeset reason="${1}"; (($#)) && shift
    printf 'FAIL: %s\n' "${reason}"
    printf 'Required %d consecutive healthy samples of one rendered config; took %d samples in %ds; streak at end: %d.\n' \
        "${stableSamples}" "${sampleNo}" "$((SECONDS - startSec))" "${streak}"
    if [[ -n "${lastError}" ]]; then
        printf 'Last sample (#%d) error: %s\n' "${sampleNo}" "${lastError}"
    fi
    if [[ -n "${lastGoodSummary}" ]]; then
        printf 'Last readable sample (#%d) of MachineConfigPool/%s:\n' "${lastGoodSampleNo}" "${poolName}"
        jq -r '
            "  desired config (spec.configuration.name):   \(.desired | if . == "" then "<none>" else . end)",
            "  applied config (status.configuration.name): \(.applied | if . == "" then "<none>" else . end)",
            "  generation=\(.generation) observedGeneration=\(.observedGeneration)",
            "  machineCount=\(.machineCount) readyMachineCount=\(.readyMachineCount) updatedMachineCount=\(.updatedMachineCount) unavailableMachineCount=\(.unavailableMachineCount) degradedMachineCount=\(.degradedMachineCount)",
            (.conditions | to_entries[] | "  condition \(.key)=\(.value.status) reason=\(.value.reason | if . == "" then "-" else . end) message=\(.value.message | if . == "" then "-" else . end)"),
            (if .healthy then "  sample was healthy" else (.problems[] | "  problem: \(.)") end)
        ' 0<<< "${lastGoodSummary}" || :
        if [[ -n "${ARTIFACT_DIR:-}" ]]; then
            printf '%s\n' "${lastGoodRaw}" 1> "${ARTIFACT_DIR}/mcp-${poolName}-last-sample.json" || :
        fi
    else
        printf 'No readable sample of MachineConfigPool/%s was obtained.\n' "${poolName}"
    fi
    if [[ "${queryNodes}" == true ]]; then
        ReportNodes
    fi
    printf 'Failing before the disruption step runs.\n'
    true
}

# On abort, report what is known without further API calls and stop at once.
# shellcheck disable=SC2329 # invoked from the TERM/INT traps below.
function OnSignal() {
    typeset -i code="${1}"; (($#)) && shift
    trap - TERM INT
    if ((sleepPid > 0)); then
        kill "${sleepPid}" 2> /dev/null || :
    fi
    ReportFailure --no-nodes "terminated by a signal before MachineConfigPool/${poolName} converged"
    exit "${code}"
}

typeset -ri startSec=${SECONDS}
typeset -ri deadline=$((startSec + waitSec))
typeset sampleState sampleConfig sampleLine sampleProblems
typeset -i slot=0 dueSlot nextSample pause

trap 'OnSignal 143' TERM
trap 'OnSignal 130' INT

InitRedaction

printf 'Waiting up to %ds for MachineConfigPool/%s: %d consecutive healthy samples, %ds apart.\n' \
    "${waitSec}" "${poolName}" "${stableSamples}" "${intervalSec}"

while :; do
    ((++sampleNo))
    if TakeSample; then
        IFS=$'\x1f' read -r sampleState sampleConfig sampleLine sampleProblems 0<<< "${lastFields}"
        if [[ "${sampleState}" == healthy ]]; then
            if [[ "${sampleConfig}" == "${streakConfig}" ]]; then
                ((++streak))
            else
                streak=1
                streakConfig="${sampleConfig}"
            fi
            printf '[%4ds] sample %d: healthy %s streak=%d/%d\n' \
                "$((SECONDS - startSec))" "${sampleNo}" "${sampleLine}" "${streak}" "${stableSamples}"
        else
            streak=0
            streakConfig=''
            printf '[%4ds] sample %d: not converged %s problems: %s\n' \
                "$((SECONDS - startSec))" "${sampleNo}" "${sampleLine}" "${sampleProblems}"
        fi
    else
        streak=0
        streakConfig=''
        printf '[%4ds] sample %d: unusable: %s\n' "$((SECONDS - startSec))" "${sampleNo}" "${lastError}"
    fi

    if ((streak >= stableSamples)); then
        printf 'MachineConfigPool/%s converged on %s for %d consecutive samples after %ds.\n' \
            "${poolName}" "${streakConfig}" "${streak}" "$((SECONDS - startSec))"
        exit 0
    fi

    # Samples start on a fixed schedule (start + slot * interval), so read time
    # does not push them past the deadline. The slot always advances, and a read
    # that overran skips to the next slot still ahead, so consecutive samples
    # start at least one interval apart. Stop when that slot is past the deadline.
    ((++slot))
    dueSlot=$(((SECONDS - startSec + intervalSec - 1) / intervalSec))
    if ((dueSlot > slot)); then
        slot=${dueSlot}
    fi
    nextSample=$((startSec + slot * intervalSec))
    if ((nextSample > deadline)); then
        break
    fi
    pause=$((nextSample - SECONDS))
    if ((pause > 0)); then
        # Sleep in the background so that TERM/INT are handled without delay.
        sleep "${pause}" &
        sleepPid=$!
        wait "${sleepPid}"
        sleepPid=0
    fi
done

trap - TERM INT
if ((streak > 0)); then
    ReportFailure "MachineConfigPool/${poolName} was healthy for only ${streak} of ${stableSamples} required consecutive samples when the ${waitSec}s wait ended."
else
    ReportFailure "MachineConfigPool/${poolName} did not converge within ${waitSec}s."
fi
exit 1
