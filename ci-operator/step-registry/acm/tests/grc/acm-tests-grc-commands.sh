#!/bin/bash
set -o nounset
# set -o errexit
set -o pipefail

if [ "${MAP_TESTS}" = "true" ]; then
    eval "$(
        typeset -a _fURL=()
        type -t wget 1>/dev/null && _fURL=(wget --timeout=30 -qO-) || _fURL=(curl --connect-timeout 10 --max-time 30 -fsSL)
        "${_fURL[@]}" \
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
SECRETS_DIR="/tmp/secrets"

# Get the creds from ACMQE CI vault and run the automation on pre-exisiting HUB
SKIP_OCP_DEPLOY="false"
if [[ $SKIP_OCP_DEPLOY == "true" ]]; then
    echo "------------ Skipping OCP Deploy = $SKIP_OCP_DEPLOY ------------"
    cp ${SECRETS_DIR}/ci/kubeconfig $SHARED_DIR/kubeconfig
    cp ${SECRETS_DIR}/ci/kubeadmin-password $SHARED_DIR/kubeadmin-password
fi

export KUBECONFIG=${SHARED_DIR}/kubeconfig

set +x  # Disable tracing to prevent credential leakage in CI logs
# Set the dynamic vars based on provisioned hub cluster.
OC_CLUSTER_URL=$(oc whoami --show-server)
export OC_CLUSTER_URL
CYPRESS_BASE_URL=$(oc whoami --show-console)
export CYPRESS_BASE_URL
OC_CLUSTER_PASS=$(cat $SHARED_DIR/kubeadmin-password)
export OC_CLUSTER_PASS
RBAC_PASS=$(cat $SECRETS_DIR/grc/rbac-pass)
export RBAC_PASS

# ---------------------------------------------------------------------------
# Scrub strategy
# ---------------------------------------------------------------------------
# CI artifacts pass through TWO independent censoring layers:
#
#   1. Prow sidecar (pre-upload): replaces ~128 known secret values inline.
#      If ANY value is found in build-log.txt the ENTIRE file is replaced
#      with a 76-byte "potentially sensitive information" notice.
#
#   2. leaktk-gcs-filter (post-upload): an InfoSec Cloud Function that runs
#      PATTERN-based detection (Authorization headers, bearer tokens, JWT
#      tokens, PEM blocks, AWS key patterns, JSON keys named "password" /
#      "secret" / "token") and replaces ENTIRE matching files.
#
# To survive both layers we perform two scrub passes:
#   Pass 1 - VALUE-BASED: replace every known secret literal collected from
#            Vault mounts, kubeconfig tokens, and SA tokens.
#   Pass 2 - PATTERN-BASED: replace common leaktk trigger patterns regardless
#            of whether we know the exact value.
# ---------------------------------------------------------------------------

# Escape a literal string for safe use in a sed extended-regex pattern.
_sed_ere_escape() {
    printf '%s\n' "$1" | sed -e 's#\\#\\\\#g' -e 's#[].*^$[+?{}()|/]#\\&#g' | head -1
}

# Apply pattern-based scrub rules that target leaktk-gcs-filter trigger patterns.
# Usage: _scrub_leaktk_patterns FILE          (writes to stdout)
#        _scrub_leaktk_patterns -i FILE       (edits file in place)
_scrub_leaktk_patterns() {
    typeset -i _is_in_place=0
    if [[ "${1:-}" == "-i" ]]; then
        _is_in_place=1
        shift
    fi
    typeset _pattern_target="$1"
    typeset _pattern_tmp=
    _pattern_tmp="$(mktemp)" || return 1

    # PEM handling must cover every shape a key appears in. Redacting BEGIN/END
    # alone defeats the leaktk detector while leaving the key material in the
    # artifact -- it silences the InfoSec notice without removing the secret it
    # reports -- and blanking only the lines between the markers misses every
    # single-line form:
    #
    #   -----BEGIN X-----BODY-----END X-----          all on one line
    #   {"tls.key": "-----BEGIN X-----\nBODY\n..."}   JSON-escaped newlines
    #   -----BEGIN X-----BODY                         header sharing a line
    #   BODY-----END X-----                           footer sharing a line
    #
    # The JSON-escaped form is the common one: it is how a key appears in a
    # kubeconfig or a dumped secret. So stage 1 collapses any complete block
    # found on a single line, then truncates whatever follows a lone header or
    # precedes a lone footer, and stage 2 blanks the lines in between. A header
    # with no matching footer makes the range run to EOF, so a truncated block
    # over-redacts rather than leaks.
    sed -E \
        -e 's|(Authorizatio[n]:[[:blank:]]*([Bb]earer[[:blank:]]+)?)[A-Za-z0-9._~+/=-]{16,}|\1[REDACTED]|g' \
        -e 's|([Bb]eare[r][[:blank:]]+)[A-Za-z0-9._~+/=-]{16,}|\1[REDACTED]|g' \
        -e 's|(toke[n]=[[:blank:]]*)([A-Za-z0-9._~+/=-]{16,})|\1[REDACTED]|g' \
        -e 's#-----BEGI[N] [A-Z ]+-----.*-----EN[D] [A-Z ]+-----#[REDACTED:PEM-INLINE]#g' \
        -e 's#-----BEGI[N] [A-Z ]+-----.*#[REDACTED:PEM-HEADER]#' \
        -e 's#.*-----EN[D] [A-Z ]+-----#[REDACTED:PEM-FOOTER]#' \
        -e 's#("[A-Za-z0-9_-]*(passwo[r]d|secre[t]|toke[n]|beare[r]|credentia[l])(_?(key|code))?[[:blank:]]*"[[:blank:]]*:[[:blank:]]*")([^"\\]|\\.)+#\1[REDACTED]#Ig' \
        "${_pattern_target}" |
    sed -E '/\[REDACTED:PEM-HEADER\]/,/\[REDACTED:PEM-FOOTER\]/{
                /\[REDACTED:PEM-(HEADER|FOOTER)\]/!s#.*#[REDACTED:PEM-BODY]#
            }' > "${_pattern_tmp}" || {
        # Fail closed: destroy the partial output and report the failure. A
        # half-applied pattern pass is indistinguishable from an unredacted
        # one, so callers must withhold rather than publish it.
        rm -f "${_pattern_tmp}"
        return 1
    }

    if (( _is_in_place )); then
        mv -f "${_pattern_tmp}" "${_pattern_target}"
    else
        # Capture cat's status before the cleanup overwrites it: a failed write
        # to the caller's stdout must not be reported as a successful scrub.
        typeset -i _pattern_cat_rc=0
        cat "${_pattern_tmp}" || _pattern_cat_rc=$?
        rm -f "${_pattern_tmp}"
        return "${_pattern_cat_rc}"
    fi
}

# Collect all secret values to scrub (skip empty / too-short values).
_secret_vals=()

# 1. Every file under ALL /tmp/secrets/ subdirectories is treated as a secret
#    (covers grc-credentials at /tmp/secrets/grc AND ci-secrets at
#    /tmp/secrets/ci, plus any future mounts).
if [[ -d /tmp/secrets ]]; then
    while IFS= read -r -d '' _sf; do
        [[ -f "$_sf" ]] || continue
        # Process every line of each secret file separately;
        # multi-line files (certificates, keys) need each line scrubbed.
        while IFS= read -r _line || [[ -n "$_line" ]]; do
            [[ ${#_line} -ge 4 ]] && _secret_vals+=("$_line")
        done < "$_sf"
    # The size guard is expressed in bytes ('c'), not 'M'. find rounds every
    # size up to a whole unit, so '-size -1M' asks for files smaller than one
    # rounded-up megabyte, which no file can satisfy: as written it matched
    # nothing and Pass 1 collected no Vault values at all. The guard exists
    # only to keep an accidentally-mounted large blob out of the alternation.
    done < <(find /tmp/secrets -type f -size -1048576c -print0)
fi

# 2. Explicitly add OC_CLUSTER_PASS and RBAC_PASS (exported env vars).
[[ -n "${OC_CLUSTER_PASS:-}" && ${#OC_CLUSTER_PASS} -ge 4 ]] && _secret_vals+=("${OC_CLUSTER_PASS}")
[[ -n "${RBAC_PASS:-}" && ${#RBAC_PASS} -ge 4 ]] && _secret_vals+=("${RBAC_PASS}")

# 3. Extract bearer tokens from kubeconfig (these are NOT in Vault files but
#    are generated during cluster provisioning and end up in kubeconfig).
if [[ -f "${KUBECONFIG:-}" ]]; then
    while IFS= read -r _kt; do
        [[ ${#_kt} -ge 4 ]] && _secret_vals+=("$_kt")
    done < <(sed -n 's/^[[:blank:]]*token:[[:blank:]]*//p' "${KUBECONFIG}" 2>/dev/null || true)
fi

# 4. ServiceAccount token mounted by Kubernetes into every pod.
_sa_token_file="/var/run/secrets/kubernetes.io/serviceaccount/token"
if [[ -f "$_sa_token_file" ]]; then
    _sa_token="$(cat "$_sa_token_file" 2>/dev/null)" || true
    [[ -n "${_sa_token:-}" && ${#_sa_token} -ge 4 ]] && _secret_vals+=("$_sa_token")
    unset _sa_token
fi

# Longest value first. GNU sed's alternation takes the first branch that
# matches, not the longest, so when one secret is a prefix of another the
# shorter branch wins and leaves the remainder of the longer one in the
# output: with "abc" and "abcdef" collected, "abcdef" is published as
# "[REDACTED]def". Ordering by length removes that partial leak. Sorting on a
# length key keeps values containing tabs intact, because cut rejoins the
# remaining fields.
if (( ${#_secret_vals[@]} > 0 )); then
    mapfile -t _secret_vals < <(
        printf '%s\n' "${_secret_vals[@]}" |
            awk '{ print length"\t"$0 }' |
            sort -rn -k1,1 |
            cut -f2-
    )
fi

# Build a sed alternation pattern from the collected secret values.
typeset -a _secrets_pattern_arr=()
typeset -i _secrets_chunk_size=64
_secrets_chunk=""
typeset -i _secrets_chunk_count=0
for _val in "${_secret_vals[@]+"${_secret_vals[@]}"}"; do
    _secrets_chunk="${_secrets_chunk:+${_secrets_chunk}|}$(_sed_ere_escape "$_val")"
    _secrets_chunk_count+=1
    if (( _secrets_chunk_count >= _secrets_chunk_size )); then
        _secrets_pattern_arr+=("${_secrets_chunk}")
        _secrets_chunk=""
        _secrets_chunk_count=0
    fi
done
if [[ -n "${_secrets_chunk}" ]]; then
    _secrets_pattern_arr+=("${_secrets_chunk}")
fi

# No collected values means the value pass will redact nothing. Legitimate when
# no secret is mounted, but also the exact symptom of the '-size -1M' defect
# fixed in this PR, which was invisible precisely because it was silent.
if (( ${#_secrets_pattern_arr[@]} == 0 )); then
    echo "WARNING: no secret values were collected; the value-based scrub pass will not redact anything. Pattern-based scrubbing still applies." >&2
fi

# Apply the value-based pass from SRC to DST, in chunks.
#
# The collected values are applied as several smaller alternations rather than
# one expression per call. A kubeconfig or certificate mount contributes one
# branch per line, so a single alternation can grow past what sed will compile
# ("regular expression too big"). While the scrubber was fail-open that was a
# silent miss; now that every caller withholds on failure it would withhold the
# output of every run, which is the fastest way to get a scrubber switched off.
#
# Returns non-zero if any chunk fails, leaving DST for the caller to discard.
# With no collected values this is a plain copy, which is what the callers'
# previous empty-pattern branch did.
_scrub_values() {
    typeset _sv_src="$1"
    typeset _sv_dst="$2"
    cp "${_sv_src}" "${_sv_dst}" || return 1
    typeset _sv_chunk=
    for _sv_chunk in "${_secrets_pattern_arr[@]+"${_secrets_pattern_arr[@]}"}"; do
        sed -E -i "s/${_sv_chunk}/[REDACTED]/g" "${_sv_dst}" || return 1
    done
    return 0
}


# --- OPP placement snapshot (INTEROP-9711) --------------------------------
# The GRC suite relabels managedclusters/local-cluster into the global
# cluster set mid-run (audit event 5e5e5c9e on the 2026-11-11 OPP
# rehearsals). That empties the OPP placement, removes the replicated
# policies, and deletes the OperatorPolicy templates while the operators
# stay installed. Snapshot the OPP-relevant state BEFORE the suite so the
# post-suite block can restore the labels and assert the placement, and so
# the operator-policy inventory is captured before the detachment point
# instead of only in the late must-gather. Self-scoping: active only when
# the OPP placement exists, so other consumers of this step are unaffected.
_OPP_PLACEMENT_NS="open-cluster-management-global-set"
_OPP_PLACEMENT_NAME="placement-openshift-plus-hub"
_OPP_MC_NAME="local-cluster"
_OPP_LABEL_KEYS=("local-cluster" "cluster.open-cluster-management.io/clusterset" "cluster.open-cluster-management.io/clustersets")
# Staged outside ${ARTIFACT_DIR} and published at the end of the step, once
# every file in it has been through both scrub passes. Writing it straight into
# the upload directory meant each snapshot file sat there unredacted until the
# in-place scrub caught up -- and only the pre-suite *.json files were ever
# scrubbed at all, so 04-label-restore.log, 05-placement-status-post.json and
# 06-placementdecisions-post.json, all written after the suite from live oc
# output, were uploaded raw. The variable is read back by the label restore, so
# redirecting it here covers every writer and reader without touching them.
_OPP_EVIDENCE_STAGE="$(mktemp -d)"
_OPP_EVIDENCE_DIR="${_OPP_EVIDENCE_STAGE}/olm-evidence-pre-grc"
typeset -i _OPP_ACTIVE=0
typeset -i _OPP_QUERY_FAILED=0
typeset -i _OPP_POLICY_COUNT=-1
# Declared at script scope, not inside the snapshot block: the post-suite
# carrier reads it, so a declaration in the placement-present branch would
# leave it unbound (nounset) whenever that branch is not taken.
typeset -i _OPP_BASELINE_OK=0
# Same reason, and integer-typed so the '+=1' increments in the restore loop
# count rather than string-concatenating.
typeset -i _opp_restore_failures=0
# Helper for finding 4 (INTEROP-9741 hardening, step 6): single write site
# for 00-placement-query-error.log with both scrub passes. Takes the
# placement query rc and the stderr temp file path. On scrub failure the
# raw stderr is withheld and only the command, rc, and a note are written.
# Additional args (rc, src, label) append further query failures with their
# own command label and return code, each scrubbed with both passes.
_opp_write_query_error_log() {
    local _oqe_rc="$1"
    local _oqe_src="$2"
    local _oqe_tmp
    local _oqe_scrub_rc=0
    local _oqe_agg
    _oqe_tmp="$(mktemp)" || true
    _oqe_agg="$(mktemp)" || true
    mkdir -p "${_OPP_EVIDENCE_DIR}"
    : > "${_oqe_agg}" 2>/dev/null || true
    _scrub_values "${_oqe_src}" "${_oqe_tmp}" || _oqe_scrub_rc=$?
    if (( _oqe_scrub_rc == 0 )); then
        _scrub_leaktk_patterns -i "${_oqe_tmp}" 2>/dev/null || _oqe_scrub_rc=$?
    fi
    {
        echo "oc get placement -n${_OPP_PLACEMENT_NS} ${_OPP_PLACEMENT_NAME} failed with rc=${_oqe_rc}"
        if (( _oqe_scrub_rc == 0 )); then
            sed 's/^/  /' "${_oqe_tmp}"
        else
            echo "stderr withheld: scrubbing failed"
        fi
    } >> "${_oqe_agg}" 2>&1 || true
    rm -f "${_oqe_tmp}" 2>/dev/null || true
    if [[ $# -ge 5 ]]; then
        local _oqe2_rc="$3"
        local _oqe2_src="$4"
        local _oqe2_label="$5"
        _oqe_tmp="$(mktemp)" || true
        _oqe_scrub_rc=0
        _scrub_values "${_oqe2_src}" "${_oqe_tmp}" || _oqe_scrub_rc=$?
        if (( _oqe_scrub_rc == 0 )); then
            _scrub_leaktk_patterns -i "${_oqe_tmp}" 2>/dev/null || _oqe_scrub_rc=$?
        fi
        {
            echo "${_oqe2_label} failed with rc=${_oqe2_rc}"
            if (( _oqe_scrub_rc == 0 )); then
                sed 's/^/  /' "${_oqe_tmp}"
            else
                echo "stderr withheld: scrubbing failed"
            fi
        } >> "${_oqe_agg}" 2>&1 || true
        rm -f "${_oqe_tmp}" 2>/dev/null || true
    fi
    if [[ $# -ge 8 ]]; then
        local _oqe3_rc="$6"
        local _oqe3_src="$7"
        local _oqe3_label="$8"
        _oqe_tmp="$(mktemp)" || true
        _oqe_scrub_rc=0
        _scrub_values "${_oqe3_src}" "${_oqe_tmp}" || _oqe_scrub_rc=$?
        if (( _oqe_scrub_rc == 0 )); then
            _scrub_leaktk_patterns -i "${_oqe_tmp}" 2>/dev/null || _oqe_scrub_rc=$?
        fi
        {
            echo "${_oqe3_label} failed with rc=${_oqe3_rc}"
            if (( _oqe_scrub_rc == 0 )); then
                sed 's/^/  /' "${_oqe_tmp}"
            else
                echo "stderr withheld: scrubbing failed"
            fi
        } >> "${_oqe_agg}" 2>&1 || true
        rm -f "${_oqe_tmp}" 2>/dev/null || true
    fi
    cat "${_oqe_agg}" > "${_OPP_EVIDENCE_DIR}/00-placement-query-error.log" 2>&1 || true
    rm -f "${_oqe_agg}" 2>/dev/null || true
}
# Three-way placement probe. The previous form classified absence by grepping
# the probe stderr for "not found" strings, so a Forbidden response that
# mentioned a matching name was misread as absence and silently deactivated
# the OPP checks on a green run. Classify absent vs error via structured
# machine-readable queries with --ignore-not-found: rc=0 with non-empty
# output means the object exists (active); rc=0 with empty output means
# confirmed absence. A missing placement object, a missing namespace, or a
# cluster without the placements API each leave the lane inactive
# (preserving green non-OPP lanes). Any other failure, including Forbidden
# and any discovery-call error, surfaces as a failed check via
# _OPP_QUERY_FAILED.
_OPP_QUERY_LOG="$(mktemp)"
_OPP_QUERY_OUT="$(mktemp)"
_OPP_NS_LOG="$(mktemp)"
_OPP_API_LOG="$(mktemp)"
typeset -i _OPP_QUERY_RC=0
oc get placement "-n${_OPP_PLACEMENT_NS}" "${_OPP_PLACEMENT_NAME}" --ignore-not-found --request-timeout=30s -o name >"${_OPP_QUERY_OUT}" 2>"${_OPP_QUERY_LOG}" || _OPP_QUERY_RC=$?
if (( _OPP_QUERY_RC == 0 )); then
    if [[ -s "${_OPP_QUERY_OUT}" ]]; then
        _OPP_ACTIVE=1
        mkdir -p "${_OPP_EVIDENCE_DIR}"
        # 1. OperatorPolicy inventory (targeted extraction, INTEROP-9525 style:
        #    name + conditions only, no full resource dumps).
        oc get operatorpolicy -A --request-timeout=30s -o json 2>/dev/null | \
            python3 -c '
import json, sys
data = json.load(sys.stdin)
result = []
for i in data.get("items", []):
    result.append({
        "name": i["metadata"]["name"],
        "namespace": i["metadata"].get("namespace", ""),
        "conditions": i.get("status", {}).get("conditions")
    })
print(json.dumps(result, indent=2))
' > "${_OPP_EVIDENCE_DIR}/01-operatorpolicy.json" 2>&1
        _OPP_POLICY_COUNT="$(python3 -c '
import json, sys
try:
    print(len(json.load(open(sys.argv[1]))))
except Exception:
    print(-1)
' "${_OPP_EVIDENCE_DIR}/01-operatorpolicy.json")"
        echo "${_OPP_POLICY_COUNT}" > "${_OPP_EVIDENCE_DIR}/00-operatorpolicy-count.txt"
        # 2. local-cluster labels (the restore baseline for the post-suite block).
        oc get managedcluster "${_OPP_MC_NAME}" --request-timeout=30s -o json 2>/dev/null | \
            python3 -c '
import json, sys
d = json.load(sys.stdin)
print(json.dumps({
    "name": d["metadata"]["name"],
    "labels": d["metadata"].get("labels", {})
}, indent=2))
' > "${_OPP_EVIDENCE_DIR}/02-managedcluster-labels.json" 2>&1
        # 3. Placement status (pre-suite state) and the authoritative
        #    PlacementDecision resources (the placement controller writes
        #    selected cluster names there, not into Placement.status).
        oc get placement "-n${_OPP_PLACEMENT_NS}" "${_OPP_PLACEMENT_NAME}" --request-timeout=30s -o json 2>/dev/null | \
            python3 -c '
import json, sys
d = json.load(sys.stdin)
print(json.dumps({
    "name": d["metadata"]["name"],
    "namespace": d["metadata"]["namespace"],
    "status": d.get("status", {})
}, indent=2))
' > "${_OPP_EVIDENCE_DIR}/03-placement-status.json" 2>&1
        oc get placementdecision "-n${_OPP_PLACEMENT_NS}" -l "cluster.open-cluster-management.io/placement=${_OPP_PLACEMENT_NAME}" --request-timeout=30s -o json 2>/dev/null | \
            python3 -c '
import json, sys
d = json.load(sys.stdin)
result = []
for item in d.get("items", []):
    result.append({
        "name": item["metadata"]["name"],
        "decisions": item.get("status", {}).get("decisions")
    })
print(json.dumps(result, indent=2))
' > "${_OPP_EVIDENCE_DIR}/03-placementdecisions.json" 2>&1
        # Validate the label baseline now: an unreadable baseline must never be
        # interpreted as absent labels by the post-suite restore loop.
        typeset -i _OPP_BASELINE_OK=0
        if python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    raise SystemExit(0 if isinstance(d.get("labels"), dict) else 1)
except Exception:
    raise SystemExit(1)
' "${_OPP_EVIDENCE_DIR}/02-managedcluster-labels.json"; then
            _OPP_BASELINE_OK=1
        else
            echo "OPP label baseline unreadable; the post-suite restore will be skipped and reported as a failure"
        fi
        # The snapshot is NOT redacted in place here, deliberately.
        #
        # 02-managedcluster-labels.json is not only evidence: the post-suite
        # label restore reads it back to recover the original label values. A
        # redaction applied to it is a redaction applied to the restore input,
        # so a label value that matched a mounted secret would be written back
        # to the managed cluster as the literal "[REDACTED]".
        #
        # That was latent until now. While the value pass collected nothing
        # (the '-size -1M' defect fixed in this PR) it could never rewrite the
        # baseline; making the pass work is what would have armed it.
        #
        # The directory is staged outside ${ARTIFACT_DIR} and published at the
        # end of the step, where both passes are applied to a *copy*. Keeping
        # the staged original pristine therefore costs nothing: nothing
        # unredacted is ever uploaded, and the restore gets the real values.
        echo "OPP snapshot taken: ${_OPP_POLICY_COUNT} OperatorPolicy objects; labels and placement state in ${_OPP_EVIDENCE_DIR}"
    else
        echo "No OPP placement in ${_OPP_PLACEMENT_NS} (placement ${_OPP_PLACEMENT_NAME} not found); OPP checks inactive for this lane"
    fi
else
    # Probe failed with rc!=0; verify the other two absence shapes with
    # structured discovery calls. Only confirmed absence leaves the lane
    # inactive; every other result, including Forbidden and discovery errors,
    # takes the query-failure path.
    _OPP_NS_OUT="$(mktemp)"
    typeset -i _OPP_NS_RC=0
    oc get namespace "${_OPP_PLACEMENT_NS}" --ignore-not-found --request-timeout=30s -o name >"${_OPP_NS_OUT}" 2>"${_OPP_NS_LOG}" || _OPP_NS_RC=$?
    if (( _OPP_NS_RC == 0 )) && [[ ! -s "${_OPP_NS_OUT}" ]]; then
        echo "No OPP placement in ${_OPP_PLACEMENT_NS} (namespace ${_OPP_PLACEMENT_NS} not found); OPP checks inactive for this lane"
        rm -f "${_OPP_NS_OUT}"
    elif (( _OPP_NS_RC != 0 )); then
        _OPP_QUERY_FAILED=1
        _opp_write_query_error_log "${_OPP_QUERY_RC}" "${_OPP_QUERY_LOG}" "${_OPP_NS_RC}" "${_OPP_NS_LOG}" "oc get namespace ${_OPP_PLACEMENT_NS}"
        echo "ERROR: OPP placement query failed (rc=${_OPP_QUERY_RC}); a failed query is not a lane without OPP, so the OPP checks will run and report this as a failure. See co-located 00-placement-query-error.log" >&2
        rm -f "${_OPP_NS_OUT}"
    else
        rm -f "${_OPP_NS_OUT}"
        _OPP_API_OUT="$(mktemp)"
        typeset -i _OPP_API_RC=0
        oc api-resources --api-group=cluster.open-cluster-management.io --request-timeout=30s -o name >"${_OPP_API_OUT}" 2>"${_OPP_API_LOG}" || _OPP_API_RC=$?
        if (( _OPP_API_RC == 0 )); then
            if ! grep -q "placements" "${_OPP_API_OUT}"; then
                echo "No OPP placement in ${_OPP_PLACEMENT_NS} (placements API not found); OPP checks inactive for this lane"
            else
                _OPP_QUERY_FAILED=1
                _opp_write_query_error_log "${_OPP_QUERY_RC}" "${_OPP_QUERY_LOG}" "${_OPP_API_RC}" "${_OPP_API_LOG}" "oc api-resources --api-group=cluster.open-cluster-management.io"
                echo "ERROR: OPP placement query failed (rc=${_OPP_QUERY_RC}); a failed query is not a lane without OPP, so the OPP checks will run and report this as a failure. See co-located 00-placement-query-error.log" >&2
            fi
        else
            _OPP_QUERY_FAILED=1
            _opp_write_query_error_log "${_OPP_QUERY_RC}" "${_OPP_QUERY_LOG}" "${_OPP_API_RC}" "${_OPP_API_LOG}" "oc api-resources --api-group=cluster.open-cluster-management.io"
            echo "ERROR: OPP placement query failed (rc=${_OPP_QUERY_RC}); a failed query is not a lane without OPP, so the OPP checks will run and report this as a failure. See co-located 00-placement-query-error.log" >&2
        fi
        rm -f "${_OPP_API_OUT}"
    fi
fi
rm -f "${_OPP_QUERY_OUT}" "${_OPP_QUERY_LOG}" "${_OPP_NS_LOG}" "${_OPP_API_LOG}"

# Run the test suite with all output captured to a temp file.
_grc_raw_log="$(mktemp)"
typeset -i _test_rc=0
./execute_grc_interop_commands.sh > "${_grc_raw_log}" 2>&1 || _test_rc=$?

# --- Pass 1: VALUE-BASED scrub (known secret literals) --------------------
typeset -i _grc_scrub_failed=0
_grc_scrubbed_log="$(mktemp)"
_scrub_values "${_grc_raw_log}" "${_grc_scrubbed_log}" || _grc_scrub_failed=1
rm -f "${_grc_raw_log}"

# --- Pass 2: PATTERN-BASED scrub (leaktk-gcs-filter triggers) -------------
# NOTE: The sed patterns below deliberately use character-class tricks like
# "Authorizatio[n]" so that the patterns do not match THEMSELVES when
# ci-operator embeds this script in pods.json / pod spec, which leaktk also
# scans.
_grc_pattern_scrubbed="$(mktemp)"
if ! _scrub_leaktk_patterns "${_grc_scrubbed_log}" > "${_grc_pattern_scrubbed}"; then
    _grc_scrub_failed=1
    rm -f "${_grc_pattern_scrubbed}"
else
    mv "${_grc_pattern_scrubbed}" "${_grc_scrubbed_log}"
fi

# Write scrubbed output to $ARTIFACT_DIR so it is uploaded to GCS.
# NOTE: Files in $ARTIFACT_DIR are still subject to BOTH censoring layers
# (Prow sidecar inline replacement AND leaktk-gcs-filter post-upload
# pattern scan).  The scrubbing above is required to prevent either layer
# from replacing the entire file with the 76-byte redaction notice.
#
# Fail closed. The previous behaviour on a Pass-2 failure was to keep and
# publish the Pass-1 log "to avoid data loss", which published a file that one
# of the two required passes had never cleared. Losing a log is recoverable by
# re-running the lane; publishing an unscrubbed one is not.
if (( _grc_scrub_failed )); then
    _grc_withheld="ERROR: redaction of the GRC suite output failed; the entire log has been withheld from both the step log and \${ARTIFACT_DIR} rather than published partially scrubbed. Re-run the lane to recover the output."
    printf '%s\n' "${_grc_withheld}" > "${ARTIFACT_DIR}/grc-test-output.log" || true
    printf '%s\n' "${_grc_withheld}" >&2
else
    cp "${_grc_scrubbed_log}" "${ARTIFACT_DIR}/grc-test-output.log"

    # Also emit to stdout (for build-log.txt, best-effort).
    cat "${_grc_scrubbed_log}"
fi
rm -f "${_grc_scrubbed_log}"
set -x  # Re-enable tracing

# Scrub cypress test results before copying to ARTIFACT_DIR.
#
# Fail closed, as for the suite log above: a report reaches ${ARTIFACT_DIR}
# only when BOTH passes succeeded. Both loops below run in a 'find | while'
# subshell, so a failure cannot be recorded in a variable; each withheld
# report is appended to the manifest instead, and the manifest is folded back
# into _grc_scrub_failed once the loops have finished.
# Staged, not written straight into ${ARTIFACT_DIR}: its entries are
# runner-generated paths, so an unscrubbed manifest sitting in the upload
# directory is the same exposure as an unscrubbed report. Published at the end
# of the step once it has been through both passes.
_grc_withheld_manifest="$(mktemp)"
set +x  # sed patterns reference escaped secret values
find test-output/cypress -type f -print0 2>/dev/null | \
    while IFS= read -r -d '' _cy; do
        _cy_tmp="$(mktemp)"
        _cy_ok=1
        # Pass 1: value-based scrub
        _scrub_values "$_cy" "$_cy_tmp" || _cy_ok=0
        # Pass 2: pattern-based scrub
        _cy_rel="${_cy#test-output/}"
        if (( _cy_ok )) && _scrub_leaktk_patterns -i "$_cy_tmp"; then
            mkdir -p "$ARTIFACT_DIR/$(dirname "$_cy_rel")"
            cp "$_cy_tmp" "$ARTIFACT_DIR/$_cy_rel"
        else
            printf '%s\t%s\n' "scrub-failed" "$_cy_rel" >> "${_grc_withheld_manifest}"
        fi
        rm -f "$_cy_tmp"
    done
set -x

# Broaden JUnit/XML collection: search for any XML result files that may live
# outside the cypress/ subtree (e.g. mocha, jest, or custom reporters).
set +x  # sed patterns reference escaped secret values
find test-output -name '*.xml' -not -path 'test-output/cypress/*' -print0 2>/dev/null | \
    while IFS= read -r -d '' _xml; do
        _xml_tmp="$(mktemp)"
        _xml_ok=1
        # Pass 1: value-based scrub
        _scrub_values "$_xml" "$_xml_tmp" || _xml_ok=0
        # Pass 2: pattern-based scrub
        if (( _xml_ok )) && _scrub_leaktk_patterns -i "$_xml_tmp"; then
            cp --backup=numbered "$_xml_tmp" "$ARTIFACT_DIR/$(basename "$_xml")"
        else
            printf '%s\t%s\n' "scrub-failed" "$_xml" >> "${_grc_withheld_manifest}"
        fi
        rm -f "$_xml_tmp"
    done
set -x

# Fold the subshell loops' outcome back into the step-level failure flag.
if [[ -s "${_grc_withheld_manifest}" ]]; then
    _grc_scrub_failed=1
    echo "ERROR: redaction failed for one or more reports; they were withheld from ${ARTIFACT_DIR}. See withheld-reports.txt" >&2
fi

# Rewrite JUnit classname to step name (INTEROP-9729): preserve name and suite
python3 <<'PYEOF' 2>/dev/null || true
import os, pathlib, xml.etree.ElementTree as ET
artifact_dir = os.environ.get("ARTIFACT_DIR", "/tmp/artifacts")
candidates = []
for base in ["test-output", "test-output/cypress", artifact_dir, f"{artifact_dir}/cypress"]:
    try:
        candidates.extend(pathlib.Path(base).rglob("*.xml"))
    except Exception:
        continue
# Also handle any xml that was copied to artifact dir with different names
seen = set()
for jf in candidates:
    if str(jf) in seen:
        continue
    seen.add(str(jf))
    try:
        tree = ET.parse(str(jf))
        root = tree.getroot()
        changed = 0
        for tc in root.iter("testcase"):
            tc.set("classname", "acm-tests-grc")
            changed += 1
        if changed:
            tree.write(str(jf), encoding="utf-8", xml_declaration=True)
    except Exception:
        continue
PYEOF

# --- OPP placement restore and assert (INTEROP-9711) ----------------------
# Restore the local-cluster labels the GRC suite may have changed (the
# exclusive clusterset label was moved to global mid-suite), wait for the
# OPP placement to re-select local-cluster, and record both checks as JUnit
# rows so prow and the run gates see the outcome. The emitted suite name is
# short; on lanes with MAP_TESTS=true the ExitTrap merge prefixes it with
# the Component Readiness prefix for this step.
if [[ "${_OPP_ACTIVE}" -eq 1 || "${_OPP_QUERY_FAILED}" -eq 1 ]]; then
    _opp_xesc() {
        printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
    }
    # Read one label as "<present><value>": a leading 1 or 0 says whether the
    # key exists on the object, and everything after it is the value.
    #
    # A bare value cannot carry that distinction. An absent label and a
    # present-but-empty one (key="" is legal in Kubernetes) both read as "",
    # which made the two states interchangeable in both loops below: a
    # baseline holding key="" against a drifted key=foo took the "empty means
    # absent" branch and DELETED the key instead of setting it empty, and the
    # verification loop then compared "" to "" and reported the cluster as
    # restored. Presence is its own field now, and the two loops compare the
    # combined string so a presence change cannot read as a match.
    #
    # Neither reader swallows exceptions: an unreadable baseline or a failed
    # oc call exits non-zero, and the caller skips the key and counts a
    # failure rather than guessing at a value it could not read.
    _opp_read_baseline_label() {
        python3 -c '
import json, sys
labels = json.load(open(sys.argv[1])).get("labels") or {}
key = sys.argv[2]
if key in labels:
    value = labels[key]
    sys.stdout.write("1" + ("" if value is None else str(value)))
else:
    sys.stdout.write("0")
' "${_OPP_EVIDENCE_DIR}/02-managedcluster-labels.json" "$1"
    }
    _opp_read_live_label() {
        oc get managedcluster "${_OPP_MC_NAME}" -o json | python3 -c '
import json, sys
labels = json.load(sys.stdin)["metadata"].get("labels") or {}
key = sys.argv[1]
if key in labels:
    value = labels[key]
    sys.stdout.write("1" + ("" if value is None else str(value)))
else:
    sys.stdout.write("0")
' "$1"
    }
    # Restore drifted OPP-relevant labels from the pre-suite snapshot.
    # Only a validated baseline may drive label mutations: an unreadable
    # baseline skips the restore entirely and is reported as a failure.
    if [[ "${_OPP_BASELINE_OK}" -ne 1 ]]; then
        echo "=== OPP label restore skipped: baseline snapshot unreadable $(date -u '+%Y-%m-%dT%H:%M:%SZ') ===" > "${_OPP_EVIDENCE_DIR}/04-label-restore.log"
    else
    {
        echo "=== OPP label restore $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="
        # Read failures are reported and skipped, never silently treated as
        # an absent label, and presence is tracked separately from the value;
        # see the reader helpers above for why both matter.
        for _opp_key in "${_OPP_LABEL_KEYS[@]}"; do
            _opp_pre_rc=0
            _opp_pre_raw="$(_opp_read_baseline_label "${_opp_key}")" || _opp_pre_rc=$?
            if (( _opp_pre_rc != 0 )); then
                echo "ERROR: baseline unreadable for label ${_opp_key} (rc=${_opp_pre_rc}); refusing to restore it rather than risk deleting it"
                _opp_restore_failures+=1
                continue
            fi
            _opp_pre_present="${_opp_pre_raw:0:1}"
            _opp_pre="${_opp_pre_raw:1}"

            _opp_cur_rc=0
            _opp_cur_raw="$(_opp_read_live_label "${_opp_key}")" || _opp_cur_rc=$?
            if (( _opp_cur_rc != 0 )); then
                echo "ERROR: could not read the current value of label ${_opp_key} (rc=${_opp_cur_rc}); skipping it"
                _opp_restore_failures+=1
                continue
            fi
            _opp_cur_present="${_opp_cur_raw:0:1}"
            _opp_cur="${_opp_cur_raw:1}"

            # One comparison over the combined presence+value string, so a
            # key that only changed presence is still seen as drifted.
            if [[ "${_opp_pre_raw}" != "${_opp_cur_raw}" ]]; then
                echo "restoring label ${_opp_key}: present=${_opp_cur_present} '${_opp_cur}' -> present=${_opp_pre_present} '${_opp_pre}'"
                _opp_label_rc=0
                if [[ "${_opp_pre_present}" == "0" ]]; then
                    # Absent in the baseline: remove the key.
                    oc label managedclusters "${_OPP_MC_NAME}" "${_opp_key}-" --overwrite || _opp_label_rc=$?
                else
                    # Present in the baseline, including with an empty value,
                    # which 'key=' sets without removing the key.
                    oc label managedclusters "${_OPP_MC_NAME}" "${_opp_key}=${_opp_pre}" --overwrite || _opp_label_rc=$?
                fi
                if (( _opp_label_rc != 0 )); then
                    echo "ERROR: failed to write label ${_opp_key} (rc=${_opp_label_rc})"
                    _opp_restore_failures+=1
                fi
            fi
        done

        # Verify the labels actually hold the baseline values. A clean run of
        # the loop above is not evidence of a restored cluster: an oc write can
        # report success and still be rejected by a webhook or raced by the
        # suite, and the placement check alone does not prove the labels match.
        echo "=== verifying restored labels $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="
        for _opp_key in "${_OPP_LABEL_KEYS[@]}"; do
            _opp_vrfy_rc=0
            _opp_want_raw="$(_opp_read_baseline_label "${_opp_key}")" || _opp_vrfy_rc=$?
            _opp_got_raw="$(_opp_read_live_label "${_opp_key}")" || _opp_vrfy_rc=$?
            if (( _opp_vrfy_rc != 0 )); then
                echo "ERROR: could not verify label ${_opp_key} (rc=${_opp_vrfy_rc})"
                _opp_restore_failures+=1
                continue
            fi
            # Compare presence and value together. Comparing values alone let
            # a deleted key match a baseline that held it with an empty value.
            if [[ "${_opp_want_raw}" != "${_opp_got_raw}" ]]; then
                echo "ERROR: label ${_opp_key} not restored: expected present=${_opp_want_raw:0:1} '${_opp_want_raw:1}', found present=${_opp_got_raw:0:1} '${_opp_got_raw:1}'"
                _opp_restore_failures+=1
            else
                echo "label ${_opp_key} verified as present=${_opp_got_raw:0:1} '${_opp_got_raw:1}'"
            fi
        done
    } > "${_OPP_EVIDENCE_DIR}/04-label-restore.log" 2>&1
    fi

    # Wait (bounded, up to 5 minutes) for the placement to re-select
    # local-cluster after the label restore. The placement controller
    # records selected cluster names in PlacementDecision resources, not
    # in Placement.status; check the decisions first and fall back to the
    # Placement status fields for older API shapes.
    typeset -i _opp_sel=0
    _opp_start_epoch="$(date +%s)"
    _opp_deadline="$((_opp_start_epoch + 300))"
    while (( $(date +%s) < _opp_deadline )); do
        _opp_dec="no"
        _opp_remain=$((_opp_deadline - $(date +%s)))
        if (( _opp_remain <= 0 )); then
            break
        fi
        _opp_timeout=$(( _opp_remain < 30 ? _opp_remain : 30 ))
        if [[ "$(oc get placementdecision "-n${_OPP_PLACEMENT_NS}" -l "cluster.open-cluster-management.io/placement=${_OPP_PLACEMENT_NAME}" --request-timeout=${_opp_timeout}s -o json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    names = []
    for item in d.get("items", []):
        for dec in item.get("status", {}).get("decisions", []) or []:
            if dec.get("clusterName"):
                names.append(dec["clusterName"])
    print("yes" if "local-cluster" in names else "no")
except Exception:
    print("no")
')" == "yes" ]]; then
            _opp_dec="yes"
        else
            if (( $(date +%s) >= _opp_deadline )); then
                break
            fi
            _opp_remain=$((_opp_deadline - $(date +%s)))
            if (( _opp_remain <= 0 )); then
                break
            fi
            _opp_timeout=$(( _opp_remain < 30 ? _opp_remain : 30 ))
            _opp_dec="$(oc get placement "-n${_OPP_PLACEMENT_NS}" "${_OPP_PLACEMENT_NAME}" --request-timeout=${_opp_timeout}s -o json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    s = d.get("status", {})
    names = s.get("clusterNames")
    if names is None:
        names = [x.get("clusterName") for x in s.get("decisions", []) or []]
    print("yes" if "local-cluster" in [n for n in names if n] else "no")
except Exception:
    print("no")
')"
        fi
        if (( $(date +%s) >= _opp_deadline )); then
            break
        fi
        if [[ "${_opp_dec}" == "yes" ]]; then
            _opp_sel=1
            break
        fi
        _opp_remain=$((_opp_deadline - $(date +%s)))
        if (( _opp_remain <= 0 )); then
            break
        fi
        _opp_sleep=$(( _opp_remain < 10 ? _opp_remain : 10 ))
        sleep "${_opp_sleep}"
    done

    # Post-suite placement state and decisions as evidence.
    oc get placement "-n${_OPP_PLACEMENT_NS}" "${_OPP_PLACEMENT_NAME}" --request-timeout=30s -o json 2>/dev/null | \
        python3 -c '
import json, sys
d = json.load(sys.stdin)
print(json.dumps({
    "name": d["metadata"]["name"],
    "namespace": d["metadata"]["namespace"],
    "status": d.get("status", {})
}, indent=2))
' > "${_OPP_EVIDENCE_DIR}/05-placement-status-post.json" 2>&1
    oc get placementdecision "-n${_OPP_PLACEMENT_NS}" -l "cluster.open-cluster-management.io/placement=${_OPP_PLACEMENT_NAME}" --request-timeout=30s -o json 2>/dev/null | \
        python3 -c '
import json, sys
d = json.load(sys.stdin)
result = []
for item in d.get("items", []):
    result.append({
        "name": item["metadata"]["name"],
        "decisions": item.get("status", {}).get("decisions")
    })
print(json.dumps(result, indent=2))
' > "${_OPP_EVIDENCE_DIR}/06-placementdecisions-post.json" 2>&1

    # JUnit rows for the checks (INTEROP-9711 done-when evidence).
    typeset -i _opp_inv_ok=0
    if [[ "${_OPP_POLICY_COUNT}" -gt 0 ]]; then
        _opp_inv_ok=1
    fi
    typeset -i _opp_base_ok="${_OPP_BASELINE_OK}"
    # The restore result is its own check. Placement recovery was the only
    # post-suite signal, and a placement can re-select local-cluster while a
    # label this step was meant to put back is still wrong or missing.
    # A skipped restore is not a passing one: when the baseline was unreadable
    # the loop never ran, so a zero failure count means "nothing was attempted"
    # rather than "everything was put back".
    typeset -i _opp_labels_ok=0
    if (( _opp_restore_failures == 0 )) && [[ "${_OPP_BASELINE_OK}" -eq 1 ]]; then
        _opp_labels_ok=1
    fi
    typeset -i _opp_failures=$(( (1 - _opp_inv_ok) + (1 - _opp_sel) + (1 - _opp_base_ok) + (1 - _opp_labels_ok) ))
    set +x  # keep xtrace out of the JUnit artifact
    _opp_junit="${ARTIFACT_DIR}/junit_grc_placement_restore.xml"
    typeset -i _opp_junit_write_rc=0
    {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo "<testsuite name=\"grc-placement-restore\" tests=\"4\" failures=\"${_opp_failures}\">"
        echo "  <testcase classname=\"grc-placement-restore\" name=\"labels-restored-and-verified\">"
        if [[ "${_opp_labels_ok}" -ne 1 ]]; then
            echo "    <failure message=\"$(_opp_xesc "${_opp_restore_failures} label restore or verification failure(s); the local-cluster labels were not confirmed to match the pre-suite baseline. See 04-label-restore.log in this step's artifacts")\"></failure>"
        fi
        echo "  </testcase>"
        echo "  <testcase classname=\"grc-placement-restore\" name=\"operatorpolicy-inventory-nonempty\">"
        if [[ "${_opp_inv_ok}" -ne 1 ]]; then
            if [[ "${_OPP_QUERY_FAILED}" -eq 1 ]]; then
                echo "    <failure message=\"$(_opp_xesc "pre-GRC capture never ran: the OPP placement query failed (rc=${_OPP_QUERY_RC}); see 00-placement-query-error.log")\"></failure>"
            else
                echo "    <failure message=\"$(_opp_xesc "operatorpolicy inventory at pre-GRC capture: ${_OPP_POLICY_COUNT} objects")\"></failure>"
            fi
        fi
        echo "  </testcase>"
        echo "  <testcase classname=\"grc-placement-restore\" name=\"label-baseline-readable\">"
        if [[ "${_opp_base_ok}" -ne 1 ]]; then
            echo "    <failure message=\"$(_opp_xesc "pre-suite local-cluster label snapshot unreadable; the label restore was skipped")\"></failure>"
        fi
        echo "  </testcase>"
        echo "  <testcase classname=\"grc-placement-restore\" name=\"placement-selects-local-cluster\">"
        if [[ "${_opp_sel}" -ne 1 ]]; then
            echo "    <failure message=\"$(_opp_xesc "placement ${_OPP_PLACEMENT_NAME} does not select ${_OPP_MC_NAME} after the GRC suite: selection could not be verified within 5 minutes; see 04-label-restore.log, 05-placement-status-post.json and 06-placementdecisions-post.json in this step artifacts")\"></failure>"
        fi
        echo "  </testcase>"
        echo "</testsuite>"
    } > "${_opp_junit}" || _opp_junit_write_rc=1
    if (( _opp_junit_write_rc != 0 )) || [[ ! -s "${_opp_junit}" ]] || ! tail -n1 "${_opp_junit}" 2>/dev/null | grep -qF "</testsuite>"; then
        echo "ERROR: failed to write JUnit report ${_opp_junit} (write rc=${_opp_junit_write_rc})" >&2
        if [[ "${_test_rc}" -eq 0 ]]; then
            _test_rc=1
        fi
    fi
    set -x  # re-enable tracing
    if [[ "${_opp_failures}" -gt 0 ]]; then
        echo "OPP placement checks FAILED; see ${_opp_junit}" >&2
        if [[ "${_test_rc}" -eq 0 ]]; then
            _test_rc=1
        fi
    fi
fi

# --- Publish the OPP snapshot ----------------------------------------------
# Everything written to the staging directory during this run goes through both
# passes here, and only cleared files are moved into ${ARTIFACT_DIR}. This is
# the last writer, so nothing is added after the scrub.
if [[ -d "${_OPP_EVIDENCE_DIR}" ]]; then
    set +x  # sed patterns reference escaped secret values
    _opp_pub_dir="${ARTIFACT_DIR}/olm-evidence-pre-grc"
    mkdir -p "${_opp_pub_dir}"
    while IFS= read -r -d '' _opp_pub_f; do
        _opp_pub_rel="${_opp_pub_f#"${_OPP_EVIDENCE_DIR}"/}"
        _opp_pub_tmp="$(mktemp)"
        _opp_pub_ok=1
        _scrub_values "${_opp_pub_f}" "${_opp_pub_tmp}" || _opp_pub_ok=0
        if (( _opp_pub_ok )) && _scrub_leaktk_patterns -i "${_opp_pub_tmp}"; then
            mkdir -p "${_opp_pub_dir}/$(dirname "${_opp_pub_rel}")"
            cp "${_opp_pub_tmp}" "${_opp_pub_dir}/${_opp_pub_rel}"
        else
            _grc_scrub_failed=1
            printf '%s\t%s\n' "scrub-failed" "olm-evidence-pre-grc/${_opp_pub_rel}" >> "${_grc_withheld_manifest}"
        fi
        rm -f "${_opp_pub_tmp}"
    done < <(find "${_OPP_EVIDENCE_DIR}" -type f -print0)
    set -x
fi
rm -rf "${_OPP_EVIDENCE_STAGE}"

# Publish the withheld-report manifest last, after every writer above. Scrub it
# like any other published text; if its own redaction fails, publish only the
# reason codes and their counts so a reviewer still learns something was held
# back without any runner-generated path being republished.
if [[ -s "${_grc_withheld_manifest}" ]]; then
    set +x  # sed patterns reference escaped secret values
    _grc_man_tmp="$(mktemp)"
    _grc_man_ok=1
    _scrub_values "${_grc_withheld_manifest}" "${_grc_man_tmp}" || _grc_man_ok=0
    if (( _grc_man_ok )) && _scrub_leaktk_patterns -i "${_grc_man_tmp}"; then
        cp "${_grc_man_tmp}" "${ARTIFACT_DIR}/withheld-reports.txt"
    else
        _grc_scrub_failed=1
        # Count the fixed reason codes explicitly rather than deriving the
        # summary from the manifest's own text. 'cut | sort | uniq -c' looks
        # safe because field 1 is always one of our codes, but the field split
        # is driven by runner-generated paths: a filename containing a tab or
        # a newline shifts the columns and republishes runner text in a
        # fallback whose whole purpose is to avoid exactly that. Only literal
        # code names and integers are emitted below.
        {
            for _grc_reason in scrub-failed unreviewed-format malformed-after-scrub; do
                _grc_reason_n="$(grep -c "^${_grc_reason}$(printf '\t')" "${_grc_withheld_manifest}")" || _grc_reason_n=0
                if (( _grc_reason_n > 0 )); then
                    printf '%s\t%s\n' "${_grc_reason_n}" "${_grc_reason}"
                fi
            done
        } > "${ARTIFACT_DIR}/withheld-reports.txt" || true
    fi
    rm -f "${_grc_man_tmp}"
    set -x
fi
rm -f "${_grc_withheld_manifest}"

# A redaction failure is a step failure. Withholding the log quietly would let
# a run whose output was suppressed read as green, which is how a scrubber
# stops being maintained.
if (( _grc_scrub_failed )); then
    cat > "${ARTIFACT_DIR}/junit_acm-tests-grc-redaction.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="acm-tests-grc-redaction" tests="1" failures="1" errors="0" skipped="0" time="0">
  <testcase name="acm-tests-grc: output redaction" classname="acm-tests-grc" time="0">
    <failure message="redaction failed; output withheld" type="scrub-failure">A scrub pass failed, so the GRC suite output was withheld from the step log and the artifact directory instead of being published partially scrubbed.</failure>
  </testcase>
</testsuite>
EOF
    echo "ERROR: redaction failed; failing the step (INTEROP-9597)." >&2
    if [[ "${_test_rc}" -eq 0 ]]; then
        _test_rc=1
    fi
fi

exit "${_test_rc}"
