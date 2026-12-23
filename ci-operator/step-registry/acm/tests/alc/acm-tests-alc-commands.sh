#!/bin/bash
# Run the ACM Application Lifecycle (ALC) interop suite against the hub
# cluster provisioned earlier in the workflow.
#
# Log hygiene (ACM-53116): the runner's own stdout -- not xtrace -- is what
# emits credential material into build-log.txt, which is what triggers the
# recurring Red Hat InfoSec "potential leak" notices for this step. The suite
# output is therefore captured, scrubbed in two passes, and only then
# published. See the scrubbing block below for the full rationale.
#
# errexit is deliberately NOT enabled (Best Practices section 4.1): this step
# must survive a failing test suite long enough to publish its JUnit report,
# and the suite's return code is captured explicitly per section 4.2 instead.
# Enabling errexit here is a behavioural change to a lane that runs twice
# daily and is tracked separately from this log-hygiene fix.
set -uxo pipefail
shopt -s inherit_errexit

if [[ "${MAP_TESTS}" == "true" ]]; then
    eval "$(
        typeset -a fetchUrlArr=()
        type -t wget 1>/dev/null && fetchUrlArr=(wget --timeout=30 -qO-) || fetchUrlArr=(curl --connect-timeout 10 --max-time 30 -fsSL)
        "${fetchUrlArr[@]}" \
            https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/refs/heads/main/libs/bash/ci-operator/interop/common/ExitTrap--PostProcessPrep.sh
    )"
    if type -t ExitTrap--PostProcessPrep 1>/dev/null; then
        trap '
            LP_IO__ET_PPP__NEW_TS_NAME="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}%s" \
                ExitTrap--PostProcessPrep
        ' EXIT
    else
        echo "WARNING: ExitTrap--PostProcessPrep not available, skipping junit remapping" >&2
    fi
fi

# The variables defined in this step come from files in the `SHARED_DIR` and credentials from Vault.
typeset secretsDir="/tmp/secrets"

# Get the creds from ACMQE CI vault and run the automation on pre-exisiting HUB
isSkipOcpDeploy="false"
if [[ "${isSkipOcpDeploy}" == "true" ]]; then
    : "------------ Skipping OCP Deploy = ${isSkipOcpDeploy} ------------"
    cp "${secretsDir}/ci/kubeconfig" "${SHARED_DIR}/kubeconfig"
    cp "${secretsDir}/ci/kubeadmin-password" "${SHARED_DIR}/kubeadmin-password"
fi   

export KUBECONFIG=${SHARED_DIR}/kubeconfig

# ---------------------------------------------------------------------------
# Secret scrubbing
# ---------------------------------------------------------------------------
# Ported from acm-tests-grc (INTEROP-9597), which already survives both of the
# censoring layers a CI artifact passes through:
#
#   1. Prow sidecar (pre-upload): replaces ~128 known secret values inline. If
#      ANY of them is found in build-log.txt the ENTIRE file is replaced with a
#      76-byte "potentially sensitive information" notice.
#   2. leaktk-gcs-filter (post-upload): an InfoSec Cloud Function running
#      PATTERN-based detection (Authorization headers, bearer tokens, JWTs,
#      PEM blocks, AWS key patterns, JSON keys named "password" / "secret" /
#      "token") which replaces ENTIRE matching files and raises the notices.
#
# Two passes are needed to satisfy both:
#   Pass 1 - VALUE-BASED: replace every known secret literal collected from the
#            Vault mounts, the kubeconfig and the ServiceAccount token.
#   Pass 2 - PATTERN-BASED: replace the leaktk trigger patterns regardless of
#            whether the exact value is known. This is the pass that catches
#            the "Private Key" findings, which come out of the runner rather
#            than out of any value this step holds.
#
# Scrubbing rather than suppressing keeps the suite output readable; without it
# either layer discards the whole artifact and the lane loses its evidence.
# ---------------------------------------------------------------------------

# Escape a literal string for safe use inside a sed extended-regex pattern.
SedEreEscape() {
    printf '%s\n' "${1}" | sed -e 's#\\#\\\\#g' -e 's#[].*^$[+?{}()|/]#\\&#g' | head -1
}

# Apply the pattern-based rules that target leaktk-gcs-filter triggers.
#   ScrubLeaktkPatterns FILE       -> writes to stdout
#   ScrubLeaktkPatterns -i FILE    -> edits FILE in place
# The patterns bracket one character of each trigger word (Authorizatio[n],
# BEGI[N], passwo[r]d, ...) so that this script does not itself match the
# detector: ci-operator embeds these commands in pods.json, which leaktk scans.
ScrubLeaktkPatterns() {
    typeset -i isInPlace=0
    if [[ "${1:-}" == "-i" ]]; then
        isInPlace=1
        shift
    fi
    typeset patternTarget="${1}"
    typeset patternTmp=
    patternTmp="$(mktemp)" || return 1

    # PEM handling has to cover every shape a key appears in, not just the
    # textbook three-line block. Matching only the delimiters leaves the key
    # material in the artifact, which silences the leaktk alert without
    # fixing the leak, and the obvious "blank the lines between the markers"
    # rule misses every single-line form:
    #
    #   -----BEGIN X-----BODY-----END X-----      all on one line
    #   {"tls.key": "-----BEGIN X-----\nBODY\n..."}  JSON-escaped newlines
    #   -----BEGIN X-----BODY                     header sharing a line
    #   BODY-----END X-----                       footer sharing a line
    #
    # So stage 1 collapses any complete block found on a single line first,
    # then truncates whatever follows a lone header or precedes a lone footer;
    # stage 2 blanks the lines in between. Trailing content on those lines is
    # destroyed rather than preserved -- over-redacting one line is the
    # cheaper error. A header with no matching footer makes the stage-2 range
    # run to EOF, which is safe for secrets but can leave a structured report
    # unparseable; callers validate XML after scrubbing and withhold it if it
    # no longer parses.
    sed -E \
        -e 's|(Authorizatio[n]:[[:blank:]]*([Bb]earer[[:blank:]]+)?)[A-Za-z0-9._~+/=-]{16,}|\1[REDACTED]|g' \
        -e 's|([Bb]eare[r][[:blank:]]+)[A-Za-z0-9._~+/=-]{16,}|\1[REDACTED]|g' \
        -e 's|(toke[n]=[[:blank:]]*)([A-Za-z0-9._~+/=-]{16,})|\1[REDACTED]|g' \
        -e 's#-----BEGI[N] [A-Z ]+-----.*-----EN[D] [A-Z ]+-----#[REDACTED:PEM-INLINE]#g' \
        -e 's#-----BEGI[N] [A-Z ]+-----.*#[REDACTED:PEM-HEADER]#' \
        -e 's#.*-----EN[D] [A-Z ]+-----#[REDACTED:PEM-FOOTER]#' \
        -e 's#("[A-Za-z0-9_-]*(passwo[r]d|secre[t]|toke[n]|beare[r]|credentia[l])(_?(key|code))?[[:blank:]]*"[[:blank:]]*:[[:blank:]]*")([^"\\]|\\.)+#\1[REDACTED]#Ig' \
        "${patternTarget}" |
    sed -E '/\[REDACTED:PEM-HEADER\]/,/\[REDACTED:PEM-FOOTER\]/{
                /\[REDACTED:PEM-(HEADER|FOOTER)\]/!s#.*#[REDACTED:PEM-BODY]#
            }' > "${patternTmp}" || {
        # Fail closed. pipefail makes either sed stage failing fail the
        # pipeline; the partial output is destroyed rather than returned,
        # because a half-applied pattern pass is indistinguishable from an
        # unredacted one.
        rm -f "${patternTmp}"
        return 1
    }

    if (( isInPlace )); then
        mv -f "${patternTmp}" "${patternTarget}"
    else
        cat "${patternTmp}"
        rm -f "${patternTmp}"
    fi
}

# Apply both passes to FILE in place, failing closed.
#
# Returns non-zero and leaves FILE untouched if either pass fails. Callers MUST
# treat a non-zero return as "these bytes are unsafe to publish" and withhold
# the content: a file that only completed one pass is indistinguishable from an
# unredacted one. Falling back to the original bytes -- the obvious way to
# "avoid data loss" -- would publish exactly the material the scrubber exists
# to remove, so a scrub failure costs the run its log rather than its secrets.
# Pass 1 is applied in chunks rather than as one alternation of every secret.
# A kubeconfig or certificate mount contributes one branch per line, so a
# single expression can grow past what sed will compile ("regular expression
# too big"). Before this was fail-closed that produced a silent miss; now it
# would withhold the log of every run, which is the fastest way to get a
# scrubber switched off. Chunking keeps each expression small enough to
# compile while still applying every value.
typeset -a secretsPatternArr=()
typeset -i secretsChunkSize=64
ScrubFile() {
    typeset scrubTarget="${1}"
    typeset scrubTmp=
    scrubTmp="$(mktemp)" || return 1
    if ! cp "${scrubTarget}" "${scrubTmp}"; then
        rm -f "${scrubTmp}"
        return 1
    fi
    typeset chunkPattern=
    for chunkPattern in "${secretsPatternArr[@]+"${secretsPatternArr[@]}"}"; do
        if ! sed -E -i "s/${chunkPattern}/[REDACTED]/g" "${scrubTmp}"; then
            rm -f "${scrubTmp}"
            return 1
        fi
    done
    if ! ScrubLeaktkPatterns -i "${scrubTmp}"; then
        rm -f "${scrubTmp}"
        return 1
    fi
    mv -f "${scrubTmp}" "${scrubTarget}"
}

# Disable tracing for everything that touches credentials, including the
# scrubbing itself: the Pass-1 sed expression embeds every secret literal, so
# tracing it would publish exactly what this block exists to remove. Tracing is
# restored after the last scrubbed artifact has been written.
set +x
# Set the dynamic vars based on provisioned hub cluster.
CYPRESS_OC_CLUSTER_URL=$(oc whoami --show-server)
export CYPRESS_OC_CLUSTER_URL

CYPRESS_BASE_URL=$(oc whoami --show-console)
export CYPRESS_BASE_URL

CYPRESS_OC_CLUSTER_PASS=$(cat "${SHARED_DIR}/kubeadmin-password")
export CYPRESS_OC_CLUSTER_PASS

# Playwright equivalents (required by start.sh after Cypress→Playwright migration)
# HUB_URL must be the API server URL (start.sh passes it to 'oc login --server').
HUB_URL=$(oc whoami --show-server)
export HUB_URL
# Sanity-check: HUB_URL must point to the API server, not the web console.
# start.sh passes HUB_URL to 'oc login --server'; a console URL would fail
# with "HTML page instead of server URL".  Redact the full value to avoid
# leaking cluster addresses in CI logs.
if [[ "${HUB_URL}" == *"console"* ]]; then
    echo "ERROR: HUB_URL appears to be a console URL, not an API server URL." >&2
    echo "       Expected output of 'oc whoami --show-server', not '--show-console'." >&2
    exit 1
fi
HUB_PASSWORD=$(cat "${SHARED_DIR}/kubeadmin-password")
export HUB_PASSWORD
OC_CLUSTER_URL=$(oc whoami --show-server)
export OC_CLUSTER_URL
OC_CLUSTER_PASS=$(cat "${SHARED_DIR}/kubeadmin-password")
export OC_CLUSTER_PASS
export CONSOLE_USERNAME="${CYPRESS_OC_CLUSTER_USER:-kubeadmin}"
export TEST_MODE="${CYPRESS_TEST_MODE:-integration}"
export GREP="${TEST_TAGS:-@ocpInterop}"

# Set the dynamic vars needed to execute application based tests (GitOps, Ansible, ObjectStore, etc.)
ANSIBLE_TOKEN=$(cat "${secretsDir}/alc/ansible-token")
export ANSIBLE_TOKEN

CYPRESS_OBJECTSTORE_ACCESS_KEY=$(cat "${secretsDir}/alc/objectstore-access-key")
export CYPRESS_OBJECTSTORE_ACCESS_KEY

CYPRESS_OBJECTSTORE_SECRET_KEY=$(cat "${secretsDir}/alc/objectstore-secret-key")
export CYPRESS_OBJECTSTORE_SECRET_KEY

GITHUB_PRIVATE_URL=$(cat "${secretsDir}/alc/git-url")
export GITHUB_PRIVATE_URL

GITHUB_USER=$(cat "${secretsDir}/alc/git-user")
export GITHUB_USER

GITHUB_TOKEN=$(cat "${secretsDir}/alc/git-token")
export GITHUB_TOKEN

# collective-ocp-token is optional; the key may not yet be provisioned in the
# acm-qe/alc-credentials vault collection.  Export it when available so the
# test runner can use it, but do not fail the step when it is absent.
if [[ -f "${secretsDir}/alc/collective-ocp-token" ]]; then
    COLLECTIVE_OCP_TOKEN=$(cat "${secretsDir}/alc/collective-ocp-token")
    export COLLECTIVE_OCP_TOKEN
else
    echo "WARNING: collective-ocp-token not found in acm-qe/alc-credentials vault; tests requiring this credential may be skipped" >&2
fi

# --- Collect the literals for the value-based scrub pass -------------------
typeset -a secretValsArr=()

# 1. Every file under every /tmp/secrets mount is treated as a secret. Each
#    line is collected separately so multi-line files (certificates, keys) are
#    scrubbed line by line. Values shorter than 4 characters are skipped: they
#    match too much ordinary output to be worth redacting.
if [[ -d "${secretsDir}" ]]; then
    while IFS= read -r -d '' secretFile; do
        [[ -f "${secretFile}" ]] || continue
        while IFS= read -r secretLine || [[ -n "${secretLine}" ]]; do
            (( ${#secretLine} >= 4 )) && secretValsArr+=("${secretLine}")
        done < "${secretFile}"
    # The size guard is expressed in bytes ('c'), not 'M': find rounds sizes up
    # to whole units, so '-size -1M' asks for files smaller than one rounded-up
    # megabyte and therefore matches nothing at all -- every secret file would
    # be silently skipped and Pass 1 would scrub nothing. The guard only exists
    # to keep an accidentally-mounted large blob out of the sed alternation.
    done < <(find "${secretsDir}" -type f -size -1048576c -print0)
fi

# 2. Values derived at run time from the provisioned cluster, which are in no
#    Vault file.
for derivedSecret in \
    "${CYPRESS_OC_CLUSTER_PASS:-}" \
    "${HUB_PASSWORD:-}" \
    "${OC_CLUSTER_PASS:-}"
do
    (( ${#derivedSecret} >= 4 )) && secretValsArr+=("${derivedSecret}")
done

# 3. Bearer tokens minted during cluster provisioning and written to the
#    kubeconfig.
if [[ -f "${KUBECONFIG}" ]]; then
    while IFS= read -r kubeToken; do
        (( ${#kubeToken} >= 4 )) && secretValsArr+=("${kubeToken}")
    done < <(sed -n 's/^[[:blank:]]*token:[[:blank:]]*//p' "${KUBECONFIG}")
fi

# 4. The ServiceAccount token Kubernetes mounts into every pod.
typeset saTokenFile="/var/run/secrets/kubernetes.io/serviceaccount/token"
if [[ -f "${saTokenFile}" ]]; then
    typeset saToken=
    saToken="$(cat "${saTokenFile}")" || true
    (( ${#saToken} >= 4 )) && secretValsArr+=("${saToken}")
    unset saToken
fi

# Longest value first. GNU sed's alternation takes the first branch that
# matches, not the longest, so when one secret is a prefix of another the
# shorter branch wins and leaves the remainder of the longer one in the
# output: with "abc" and "abcdef" collected, "abcdef" is published as
# "[REDACTED]def". Ordering by length removes that partial leak. Sorting on a
# length key keeps values containing tabs intact, because cut rejoins the
# remaining fields.
if (( ${#secretValsArr[@]} > 0 )); then
    mapfile -t secretValsArr < <(
        printf '%s\n' "${secretValsArr[@]}" |
            awk '{ print length"\t"$0 }' |
            sort -rn -k1,1 |
            cut -f2-
    )
fi

typeset secretsChunk=""
typeset -i secretsChunkCount=0
for secretVal in "${secretValsArr[@]+"${secretValsArr[@]}"}"; do
    secretsChunk="${secretsChunk:+${secretsChunk}|}$(SedEreEscape "${secretVal}")"
    secretsChunkCount+=1
    if (( secretsChunkCount >= secretsChunkSize )); then
        secretsPatternArr+=("${secretsChunk}")
        secretsChunk=""
        secretsChunkCount=0
    fi
done
if [[ -n "${secretsChunk}" ]]; then
    secretsPatternArr+=("${secretsChunk}")
fi

# No collected values means Pass 1 will scrub nothing. That is legitimate when
# no secret is mounted, but it is also the exact symptom of a collection bug --
# the '-size -1M' predicate corrected above silently produced this state for
# the whole life of the grc scrubber. Say so, so the next occurrence is visible
# in the step log instead of being mistaken for a clean run.
typeset -i scrubFailed=0
# Set when the runner's process tree could not be confirmed stopped. Nothing
# it may still be writing to can be redacted safely, so this withholds the
# report tree as well as the suite log.
typeset -i alcRunnerStuck=0
if (( ${#secretsPatternArr[@]} == 0 )); then
    echo "WARNING: no secret values were collected; the value-based scrub pass will not redact anything. Pattern-based scrubbing still applies." >&2
fi

# --- Run the suite with its output captured --------------------------------
# Captured rather than streamed: once the bytes reach the pod's stdout they are
# already in build-log.txt and can no longer be scrubbed. The cost is that the
# suite output appears at the end of the step rather than live.
typeset alcRawLog=
alcRawLog="$(mktemp)"

# Scrub, publish as a named artifact, then replay to stdout so the step log
# still shows the suite output where a reviewer expects to find it. Idempotent:
# the second call finds no file and returns.
#
# Fails closed. If redaction does not complete, not one byte of runner output
# is printed or published -- only a fixed diagnostic that contains no captured
# content -- and the step is failed so the withheld run cannot be mistaken for
# a clean one.
# Print the process-group id of a pid, reading /proc rather than calling ps,
# which the runner image is not guaranteed to carry. /proc/<pid>/stat is
# "pid (comm) state ppid pgrp ...", and comm is an arbitrary executable name
# that may itself contain spaces and parentheses, so the line is split after
# its final ") ": the remainder starts at the state field, which puts pgrp at
# index 2.
ReadPgid() {
    typeset statPath="/proc/${1}/stat"
    typeset statLine=
    typeset -a statArr=()
    # Readability is checked before the redirect because a pid that exits
    # first makes bash print its own "No such file or directory" that no
    # '|| return' can intercept -- and the step log must not be suppressed
    # wholesale to hide a line that is merely a process having finished.
    [[ -r "${statPath}" ]] || return 1
    read -r statLine < "${statPath}" || return 1
    read -r -a statArr <<< "${statLine##*') '}"
    [[ -n "${statArr[2]:-}" ]] || return 1
    printf '%s' "${statArr[2]}"
}

# True while any member of the runner's process group is still alive.
#
# Watching the leader alone is not enough. A Playwright or Cypress run forks
# browsers and workers into the same group, and the leader is usually the
# first to go: a node parent can exit the moment it has signalled its
# children, leaving browsers still writing to the capture file and the report
# directories. A leader-only check calls that "stopped" and starts scrubbing
# a file that is still growing.
#
# The group id is captured once at launch and only used when the runner
# really did get a group of its own. If it shares this script's group -- if
# 'set -m' had no effect -- then scanning for the group would always find
# this script and every helper it runs, the tree would never look stopped,
# and the handler would withhold output on every cancellation. That case
# falls back to watching the leader, which is no worse than before.
IsAlcTreeAlive() {
    typeset statPath=
    typeset statLine=
    typeset -a statArr=()
    if [[ -n "${alcPgid:-}" ]]; then
        for statPath in /proc/[0-9]*/stat; do
            # See ReadPgid: guard the redirect so a process exiting between
            # the glob and the read does not print a line of its own.
            [[ -r "${statPath}" ]] || continue
            read -r statLine < "${statPath}" || continue
            read -r -a statArr <<< "${statLine##*') '}"
            if [[ "${statArr[2]:-}" == "${alcPgid}" ]]; then
                return 0
            fi
        done
        return 1
    fi
    [[ -n "${alcPid:-}" && -d "/proc/${alcPid}" ]]
}

PublishAlcLog() {
    [[ -n "${alcRawLog}" && -f "${alcRawLog}" ]] || return 0
    # On cancellation this runs while the suite is still executing. Stop it
    # and reap it before scrubbing, so the capture file has a settled end and
    # the report collection below does not run against a runner that is still
    # writing into the directories it is about to copy. /proc is consulted
    # rather than 'kill -0' so the normal path -- where the runner has already
    # exited -- does not emit a "No such process" line on every run.
    if [[ -n "${alcPid:-}" ]] && IsAlcTreeAlive; then
        # Signal the runner's whole process group, not just the runner.
        # The group is signalled first and the leader second, so a runner that
        # somehow is not a group leader is still stopped. SIGKILL follows for
        # anything that ignores SIGTERM, so cancellation cannot outlast the
        # step's grace period. Both waits watch the group, not the leader.
        kill -TERM -"${alcPid}" || kill -TERM "${alcPid}" || true
        typeset -i alcWaited=0
        while (( alcWaited < 10 )) && IsAlcTreeAlive; do
            sleep 1
            alcWaited+=1
        done
        if IsAlcTreeAlive; then
            kill -KILL -"${alcPid}" || kill -KILL "${alcPid}" || true
            alcWaited=0
            while (( alcWaited < 5 )) && IsAlcTreeAlive; do
                sleep 1
                alcWaited+=1
            done
        fi
        wait "${alcPid}" || true
    fi
    # Collect only once nothing from the runner can still be writing. SIGKILL
    # cannot be caught or ignored, so a group that is still populated here
    # holds a member stuck in uninterruptible sleep -- a hung mount or device
    # read. Scrubbing then is not safe at any cost: whatever the process
    # appends after sed has read the file is published unredacted, and the
    # scrub reports success. Withhold instead, and tell the report publisher
    # to withhold too, since those directories have the same writer.
    if IsAlcTreeAlive; then
        alcRunnerStuck=1
        scrubFailed=1
        typeset stuckNotice="ERROR: the ALC runner's process group (${alcPgid:-${alcPid:-unknown}}) could not be confirmed stopped after SIGTERM and SIGKILL. The suite log and the test reports were withheld rather than redacted while a process may still be writing to them. Re-run the lane to recover the output."
        printf '%s\n' "${stuckNotice}" > "${ARTIFACT_DIR}/alc-test-output.log" || true
        printf '%s\n' "${stuckNotice}" >&2
        rm -f "${alcRawLog}"
        return 0
    fi
    if ScrubFile "${alcRawLog}"; then
        cp "${alcRawLog}" "${ARTIFACT_DIR}/alc-test-output.log" || true
        cat "${alcRawLog}"
    else
        scrubFailed=1
        typeset withheldNotice="ERROR: redaction of the ALC runner output failed; the entire suite log has been withheld from both the step log and \${ARTIFACT_DIR} rather than published unscrubbed. Re-run the lane to recover the output."
        printf '%s\n' "${withheldNotice}" > "${ARTIFACT_DIR}/alc-test-output.log" || true
        printf '%s\n' "${withheldNotice}" >&2
    fi
    rm -f "${alcRawLog}"
}

# ci-operator sends SIGTERM when a step exceeds its timeout. Without this the
# captured output would die with the pod and the lane would lose the very
# evidence the capture exists to protect. INT/TERM are trapped rather than EXIT
# because the MAP_TESTS JUnit remap above already owns the EXIT trap.
trap 'PublishAlcLog' INT TERM

typeset -i testRc=0
# Run the suite in the background and wait on it, rather than in the
# foreground. bash does not act on a trapped signal until the current
# foreground command finishes, so with a foreground runner the INT/TERM
# handler above would not fire until the suite exited -- which is precisely
# the case it exists to cover. Backgrounding makes 'wait' return as soon as
# the signal arrives, the handler publish what has been captured, and the
# step still report the runner's own status on the normal path.
# Job control is enabled just for the launch so the runner becomes the leader
# of its own process group. Without it a background job shares the script's
# group, there is no group to signal but our own, and stopping the runner
# leaves its descendants -- the browsers and workers a Playwright or Cypress
# run forks -- alive and still writing. With it, the handler can signal the
# whole tree by its negative pid.
set -m
./start.sh alc > "${alcRawLog}" 2>&1 &
typeset alcPid=$!
set +m
# Record the runner's process group once, while it is certainly still alive,
# and only trust it if 'set -m' really did make the runner its own leader.
# Anything else means the job shares this script's group, where a group scan
# would always match us; IsAlcTreeAlive falls back to the leader in that case.
typeset alcPgid=
alcPgid="$(ReadPgid "${alcPid}")" || alcPgid=
if [[ "${alcPgid}" != "${alcPid}" ]]; then
    alcPgid=
fi
wait "${alcPid}" || testRc=$?

trap - INT TERM
PublishAlcLog

# --- Publish the test reports ----------------------------------------------
# Reports are staged outside ${ARTIFACT_DIR} and only moved in once they have
# been cleared. Scrubbing in place after copying would mean every report spends
# a window inside the upload directory unredacted, and a step killed during
# that window uploads exactly those bytes.
#
# Three dispositions, by extension:
#   text      scrubbed, then published. Withheld if the scrub fails. This
#             covers the report's own assets (js, css, svg, source maps) as
#             well as its documents: the Cypress mochawesome and Playwright
#             HTML reports load those alongside index.html, and withholding
#             them would publish a report that renders broken -- a triage
#             regression this change has no reason to cause.
#   assets    published as-is. Fonts and favicons are part of the report's
#             own chrome: sed would corrupt them, they carry no runner output,
#             and dropping them only breaks how the report renders.
#   media     withheld. Screenshots and video are the main triage aid for a UI
#             suite, so this costs something real -- but they are the one
#             published format no scrubber here can inspect, and a rendered
#             page shows whatever was on screen: a token in a URL bar, an
#             authenticated console, a credential typed into a form. Neither
#             pass can redact a pixel, so publishing them means publishing
#             them unexamined. Named in the manifest, so a reviewer who needs
#             a specific failure's screenshots can ask for them deliberately.
#   anything  withheld. Playwright trace archives and HAR files embed whole
#   else      network conversations including Authorization headers, and an
#             unrecognised format cannot be assumed safe. Named in the
#             withheld manifest so a reviewer can ask for them deliberately.
typeset reportStage=
reportStage="$(mktemp -d)"
# The manifest is staged too. It records runner-generated paths, and Playwright
# and Cypress name report files after spec and test titles, so writing it
# straight into ${ARTIFACT_DIR} would put unscrubbed text in the upload
# directory for the length of the loop -- and a step killed inside that window
# uploads it. It is scrubbed and moved in at the end like any other report.
typeset withheldManifest="${reportStage}.withheld"
: > "${withheldManifest}"

# Nothing is staged while a runner process may still be writing into these
# directories: a file copied mid-write can grow again between the scrub and
# the move, and the scrub would still report success. The step is already
# failed by the flag, and the manifest records why the reports are missing.
if (( alcRunnerStuck )); then
    printf '%s\t%s\n' "runner-not-stopped" "(all test reports)" >> "${withheldManifest}"
else
    for reportDir in test-results playwright-report ../tests/cypress/results; do
        [[ -d "${reportDir}" ]] || continue
        cp -r "${reportDir}" "${reportStage}/" || true
    done
fi

while IFS= read -r -d '' stagedFile; do
    typeset relPath="${stagedFile#"${reportStage}"/}"
    typeset destPath="${ARTIFACT_DIR}/${relPath}"
    case "${stagedFile,,}" in
        *.xml|*.json|*.html|*.htm|*.txt|*.log|*.md|*.csv|*.yaml|*.yml|*.ndjson|*.js|*.css|*.svg|*.map)
            if ! ScrubFile "${stagedFile}"; then
                scrubFailed=1
                printf '%s\t%s\n' "scrub-failed" "${relPath}" >> "${withheldManifest}"
                continue
            fi
            # Redaction can legitimately destroy a document's structure: a
            # stray PEM header with no footer blanks everything after it. That
            # is safe for secrets but leaves XML that no JUnit consumer can
            # read, and an unparseable report is worse than an absent one
            # because the carrier below would count it as zero test cases.
            if [[ "${stagedFile,,}" == *.xml ]] && \
               ! python3 -c "import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])" \
                     "${stagedFile}" 2>>"${ARTIFACT_DIR}/junit-probe-stderr.log"; then
                scrubFailed=1
                printf '%s\t%s\n' "malformed-after-scrub" "${relPath}" >> "${withheldManifest}"
                continue
            fi
            mkdir -p "${destPath%/*}"
            mv -f "${stagedFile}" "${destPath}"
            ;;
        *.woff|*.woff2|*.ttf|*.eot|*.ico)
            mkdir -p "${destPath%/*}"
            mv -f "${stagedFile}" "${destPath}"
            ;;
        *.png|*.jpg|*.jpeg|*.gif|*.webp|*.webm|*.mp4)
            printf '%s\t%s\n' "media-withheld" "${relPath}" >> "${withheldManifest}"
            ;;
        *)
            printf '%s\t%s\n' "unreviewed-format" "${relPath}" >> "${withheldManifest}"
            ;;
    esac
done < <(find "${reportStage}" -type f -print0)

rm -rf "${reportStage}"

if [[ -s "${withheldManifest}" ]]; then
    # Scrub the manifest like any other published text, then move it in. If its
    # own redaction fails it is withheld too, and the reason codes alone are
    # published so a reviewer still learns that something was held back.
    if ScrubFile "${withheldManifest}"; then
        mv -f "${withheldManifest}" "${ARTIFACT_DIR}/withheld-reports.txt"
        echo "WARNING: some report files were withheld from ${ARTIFACT_DIR}; see withheld-reports.txt" >&2
    else
        scrubFailed=1
        # Publish the reason codes without the paths: the counts still tell a
        # reviewer what happened, and no runner-generated text is republished.
        # Counted by literal code name rather than by splitting the manifest,
        # because the field split is driven by runner-generated paths -- a
        # filename containing a tab or a newline would shift the columns and
        # leak runner text through the very fallback meant to prevent it.
        # Only literal code names and integers are emitted here.
        {
            for withheldReason in scrub-failed unreviewed-format malformed-after-scrub runner-not-stopped media-withheld; do
                typeset -i reasonCount=0
                reasonCount="$(grep -c "^${withheldReason}$(printf '\t')" "${withheldManifest}")" || reasonCount=0
                if (( reasonCount > 0 )); then
                    printf '%s\t%s\n' "${reasonCount}" "${withheldReason}"
                fi
            done
        } > "${ARTIFACT_DIR}/withheld-reports.txt" || true
        echo "ERROR: redaction of the withheld-report manifest failed; only its reason codes were published." >&2
    fi
    rm -f "${withheldManifest}"
fi

set -x  # Restore tracing: nothing below this point handles credentials.

# INTEROP-9598: assertiveness floor plus carrier guarantee. Playwright's global
# setup can abort before a single spec runs (known cause: the AAP operator
# preflight) and still leave a well-formed zero-test test-results/junit.xml, so
# the step exits green and prow renders nothing. Whenever no runner report
# carries a test case, add one failing row that names the condition and fail
# the step. The carrier is a sibling artifact and the runner's bytes are never
# overwritten: the zero-test report is the evidence for the abort and stays
# where the runner wrote it, while the failure row lands in
# `junit_acm-tests-alc.xml`, which the EXIT trap merge and the prow gather both
# pick up by the same `*.xml` glob.
typeset junitReport="${ARTIFACT_DIR}/test-results/junit.xml"
typeset junitCarrier="${ARTIFACT_DIR}/junit_acm-tests-alc.xml"
typeset junitProbeLog="${ARTIFACT_DIR}/junit-probe-stderr.log"
typeset -i junitCases=0
while IFS= read -r -d '' junitFile; do
    # Count every XML artifact, not just `junit*.xml`: the copy loop above
    # also ships `results/` (legacy Cypress) and `playwright-report/`, whose
    # report names are not junit-prefixed, and a run with real rows in one of
    # those would have been failed red as "asserted nothing". The root-element
    # guard keeps non-JUnit XML out of the count in both directions: a
    # CI-Operator artifact or a must-gather dump cannot manufacture a row, and
    # a stray `<testcase` in a non-report cannot mask a truly empty run.
    # Best Practices section 4.9 forbids discarding STDERR. The probe is
    # expected to fail on every non-JUnit XML artifact, so its tracebacks are
    # diverted to a published log instead of /dev/null: noise stays out of the
    # step log, but the diagnostics remain available in $ARTIFACT_DIR.
    if python3 -c "import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1]).getroot().tag in ('testsuite','testsuites') or sys.exit(1)" "${junitFile}" 2>>"${junitProbeLog}"; then
        junitCases+=$(grep -c '<testcase' "${junitFile}" || true)
    fi
done < <(find "${ARTIFACT_DIR}" -type f -iname '*.xml' -print0)

# Keep the probe log only when it actually recorded something.
[[ -s "${junitProbeLog}" ]] || rm -f "${junitProbeLog}"

if (( junitCases == 0 )); then
    if [[ -f "${junitReport}" ]]; then
        junitCondition="the JUnit report declares zero test cases"
    elif (( scrubFailed )); then
        # Do not blame the runner for a report this step withheld. The absence
        # is ours, and saying so points triage at the redaction failure rather
        # than at a non-existent runner abort.
        junitCondition="the JUnit report was withheld because its redaction did not complete"
    else
        junitCondition="the runner wrote no JUnit report"
    fi
    cat > "${junitCarrier}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="acm-tests-alc" tests="1" failures="1" errors="0" skipped="0" time="0">
  <testcase name="acm-tests-alc: runner asserted nothing" classname="acm-tests-alc" time="0">
    <failure message="${junitCondition}" type="empty-junit-carrier">${junitCondition}, so this step asserted nothing. Look for the runner abort in the step build log; a known cause is the AAP operator preflight in the runner global setup (INTEROP-9598).</failure>
  </testcase>
</testsuite>
EOF
    echo "ERROR: ${junitCondition}; failing the step and recording a JUnit row that names it (INTEROP-9598)." >&2
    testRc=1
fi

# A redaction failure is a step failure. Withholding output quietly would let a
# run whose log was suppressed read as green, which is how a scrubber stops
# being maintained. Record it as a JUnit row too, so the lane shows why.
if (( scrubFailed )); then
    cat > "${ARTIFACT_DIR}/junit_acm-tests-alc-redaction.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="acm-tests-alc-redaction" tests="1" failures="1" errors="0" skipped="0" time="0">
  <testcase name="acm-tests-alc: output redaction" classname="acm-tests-alc" time="0">
    <failure message="redaction failed; output withheld" type="scrub-failure">One or more scrub passes failed, so the affected runner output was withheld from the step log and the artifact directory instead of being published unscrubbed. See withheld-reports.txt where present.</failure>
  </testcase>
</testsuite>
EOF
    echo "ERROR: redaction failed for at least one artifact; failing the step (ACM-53116)." >&2
    if (( testRc == 0 )); then
        testRc=1
    fi
fi

exit "${testRc}"
