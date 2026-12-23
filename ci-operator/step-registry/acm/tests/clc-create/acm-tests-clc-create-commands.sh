#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit

# --- Variables ---
typeset secretsDir="/tmp/secrets"
typeset optionFile="./options.yaml"
typeset awsCredFile="${CLUSTER_PROFILE_DIR}/.awscred"

# --- JUnit carrier: suite-name remap wiring (INTEROP-9665, INTEROP-9580) ---
# The cypress runner emits one JUnit document per spec (and republishes the
# same bytes under several report paths) whose suite names are the spec's
# cypress describe blocks ("Root Suite", "create clusters", ...). Those names
# match no registered CR matcher, so attribution lands on Unknown. When the
# lane asks for test mapping, merge the reports into one document and rename
# every suite component-first per ADR 0007 SS2:
#
#   lp-interop--ACM--OPP--<original suite name>
#
# The prefix is lane-driven ($LP_QE__CR__TS_NAME__PFX__ACM), not baked: this
# step is shared with lanes that must keep their unprefixed names. Same wiring
# as acm-tests-grc / acm-tests-alc (openshift/release#87932).
if [[ "${MAP_TESTS:-false}" == "true" ]]; then
    eval "$(
        typeset -a _fURL=()
        type -t wget 1>/dev/null && _fURL=(wget --timeout=30 -qO-) || _fURL=(curl --connect-timeout 10 --max-time 30 -fsSL)
        "${_fURL[@]}" \
            https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/be37e2f29a26c03f10dbcf27447f59db1df717bb/libs/bash/ci-operator/interop/common/ExitTrap--PostProcessPrep.sh
    )"
    if type -t ExitTrap--PostProcessPrep 1>/dev/null; then
        # shellcheck disable=SC2154
        trap '
            _clc_create_trap_rc=$?
            _clc_create_helper_rc=0
            set +e
            LP_IO__ET_PPP__NEW_TS_NAME="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}%s" \
                ExitTrap--PostProcessPrep junit--acm__tests__clc-create.xml
            _clc_create_helper_rc=$?
            # Remove degenerate zero-byte wrapper (rule-194b empty carrier; INTEROP-9665d)
            if [[ -f "${ARTIFACT_DIR}/junit--acm__tests__clc-create.xml" && ! -s "${ARTIFACT_DIR}/junit--acm__tests__clc-create.xml" ]]; then
                rm -f "${ARTIFACT_DIR}/junit--acm__tests__clc-create.xml"
            fi
            if [[ -f "${SHARED_DIR}/junit--acm__tests__clc-create.xml" && ! -s "${SHARED_DIR}/junit--acm__tests__clc-create.xml" ]]; then
                rm -f "${SHARED_DIR}/junit--acm__tests__clc-create.xml"
            fi
            if (( _clc_create_helper_rc != 0 )); then
                exit ${_clc_create_helper_rc}
            fi
            exit ${_clc_create_trap_rc}
        ' EXIT
    else
        echo "WARNING: ExitTrap--PostProcessPrep not available, skipping junit remapping" >&2
    fi
fi

# Get the creds from ACMQE CI vault and run the automation on pre-existing HUB
if [[ "${SKIP_OCP_DEPLOY:-false}" == "true" ]]; then
    : "------------ Skipping OCP Deploy = ${SKIP_OCP_DEPLOY} ------------"
    cp "${secretsDir}/ci/kubeconfig" "${SHARED_DIR}/kubeconfig"
    cp "${secretsDir}/ci/kubeadmin-password" "${SHARED_DIR}/kubeadmin-password"
fi

cp "${secretsDir}/clc-interop/secret-options-yaml" "${optionFile}"

# Update the AWS credentials in options.yaml from cluster profile
if [[ -f "${awsCredFile}" ]]; then
    typeset awsAccKeyID=
    typeset awsAccKeyToken=

    set +x
    awsAccKeyID="$(sed -nE 's/^\s*aws_access_key_id\s*=\s*//p;T;q' "${awsCredFile}")"
    awsAccKeyToken="$(sed -nE 's/^\s*aws_secret_access_key\s*=\s*//p;T;q' "${awsCredFile}")"

    [ -n "${awsAccKeyID}" ] && [ -n "${awsAccKeyToken}" ]

    echo "Updating credentials in ${optionFile}..."
    yq -o json eval . "${optionFile}" |
    jq -c \
          --arg awsAccKeyID "${awsAccKeyID}" \
          --arg awsAccKeyToken "${awsAccKeyToken}" \
        '
          .options.connections.apiKeys.aws|=(
                .awsAccessKeyID=$awsAccKeyID |
                .awsSecretAccessKeyID=$awsAccKeyToken
            )
        ' |
    yq -p json -o yaml eval . > "${optionFile}.tmp"
    mv -f "${optionFile}.tmp" "${optionFile}"
    set -x

    unset awsAccKeyID awsAccKeyToken
fi

: "Executing CLC interop commands..."
set +x
export CYPRESS_OPTIONS_HUB_PASSWORD=
CYPRESS_OPTIONS_HUB_PASSWORD="$(cat "${SHARED_DIR}/kubeadmin-password")"
set -x

set +x
typeset -i _test_rc=0
CYPRESS_BASE_URL="$(oc whoami --show-console)" \
CYPRESS_HUB_API_URL="$(oc whoami --show-server)" \
CYPRESS_CLC_OCP_IMAGE_VERSION="$(cat "${secretsDir}/clc/ocp_image_version")" \
CLOUD_PROVIDERS="$(cat "${secretsDir}/clc/ocp_cloud_providers")" \
bash +x ./execute_clc_interop_commands.sh || _test_rc=$?
set -x

unset CYPRESS_OPTIONS_HUB_PASSWORD

# INTEROP-9749: tag CLC-created opp-aws-* VPCs with expirationDate for collector GC.
# Leak evidence: 15 untagged opp-aws-* clusters (4 full + 11 shells, all us-east-2)
# cleaned in INTEROP-9746; creator identified as CLC Hive/CAPI path which never runs
# ipi-conf-aws (spoke evidence: acm-interop-p2p-cluster-install has no userTags;
# CLC path is same defect class: options.yaml has no tag surface, confirmed in
# 07-clc-tag-surface-recon.md §3).
# Mechanism: Hive ClusterDeployment -> install-config.yaml rendered server-side by
# Hive, never via ipi-conf-aws-commands.sh:33,272-273, so VPCs lack expirationDate
# and are invisible to aws-deprovision-collector (collector-commands.sh:209).
# Fix: post-creation aws ec2 create-tags after CLC automation returns, using the
# hub kubeconfig (oc get clusterdeployments) + AWS creds already in CLUSTER_PROFILE_DIR/.awscred.
# TTL 8h (date -d '8 hours' --iso=minutes --utc) gives 5h+ headroom over greens 45-48m
# / watchdog-capped 75m and matches ipi-conf-aws house convention; collector adds
# 30m grace via CLUSTER_TTL="30 minutes ago" -> reap >=8.5h after creation.
# Landing spot: step-wrapper fallback (c): rhpit/interop-tests is a near-empty shim
# (no execute_clc_interop_commands.sh in any branch: main/ascerra/PR heads all 4 files)
# and stolostron/clc-ui-e2e is private (404 via gh api repos/stolostron/clc-ui-e2e).
# This wrapper is team-owned (OWNERS cspi-qe-ocp-lp/dtthuynh/vboulos), runs even when
# automation returns nonzero (_test_rc captured), and is the only guaranteed-landable
# spot this cycle. Upstream image fix (stolostron/clc-ui-e2e) should follow.
# Limitation: hard pod aborts (8h timeout, node eviction) before this block never tag;
# the collector periodic (INTEROP-9751) plus eventual upstream fix close that window.
: "Tagging CLC-created opp-aws-* VPCs with expirationDate for collector GC (INTEROP-9749)..."
set +e
# Credentials for aws CLI: same file the step injects into options.yaml.
export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR:-}/.awscred"
export AWS_CONFIG_FILE="/var/run/secrets/aws/config/config"
typeset expirationDate=""
typeset _clc_tag_skip_reason=""
expirationDate="$(date -d '8 hours' --iso=minutes --utc 2>/dev/null)" || true
if [[ -z "${expirationDate:-}" ]]; then
    _clc_tag_skip_reason="failed to compute expirationDate"
    echo "WARNING: failed to compute expirationDate, skipping VPC tagging" >&2
elif [[ ! -f "${AWS_SHARED_CREDENTIALS_FILE:-}" ]]; then
    _clc_tag_skip_reason="AWS credentials not found at ${AWS_SHARED_CREDENTIALS_FILE:-}"
    echo "WARNING: AWS credentials not found at ${AWS_SHARED_CREDENTIALS_FILE}, skipping VPC tagging" >&2
else
    # Bootstrap aws CLI if missing: clc-ui-e2e image lacks it (round-2 finding: every rehearsal
    # logged "WARNING: aws CLI not found, skipping VPC tagging"). Precedent: INTEROP-9517
    # (fcc1c63a77786:ci-operator/step-registry/interop/aws-cspi-qe-cleanup/interop-aws-cspi-qe-cleanup-commands.sh)
    # bootstrapped AWS CLI v2 in a golang image via curl+unzip to /tmp:
    #   curl -sSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip
    #   cd /tmp && unzip -q awscliv2.zip && ./aws/install --bin-dir /tmp/aws-bin --install-dir /tmp/aws-cli
    #   export PATH="/tmp/aws-bin:${PATH}"; aws --version
    # Layered, guarded, fail-soft: try v2 bundle if curl+unzip exist, else pip3, else loud-skip.
    typeset awsArchive=""
    if ! command -v aws >/dev/null 2>&1; then
        if command -v curl >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
            echo "aws CLI not found, bootstrapping AWS CLI v2 bundle (INTEROP-9517 precedent)..." >&2
            awsArchive="$(mktemp /tmp/awscliv2-XXXXXX.zip)"
            trap 'rm -f "${awsArchive:-}" 2>/dev/null || true' RETURN
            if curl -fsSL --connect-timeout 15 --max-time 300 "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "${awsArchive}" 2>&1; then
                if unzip -q "${awsArchive}" -d /tmp 2>&1 && /tmp/aws/install --bin-dir /tmp/aws-bin --install-dir /tmp/aws-cli 2>/dev/null; then
                    export PATH="/tmp/aws-bin:${PATH}"
                    aws --version 2>&1 || true
                else
                    echo "WARNING: AWS CLI v2 bundle install failed" >&2 || true
                fi
                rm -f "${awsArchive}" 2>/dev/null || true
                trap - RETURN 2>/dev/null || true
            else
                echo "WARNING: failed to download AWS CLI v2 bundle" >&2 || true
                rm -f "${awsArchive}" 2>/dev/null || true
                trap - RETURN 2>/dev/null || true
            fi
        fi
        if ! command -v aws >/dev/null 2>&1 && command -v pip3 >/dev/null 2>&1; then
            echo "aws CLI still not found, trying pip3 install..." >&2
            pip3 install --user awscli 2>&1 || true
            export PATH="${HOME}/.local/bin:${PATH}"
            aws --version 2>&1 || true
        fi
    fi
    if ! command -v aws >/dev/null 2>&1; then
        _clc_tag_skip_reason="aws CLI not found (bootstrap failed)"
        echo "WARNING: aws CLI not found (bootstrap failed), skipping VPC tagging" >&2
    elif ! command -v oc >/dev/null 2>&1; then
        _clc_tag_skip_reason="oc not found"
        echo "WARNING: oc not found, skipping ClusterDeployment discovery" >&2
    elif ! command -v jq >/dev/null 2>&1; then
        _clc_tag_skip_reason="jq not found"
        echo "WARNING: jq not found, skipping ClusterDeployment discovery" >&2
    else
    echo "Tagging VPCs with expirationDate=${expirationDate} (TTL 8h, --iso=minutes --utc)" 
    typeset clusterNames=""
    # Prefer live ClusterDeployments from the hub (has hub kubeconfig via SHARED_DIR).
    clusterNames="$(oc get clusterdeployments -A --request-timeout=30s -o json 2>/dev/null | jq -r '.items[] | select(.metadata.name | test("^opp-aws-")) | .metadata.name' 2>/dev/null || true)"
    if [[ -z "${clusterNames:-}" ]]; then
        echo "No opp-aws-* ClusterDeployments via oc, checking reports for cluster names..." 
        if [[ -d reports ]]; then
            clusterNames="$(grep -rho 'opp-aws-[0-9]\+' reports 2>/dev/null | sort -u || true)"
        fi
    fi
    if [[ -z "${clusterNames:-}" ]]; then
        _clc_tag_skip_reason="no opp-aws-* clusters discovered"
        echo "No CLC-created opp-aws-* clusters discovered, skipping VPC tagging" 
    else
        typeset taggedCount=0
        # Bound the tagging phase with a deadline derived from the step budget
        typeset -i taggingStartSec=0
        taggingStartSec=$(date +%s)
        typeset -i taggingTimeoutSec=300
        typeset -i taggingDeadlineSec=$(( taggingStartSec + taggingTimeoutSec ))
        typeset taggingTimedOut=false
        # Region: active account regions (leaked inventory was all us-east-2); scan 3 to cover rotation.
        typeset regions="us-east-2 us-east-1 us-west-2"
        # Allow optionFile to override if it carries a region (not proven to exist, best-effort).
        if [[ -f "${optionFile:-}" ]]; then
            typeset optionRegion=""
            optionRegion="$(yq eval '.options.region // .platform.aws.region // ""' "${optionFile}" 2>/dev/null || true)"
            if [[ -n "${optionRegion:-}" && "${optionRegion}" != "null" ]]; then
                regions="${optionRegion} ${regions}"
            fi
        fi
        for clusterName in ${clusterNames}; do
            if (( $(date +%s) > taggingDeadlineSec )); then
                echo "ERROR: VPC tagging exceeded deadline (${taggingTimeoutSec}s); stopping tagging (deadline derived from step budget)" >&2
                taggingTimedOut=true
                break
            fi
            [[ -z "${clusterName:-}" ]] && continue
            echo "Processing CLC cluster ${clusterName}..." 
            for region in ${regions}; do
                [[ -z "${region:-}" ]] && continue
                typeset vpcIds=""
                vpcIds="$(aws ec2 describe-vpcs --region "${region}" --filters "Name=tag:Name,Values=${clusterName}-*-vpc" --query 'Vpcs[].VpcId' --output text 2>/dev/null || true)"
                if [[ -z "${vpcIds:-}" || "${vpcIds}" == "None" ]]; then
                    continue
                fi
                for vpcId in ${vpcIds}; do
                    [[ -z "${vpcId:-}" || "${vpcId}" == "None" ]] && continue
                    typeset existingExpiration=""
                    if ! existingExpiration="$(aws ec2 describe-tags --region "${region}" --filters "Name=resource-id,Values=${vpcId}" "Name=key,Values=expirationDate" --query 'Tags[0].Value' --output text 2>/dev/null)"; then
                        echo "WARNING: failed to read expirationDate for VPC ${vpcId} in ${region}, skipping" >&2 || true
                        continue
                    fi
                    if [[ -n "${existingExpiration:-}" && "${existingExpiration}" != "None" ]]; then
                        echo "VPC ${vpcId} in ${region} already has expirationDate=${existingExpiration}, preserving (not overwriting)" 
                        if aws ec2 create-tags --region "${region}" --resources "${vpcId}" --tags "Key=clusterName,Value=${clusterName}" 2>&1; then
                            echo "Tagged VPC ${vpcId} in ${region} clusterName=${clusterName} (expirationDate preserved)" 
                        else
                            echo "WARNING: failed to tag VPC ${vpcId} clusterName in ${region} for ${clusterName}" >&2 || true
                        fi
                    else
                        echo "Tagging VPC ${vpcId} in ${region} for cluster ${clusterName} with expirationDate=${expirationDate}" 
                        if aws ec2 create-tags --region "${region}" --resources "${vpcId}" --tags "Key=expirationDate,Value=${expirationDate}" "Key=clusterName,Value=${clusterName}" 2>&1; then
                            echo "Tagged VPC ${vpcId} in ${region} (cluster ${clusterName})" 
                            taggedCount=$((taggedCount + 1))
                        else
                            echo "WARNING: failed to tag VPC ${vpcId} in ${region} for ${clusterName}" >&2 || true
                        fi
                    fi
                done
            done
        done
        if [[ "${taggingTimedOut}" == "true" ]]; then
            echo "ERROR: VPC tagging timed out after ${taggingTimeoutSec}s (deadline derived from step budget); tagged ${taggedCount} VPC(s) before timeout" >&2
        else
            echo "VPC tagging complete: ${taggedCount} VPC(s) tagged with expirationDate=${expirationDate}" 
        fi
    fi
    fi
fi
set -e

# ---------------------------------------------------------------------------
# Single-copy publication (INTEROP-9665, INTEROP-9580)
#
# The cypress runner writes the same JUnit document under several report
# paths (a flat one and a per-spec directory), so a plain `cp -r reports`
# republishes every unique document up to four times and the spyglass lens
# shows each suite repeatedly. Publish by content instead:
#
#   * JUnit documents (root element testsuite/testsuites) -> ${ARTIFACT_DIR}/junit/
#   * every other report file (videos, screenshots, html, json, non-JUnit
#     xml)                                                 -> ${ARTIFACT_DIR}/reports/
#
# Each unique content hash is published exactly once. The publication name is
# the path relative to reports/ with '/' rendered as '__', so it is stable
# across runs and still identifies the spec. Duplicated content keeps the first
# path in byte order (LC_ALL=C): the flat reports/<spec>.xml therefore wins
# over the reports/<spec>/ directory copy, because '.' sorts before '/'.
# ---------------------------------------------------------------------------
: "Publishing artifacts (one copy per unique report document)..."
typeset _reportsDir="reports"
typeset _junitDir="${ARTIFACT_DIR}/junit"
typeset _triageDir="${ARTIFACT_DIR}/reports"
typeset -i _published_cases=0
typeset -i _published_junit=0
typeset -A _seenContent=()
typeset -A _seenDest=()
typeset -i _seq=0
mkdir -p "${_junitDir}" "${_triageDir}"

# _xml_root FILE: print the first element name of FILE ('testsuite',
# 'testsuites', ...), skipping the XML declaration, comments and doctype.
_xml_root() {
    python3 -c '
import sys, xml.etree.ElementTree as ET
try:
    tag = ET.parse(sys.argv[1]).getroot().tag
    if "}" in tag:
        tag = tag.rsplit("}", 1)[1]
    print(tag)
except Exception:
    pass
' "$1" 2>/dev/null || true
}

# _junit_cases FILE: number of testcase elements in FILE, 0 if FILE does
# not parse as XML. Uses the same parser as the classname rewrite.
_junit_cases() {
    python3 -c '
import sys, xml.etree.ElementTree as ET
def _l(t):
    return t.rsplit("}", 1)[-1] if "}" in t else t
try:
    root = ET.parse(sys.argv[1]).getroot()
    print(sum(1 for e in root.iter() if _l(e.tag) == "testcase"))
except Exception:
    print(0)
' "$1" 2>/dev/null || true
}

# _junit_visible_cases FILE: cases the ACTIVE pipeline can show. When
# MAP_TESTS remaps through the pinned helper, only unqualified elements are
# discoverable by its prefix grep, so namespaced-only reports count zero
# and the assertive floor fires instead of silently passing unmapped.
# Coherent split: namespaced JUnit docs publish as-is to junit/ (classified,
# counted via _junit_cases) but are invisible to the MAP_TESTS floor.
_junit_visible_cases() {
    python3 -c '
import sys, xml.etree.ElementTree as ET
mode = sys.argv[2]
def _l(t):
    return t.rsplit("}", 1)[-1] if "}" in t else t
try:
    root = ET.parse(sys.argv[1]).getroot()
    if mode == "true":
        # Doc-level visibility, deliberately simple and monotone: a
        # document with any qualified element anywhere is invisible
        # (the assertive floor errs loud on namespace mixes rather
        # than mirroring the shape-specific merge behavior of the helper
        # on malformed JUnit: bare root-level cases, wrapped bare
        # cases, and nested-suite rewrites each behave differently
        # in the helper and none are shapes a producer emits). A
        # fully-unqualified document counts all its cases; the
        # floor then decides on real evidence, not helper quirks.
        if any("}" in e.tag for e in root.iter()):
            print(0)
        else:
            print(sum(1 for _ in root.iter("testcase")))
    else:
        print(sum(1 for e in root.iter() if _l(e.tag) == "testcase"))
except Exception:
    print(0)
' "$1" "${MAP_TESTS:-false}" 2>/dev/null || true
}

# _relname PATH: stable publication file name for a path under reports/.
_relname() {
    typeset _r="${1#"${_reportsDir}"/}"
    # Keep the flattened name within the 255-byte component limit measured
    # in bytes, at a UTF-8 character boundary, leaving room for suffixes.
    printf '%s' "${_r//\//__}" | python3 -c '
import sys
name = sys.stdin.buffer.read()
if len(name) > 200:
    head, ext = name, b""
    if b"." in name and len(name.split(b".")[-1]) <= 11:
        ext = b"." + name.split(b".")[-1]
        head = name[: name.rfind(b".")]
    budget = 200 - len(ext)
    if budget < 40:
        budget, ext = 200, b""
    head = head[:budget]
    while True:
        try:
            head.decode("utf-8")
            break
        except UnicodeDecodeError as e:
            head = head[: e.start]
    if not head:
        # invalid-byte names must still publish to a unique nonempty file
        import hashlib
        head = b"report-" + hashlib.sha256(name).hexdigest()[:8].encode()
    name = head + ext
sys.stdout.buffer.write(name)
'
}

if [[ -d "${_reportsDir}" ]]; then
    typeset _tmpFind=""
    _tmpFind="$(mktemp)"
    if ! find "${_reportsDir}" -type f -print0 | LC_ALL=C sort -z > "${_tmpFind}"; then
        echo "WARNING: failed to list reports in ${_reportsDir}" >&2
        _published_cases=0
        _published_junit=0
        rm -f "${_tmpFind}"
    else
        while IFS= read -r -d '' _f; do
            # Fail closed: an unreadable report aborts under errexit,
            # never omitted silently from a green run.
            _sum="$(sha256sum < "$_f")"
            _sum="${_sum%% *}"
            if [[ -n "${_seenContent[${_sum}]:-}" ]]; then
                : "Skipping duplicate report document ${_f}"
                continue
            fi
            _root="$(_xml_root "$_f")"
            case "${_root}" in
                (testsuite|testsuites)
                    _base="$(_relname "$_f")"
                    # Normalize extensionless JUnit destinations to end in .xml so every
                    # downstream *.xml filter (pinned helper, prow lens, _count_cases, _published_has_failures) coheres
                    if [[ "${_base,,}" != *.xml ]]; then
                        _base="${_base}.junit.xml"
                    fi
                    _out="${_junitDir}/${_base}"
                    if [[ -n "${_seenDest[${_out}]:-}" ]]; then
                        _suffix="${_sum:0:7}"
                        _seq=1
                        if [[ "${_base}" == *.* ]]; then
                            _out="${_junitDir}/${_base%.*}-${_suffix}.${_base##*.}"
                        else
                            _out="${_junitDir}/${_base}-${_suffix}"
                        fi
                        while [[ -n "${_seenDest[${_out}]:-}" ]]; do
                            if [[ "${_base}" == *.* ]]; then
                                _out="${_junitDir}/${_base%.*}-${_suffix}-${_seq}.${_base##*.}"
                            else
                                _out="${_junitDir}/${_base}-${_suffix}-${_seq}"
                            fi
                            _seq+=1
                        done
                    fi
                    _seenDest["${_out}"]=1
                    cp -f -- "$_f" "${_out}"
                    _seenContent["${_sum}"]=1
                    _cnt="$(_junit_visible_cases "${_out}")"
                    _cnt="${_cnt//[^0-9]/}"
                    [[ -n "${_cnt}" ]] || _cnt=0
                    _published_cases+=${_cnt}
                    _published_junit+=1
                    ;;
                (*)
                    _base="$(_relname "$_f")"
                    _out="${_triageDir}/${_base}"
                    if [[ -n "${_seenDest[${_out}]:-}" ]]; then
                        _suffix="${_sum:0:7}"
                        _seq=1
                        if [[ "${_base}" == *.* ]]; then
                            _out="${_triageDir}/${_base%.*}-${_suffix}.${_base##*.}"
                        else
                            _out="${_triageDir}/${_base}-${_suffix}"
                        fi
                        while [[ -n "${_seenDest[${_out}]:-}" ]]; do
                            if [[ "${_base}" == *.* ]]; then
                                _out="${_triageDir}/${_base%.*}-${_suffix}-${_seq}.${_base##*.}"
                            else
                                _out="${_triageDir}/${_base}-${_suffix}-${_seq}"
                            fi
                            _seq+=1
                        done
                    fi
                    _seenDest["${_out}"]=1
                    mkdir -p -- "$(dirname -- "${_out}")"
                    cp -f -- "$_f" "${_out}"
                    _seenContent["${_sum}"]=1
                    ;;
            esac
        done < "${_tmpFind}"
        rm -f "${_tmpFind}"
    fi
else
    echo "WARNING: no ${_reportsDir}/ directory present; publishing zero test cases" >&2
fi

: "Published ${_published_junit} unique JUnit document(s) carrying ${_published_cases} test case(s)."

# ---------------------------------------------------------------------------
# INTEROP-9847 verification: re-read VPC expirationDate tags and emit JUnit
# (step 12.2). After the tagging block, verify the outcome: every discovered
# opp-aws-* VPC must carry expirationDate. Controllable skip reasons (aws CLI
# bootstrap failure, oc/jq missing, expirationDate compute failure, creds
# when clusters exist) become a failed JUnit case rather than silent WARNING;
# empty discovery (no opp-aws-* clusters) is a legitimate smoke-only skip
# emitted as an explicit passing-with-skip-reason case, not silence.
# The JUnit is written directly to ${ARTIFACT_DIR}/junit/ under a unique
# name that the EXIT trap (ExitTrap--PostProcessPrep) merges correctly.
# Log lines "Tagged VPC ... expirationDate=..." / "VPC ... missing
# expirationDate" are always emitted to the build log for the artifact trail.
# ---------------------------------------------------------------------------
: "Verifying CLC-created opp-aws-* VPC expirationDate tagging (INTEROP-9847)..."
set +e
typeset _verify_junit_dir="${ARTIFACT_DIR:-/tmp/artifacts}/junit"
mkdir -p "${_verify_junit_dir}" 2>/dev/null || true
typeset _verify_junit_file="${_verify_junit_dir}/acm-tests-clc-create-tagging-verification.xml"
typeset _verify_case_name="expirationDate verification"
typeset _verify_failures=0
typeset _verify_msg=""
typeset _verify_skip_reason="${_clc_tag_skip_reason:-}"
typeset _verify_discovery_ok=0
# Recompute regions if tagging never set them (early-skip path)
if [[ -z "${regions:-}" ]]; then
    regions="us-east-2 us-east-1 us-west-2"
    if [[ -f "${optionFile:-}" ]]; then
        typeset optionRegion=""
        optionRegion="$(yq eval '.options.region // .platform.aws.region // ""' "${optionFile}" 2>/dev/null || true)"
        if [[ -n "${optionRegion:-}" && "${optionRegion}" != "null" ]]; then
            regions="${optionRegion} ${regions}"
        fi
    fi
fi
# Re-discover clusterNames if tagging never set them (early-skip before discovery)
if [[ -z "${clusterNames:-}" ]]; then
    if command -v oc >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        typeset _verify_oc_json=""
        if _verify_oc_json="$(oc get clusterdeployments -A --request-timeout=30s -o json 2>/dev/null)"; then
            if clusterNames="$(printf '%s' "${_verify_oc_json}" | jq -r '.items[] | select(.metadata.name | test("^opp-aws-")) | .metadata.name' 2>/dev/null)"; then
                _verify_discovery_ok=1
            fi
        fi
    fi
    if [[ -z "${clusterNames:-}" && -d reports ]]; then
        clusterNames="$(grep -rho 'opp-aws-[0-9]\+' reports 2>/dev/null | sort -u || true)"
        if [[ -n "${clusterNames:-}" ]]; then
            _verify_discovery_ok=1
        fi
    fi
else
    _verify_discovery_ok=1
fi
if [[ -n "${_verify_skip_reason:-}" ]]; then
    if [[ "${_verify_skip_reason}" == "no opp-aws-* clusters discovered" ]]; then
        if [[ -z "${clusterNames:-}" ]]; then
            if (( _verify_discovery_ok == 1 )); then
                _verify_msg="no opp-aws-* clusters discovered (smoke-only lane legitimate skip)"
                echo "No CLC-created opp-aws-* clusters discovered - verification: PASS (legitimate skip, no clusters to verify)" 
                _verify_failures=0
            else
                _verify_msg="failed to discover opp-aws-* clusters (cluster discovery failed - oc query failed and reports fallback found nothing)"
                echo "Failed to discover opp-aws-* clusters - verification: FAIL (discovery failure)" >&2
                _verify_failures=1
            fi
        else
            _verify_msg="tagging reported no clusters but verification discovered: ${clusterNames}"
            echo "VPC tagging skip reason '${_verify_skip_reason}' but verification found clusters ${clusterNames} - verification: FAIL" >&2
            _verify_failures=1
        fi
    else
        if [[ -z "${clusterNames:-}" ]]; then
            if (( _verify_discovery_ok == 1 )); then
                _verify_msg="tagging skipped (${_verify_skip_reason}) but no opp-aws-* clusters discovered to verify (legitimate skip)"
                echo "VPC tagging skipped: ${_verify_skip_reason} - verification: PASS (no clusters discovered to verify)" 
                _verify_failures=0
            else
                _verify_msg="failed to discover opp-aws-* clusters (cluster discovery failed) after tagging skip: ${_verify_skip_reason}"
                echo "Failed to discover opp-aws-* clusters after tagging skip ${_verify_skip_reason} - verification: FAIL (discovery failure)" >&2
                _verify_failures=1
            fi
        else
            _verify_msg="VPC tagging skipped: ${_verify_skip_reason} (clusters discovered: ${clusterNames})"
            echo "VPC tagging skipped: ${_verify_skip_reason} for clusters ${clusterNames} - verification: FAIL (controllable skip, no expirationDate proof)" >&2
            _verify_failures=1
        fi
    fi
else
    if [[ -z "${clusterNames:-}" ]]; then
        _verify_msg="no opp-aws-* clusters discovered (smoke-only lane legitimate skip)"
        echo "No CLC-created opp-aws-* clusters discovered - verification: PASS (legitimate skip, no clusters to verify)" 
        _verify_failures=0
    elif ! command -v aws >/dev/null 2>&1; then
        _verify_msg="aws CLI not found during verification (bootstrap failed)"
        echo "WARNING: aws CLI not found during verification, cannot re-read VPC tags - verification: FAIL" >&2
        _verify_failures=1
    else
        typeset -a _verify_missing_vpcs=()
        typeset -a _verify_ok_vpcs=()
        typeset -a _verify_unreadable_vpcs=()
        typeset -a _verify_no_vpc_clusters=()
        typeset vpcIds=""
        typeset existingExpiration=""
        for clusterName in ${clusterNames}; do
            [[ -z "${clusterName:-}" ]] && continue
            typeset -i _verify_cluster_vpcs=0
            for region in ${regions}; do
                [[ -z "${region:-}" ]] && continue
                if ! vpcIds="$(aws ec2 describe-vpcs --region "${region}" --filters "Name=tag:Name,Values=${clusterName}-*-vpc" --query 'Vpcs[].VpcId' --output text 2>/dev/null)"; then
                    echo "WARNING: failed to describe VPCs for cluster ${clusterName} in ${region}" >&2 || true
                    _verify_unreadable_vpcs+=("failed to list VPCs for ${clusterName} in ${region}")
                    continue
                fi
                if [[ -z "${vpcIds:-}" || "${vpcIds}" == "None" ]]; then
                    continue
                fi
                for vpcId in ${vpcIds}; do
                    [[ -z "${vpcId:-}" || "${vpcId}" == "None" ]] && continue
                    _verify_cluster_vpcs+=1
                    if ! existingExpiration="$(aws ec2 describe-tags --region "${region}" --filters "Name=resource-id,Values=${vpcId}" "Name=key,Values=expirationDate" --query 'Tags[0].Value' --output text 2>/dev/null)"; then
                        echo "WARNING: failed to read expirationDate for VPC ${vpcId} in ${region}" >&2 || true
                        _verify_unreadable_vpcs+=("failed to read expirationDate for ${vpcId} in ${region}")
                        continue
                    fi
                    if [[ -n "${existingExpiration:-}" && "${existingExpiration}" != "None" ]]; then
                        echo "Tagged VPC ${vpcId} in ${region} expirationDate=${existingExpiration} (cluster ${clusterName}) - verification: PASS" 
                        _verify_ok_vpcs+=("${vpcId}")
                    else
                        echo "VPC ${vpcId} in ${region} missing expirationDate (cluster ${clusterName}) - verification: FAIL" >&2
                        _verify_missing_vpcs+=("${vpcId} in ${region} for ${clusterName}")
                    fi
                done
            done
            if (( _verify_cluster_vpcs == 0 )); then
                _verify_no_vpc_clusters+=("${clusterName}")
            fi
        done
        if (( ${#_verify_unreadable_vpcs[@]} > 0 )); then
            _verify_msg="failed to verify VPC(s): ${_verify_unreadable_vpcs[*]}"
            if (( ${#_verify_missing_vpcs[@]} > 0 )); then
                _verify_msg+=", missing expirationDate: ${_verify_missing_vpcs[*]}"
            fi
            echo "Failed to verify VPC(s): ${_verify_unreadable_vpcs[*]} - verification: FAIL" >&2
            _verify_failures=1
        elif (( ${#_verify_missing_vpcs[@]} > 0 )); then
            _verify_msg="VPC(s) missing expirationDate: ${_verify_missing_vpcs[*]}"
            _verify_failures=1
        elif (( ${#_verify_no_vpc_clusters[@]} > 0 )); then
            _verify_msg="no VPCs found for cluster(s): ${_verify_no_vpc_clusters[*]} (region scan: ${regions})"
            echo "No VPCs found for clusters ${_verify_no_vpc_clusters[*]} - verification: FAIL (expected VPCs for ${_verify_no_vpc_clusters[*]})" >&2
            _verify_failures=1
        elif (( ${#_verify_ok_vpcs[@]} == 0 )); then
            _verify_msg="no VPCs found for discovered clusters: ${clusterNames} (region scan: ${regions})"
            echo "No VPCs found for clusters ${clusterNames} - verification: FAIL (expected VPCs with expirationDate)" >&2
            _verify_failures=1
        else
            _verify_msg="all ${#_verify_ok_vpcs[@]} VPC(s) carry expirationDate: ${_verify_ok_vpcs[*]}"
            _verify_failures=0
        fi
    fi
fi
# _xml_escape STRING: escape STRING for XML text and attribute content.
_xml_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
        -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

# Emit JUnit carrier for the verification case
_verify_msg_esc="$(_xml_escape "${_verify_msg}")"
_verify_case_esc="$(_xml_escape "${_verify_case_name}")"
if (( _verify_failures > 0 )); then
    cat > "${_verify_junit_file}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="acm-tests-clc-create" tests="1" failures="1" errors="0" skipped="0">
  <testcase name="${_verify_case_esc}" classname="acm-tests-clc-create">
    <failure message="${_verify_msg_esc}" type="expirationDate-verification">${_verify_msg_esc}</failure>
    <system-out>${_verify_msg_esc}</system-out>
  </testcase>
</testsuite>
EOF
    echo "expirationDate verification: FAIL - ${_verify_msg}" >&2
else
    cat > "${_verify_junit_file}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="acm-tests-clc-create" tests="1" failures="0" errors="0" skipped="0">
  <testcase name="${_verify_case_esc}" classname="acm-tests-clc-create">
    <system-out>${_verify_msg_esc}</system-out>
  </testcase>
</testsuite>
EOF
    echo "expirationDate verification: PASS - ${_verify_msg}" 
fi
# Account the verification case in the published counters so the assertive
# floor (INTEROP-9665) does not emit a spurious empty-carrier when the runner
# produced no other JUnit but verification did.
if [[ -f "${_verify_junit_file}" ]]; then
    typeset _verify_cnt=""
    _verify_cnt="$(python3 -c '
import sys, xml.etree.ElementTree as ET
def _l(t):
    return t.rsplit("}", 1)[-1] if "}" in t else t
try:
    root = ET.parse(sys.argv[1]).getroot()
    print(sum(1 for e in root.iter() if _l(e.tag) == "testcase"))
except Exception:
    print(0)
' "${_verify_junit_file}" 2>/dev/null || echo 0)"
    _verify_cnt="${_verify_cnt//[^0-9]/}"
    [[ -n "${_verify_cnt}" ]] || _verify_cnt=0
    _published_cases=$(( _published_cases + _verify_cnt ))
    _published_junit=$(( _published_junit + 1 ))
    echo "Verification JUnit published: ${_verify_junit_file} carrying ${_verify_cnt} case(s)" 
fi
set -e

# ---------------------------------------------------------------------------
# Assertiveness floor plus carrier guarantee (INTEROP-9665; INTEROP-9598
# precedent in acm-tests-alc). A green step that publishes no test case makes
# prow render nothing, and a step that publishes an empty carrier asserts
# nothing. Whenever no published JUnit document carries a test case, add one
# failing row that names the condition and fail the step. The row's suite name
# is the step name so the EXIT trap prefixes it when the remap is active.
# Only the condition and the runner exit code go into the XML: never raw
# runner output and never a credential.
# ---------------------------------------------------------------------------
if ((_published_cases == 0)); then
    if [[ ! -d "${_reportsDir}" ]]; then
        _carrierCondition="the runner wrote no reports directory"
    elif ((_published_junit == 0)); then
        _carrierCondition="the runner wrote no JUnit report, or the reports carry zero test cases"
    else
        _carrierCondition="the reports carry zero test cases"
    fi
    _carrierMessage="acm-tests-clc-create published no test case (${_carrierCondition}); runner exit code ${_test_rc}"
    _carrierMessageEsc="$(_xml_escape "${_carrierMessage}")"
    cat > "${_junitDir}/acm-tests-clc-create-empty-carrier.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="acm-tests-clc-create" tests="1" failures="1" errors="0" skipped="0">
  <testcase name="acm-tests-clc-create: runner asserted nothing" classname="acm-tests-clc-create">
    <failure message="${_carrierMessageEsc}" type="empty-junit-carrier">${_carrierMessageEsc}. The cluster lifecycle suite produced no parseable test case, so this step asserted nothing; see the step build log for the runner failure (INTEROP-9665).</failure>
  </testcase>
</testsuite>
EOF
    echo "ERROR: ${_carrierMessage}; failing the step and recording a JUnit row that names it (INTEROP-9665)." >&2
    if ((_test_rc == 0)); then
        _test_rc=1
    fi
fi

# Rewrite JUnit classname to step name (INTEROP-9729): preserve name and suite
python3 <<'PYEOF' 2>/dev/null || true
import os, pathlib, xml.etree.ElementTree as ET
artifact_dir = os.environ.get("ARTIFACT_DIR", "/tmp/artifacts")
candidates = []
for base in ["reports", f"{artifact_dir}/reports", f"{artifact_dir}/junit"]:
    try:
        candidates.extend(p for p in pathlib.Path(base).rglob("*") if p.name.lower().endswith('.xml'))
    except Exception:
        continue
seen = set()
for jf in candidates:
    if str(jf) in seen:
        continue
    seen.add(str(jf))
    try:
        tree = ET.parse(str(jf))
        root = tree.getroot()
        def _local(t):
            return t.rsplit("}", 1)[-1] if "}" in t else t
        if _local(root.tag) not in ("testsuite", "testsuites"):
            continue
        # Coherent split: namespaced JUnit docs publish as-is (classified,
        # counted, never renamed, never remapped); see _junit_visible_cases.
        if any("}" in elem.tag or any("}" in k and not k.startswith("{http://www.w3.org/XML/1998/namespace}") for k in elem.attrib) for elem in root.iter()):
            continue
        # Rewrite unqualified testcase elements only, leaving namespaced
        # documents byte-untouched (re-serialization would emit ns0:
        # prefixes the downstream remapper rejects).
        changed = 0
        for tc in root.iter("testcase"):
            tc.set("classname", "acm-tests-clc-create")
            changed += 1
        if changed:
            _tmp = jf.with_name(f".rt-{os.urandom(4).hex()}.tmp")
            try:
                tree.write(_tmp, encoding="utf-8", xml_declaration=True)
                pathlib.Path(_tmp).replace(jf)
            except Exception:
                pathlib.Path(_tmp).unlink(missing_ok=True)
                raise
    except Exception:
        continue
PYEOF

exit "${_test_rc}"
