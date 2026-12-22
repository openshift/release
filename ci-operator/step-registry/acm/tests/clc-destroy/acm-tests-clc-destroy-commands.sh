#!/bin/bash
set -o nounset
# set -o errexit
set -o pipefail

# --- JUnit carrier: one summary row on every exit path (INTEROP-9665b) -------
# Consistent with acm-tests-clc-smoke and acm-tests-clc-create: publish exactly
# one JUnit document from an EXIT trap so the step's outcome is always visible.
# ${ARTIFACT_DIR}/junit/junit_acm-tests-clc-destroy.xml  one summary test case
# ${SHARED_DIR}/junit_acm-tests-clc-destroy.xml one flat copy (SHARED_DIR is flat-files-only)
# The row passes only when the runner wrote at least one test case; otherwise
# a failing row names the condition. Suite name is acm-tests-clc-destroy unless
# MAP_TESTS true, when the component-first prefix is applied:
#   ${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}<step name>
typeset _carrierFile="junit_acm-tests-clc-destroy.xml"
typeset _carrierSuite="acm-tests-clc-destroy"
typeset _runnerStatus=''
typeset _carrierCondition=''
typeset _carrierCases=0
typeset _carrierSkipped=0
typeset -i _publishFailed=0

_xml_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
        -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

_xml_root() {
    python3 -c '
import os, sys, xml.etree.ElementTree as ET
try:
    tag = ET.parse(sys.argv[1]).getroot().tag
    if "}" in tag:
        tag = tag.rsplit("}", 1)[1]
    print(tag)
except Exception:
    pass
' "$1" 2>/dev/null || true
}

_junit_cases() {
    python3 -c '
import os, sys, xml.etree.ElementTree as ET
try:
    root = ET.parse(sys.argv[1]).getroot()
    def _l(t):
        return t.rsplit("}", 1)[-1] if "}" in t else t
    print(sum(1 for e in root.iter() if _l(e.tag) == "testcase"))
except Exception:
    print(0)
' "$1" 2>/dev/null || true
}

_count_cases() {
    typeset _dir="$1" _f='' _root='' _n=''
    typeset -i _total=0
    # Counts the same JUnit documents publication accepts: root
    # classification, regardless of the file-name extension.
    if [[ -d "${_dir}" ]]; then
        typeset _tmpFind=""
        _tmpFind="$(mktemp)"
        if ! find "${_dir}" -type f -print0 | LC_ALL=C sort -z > "${_tmpFind}"; then
            echo "WARNING: failed to list reports in ${_dir}" >&2
            rm -f "${_tmpFind}"
        else
            # Count the JUnit documents publication accepts: root
            # classification, regardless of the file-name extension
            # (publishing already normalizes extensionless JUnit names).
            while IFS= read -r -d '' _f; do
                _root="$(_xml_root "${_f}")"
                case "${_root}" in
                    (testsuite|testsuites)
                        _n="$(_junit_cases "${_f}")"
                        _n="${_n//[^0-9]/}"
                        [[ -n "${_n}" ]] || _n=0
                        _total+=${_n}
                        ;;
                esac
            done < "${_tmpFind}"
            rm -f "${_tmpFind}"
        fi
    fi
    printf '%s' "${_total}"
}

_carrier_evaluate() {
    # $1: the step exit status as captured by the EXIT trap
    typeset _rc="${1:-0}"
    _carrierCases=0
    _carrierCondition=''
    _carrierSkipped=0
    if (( _publishFailed != 0 )); then
        _carrierCondition="the JUnit publication failed"
        return 0
    fi
    if [[ -z "${_runnerStatus}" ]]; then
        if (( _rc == 0 )); then
            _carrierCondition="the destroy step skipped cleanup (no kubeconfig or unreachable API)"
            _carrierSkipped=1
            return 0
        fi
        _carrierCondition="the step exited ${_rc} before the destroy runner reported a status"
        return 0
    fi
    if (( _runnerStatus != 0 )); then
        _carrierCondition="the destroy runner failed"
        return 0
    fi
    if [[ ! -d reports ]]; then
        _carrierCondition="the destroy runner wrote no reports directory"
        return 0
    fi
    _carrierCases="$(_count_cases reports)"
    [[ -n "${_carrierCases}" ]] || _carrierCases=0
    if (( _carrierCases == 0 )); then
        _carrierCondition="the reports directory carries zero parseable test cases"
    fi
    return 0
}

_carrier_document() {
    typeset _name="$1" _failed="$2" _skipped="$3" _message="$4"
    if (( _skipped )); then
        cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_name}" tests="1" failures="0" errors="0" skipped="1" time="0">
  <testcase name="${_name}: clc destroy outcome" classname="${_name}" time="0">
    <skipped message="${_message}">${_message}</skipped>
  </testcase>
</testsuite>
EOF
    elif (( _failed )); then
        cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_name}" tests="1" failures="1" errors="0" skipped="0" time="0">
  <testcase name="${_name}: clc destroy outcome" classname="${_name}" time="0">
    <failure message="${_message}" type="clc-destroy-outcome">${_message}</failure>
  </testcase>
</testsuite>
EOF
    else
        cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_name}" tests="1" failures="0" errors="0" skipped="0" time="0">
  <testcase name="${_name}: clc destroy outcome" classname="${_name}" time="0"/>
</testsuite>
EOF
    fi
}

_publish_junit_carrier() {
    typeset -i _exitRc=$?
    set +e
    _carrier_evaluate "${_exitRc}"
    if (( _exitRc != 0 )) && [[ -z "${_carrierCondition}" ]]; then
        _carrierCondition="the step failed after the destroy runner completed"
    fi
    typeset _name="${_carrierSuite}"
    if [[ "${MAP_TESTS:-false}" == "true" ]]; then
        _name="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}${_name}"
    fi
    typeset _escapedName=''
    _escapedName="$(_xml_escape "${_name}")"
    typeset -i _failed=0
    typeset -i _skipped=0
    typeset _message='' _escapedMessage='' _outA="${ARTIFACT_DIR}/junit/${_carrierFile}" _outS="${SHARED_DIR}/${_carrierFile}"
    mkdir -p "$(dirname "${_outA}")" 2>/dev/null || true
    mkdir -p "$(dirname "${_outS}")" 2>/dev/null || true
    if [[ -n "${_carrierCondition}" ]]; then
        if (( _carrierSkipped != 0 )); then
            _skipped=1
        else
            _failed=1
        fi
        _message="${_name}: ${_carrierCondition}"
        [[ -n "${_runnerStatus:-}" ]] && _message="${_message}; runner status ${_runnerStatus}"
        _message="${_message}; step exit code ${_exitRc}"
        _escapedMessage="$(_xml_escape "${_message}")"
    fi
    # Render the carrier once so neither destination depends on the other:
    # an unwritable ${ARTIFACT_DIR} must not cost ${SHARED_DIR} its copy.
    typeset _renderedCarrier=''
    if ! _renderedCarrier="$(_carrier_document "${_escapedName}" "${_failed}" "${_skipped}" "${_escapedMessage}")"; then
        echo "WARNING: could not render the JUnit carrier" >&2
        _publishFailed=1
        return 0
    fi
    if ! printf '%s\n' "${_renderedCarrier}" > "${_outA}"; then
        echo "WARNING: could not write the JUnit carrier ${_outA}" >&2
        _publishFailed=1
        # Record delivery failure into carrier without changing exit status
        _carrierCondition="${_carrierCondition:+${_carrierCondition}; }artifact copy to ${_outA} failed"
        _message="${_name}: ${_carrierCondition}"
        [[ -n "${_runnerStatus:-}" ]] && _message="${_message}; runner status ${_runnerStatus}"
        _message="${_message}; step exit code ${_exitRc}"
        _escapedMessage="$(_xml_escape "${_message}")"
        # A delivery failure is a publication failure even on the skip path,
        # matching _carrier_evaluate's publication-failure precedence, so the
        # shared copy cannot report a pass the artifact copy never made.
        _failed=1
        _skipped=0
        if ! _renderedCarrier="$(_carrier_document "${_escapedName}" "${_failed}" "${_skipped}" "${_escapedMessage}")"; then
            echo "WARNING: could not render the JUnit carrier with artifact-copy failure" >&2
        fi
    fi
    if ! printf '%s\n' "${_renderedCarrier}" > "${_outS}.tmp.$$" || ! mv -f "${_outS}.tmp.$$" "${_outS}"; then
        rm -f "${_outS}.tmp.$$"
        echo "WARNING: could not copy the JUnit carrier into ${_outS}" >&2
        # Record delivery failure into carrier without changing exit status
        _carrierCondition="${_carrierCondition:+${_carrierCondition}; }shared copy to ${_outS} failed"
        _message="${_name}: ${_carrierCondition}"
        [[ -n "${_runnerStatus:-}" ]] && _message="${_message}; runner status ${_runnerStatus}"
        _message="${_message}; step exit code ${_exitRc}"
        _escapedMessage="$(_xml_escape "${_message}")"
        # A delivery failure is a publication failure even on the skip path,
        # matching _carrier_evaluate's publication-failure precedence.
        _failed=1
        _skipped=0
        typeset _carrierTmp="${_outA}.rt.$$"
        if ! _carrier_document "${_escapedName}" "${_failed}" "${_skipped}" "${_escapedMessage}" > "${_carrierTmp}"; then
            echo "WARNING: could not rewrite JUnit carrier with shared-copy failure ${_outA}" >&2
            rm -f "${_carrierTmp}"
        elif ! mv -f "${_carrierTmp}" "${_outA}"; then
            echo "WARNING: could not install rewritten JUnit carrier ${_outA}" >&2
            rm -f "${_carrierTmp}"
        fi
    fi
    return 0
}
trap _publish_junit_carrier EXIT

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

# INTEROP-9616: explicit missing-kubeconfig handling. When the shared
# kubeconfig is absent or empty (for example after an evicted earlier
# phase) there is provably nothing to clean up through it; exit cleanly
# right away instead of burning the API-retry loop on every oc call.
if [[ ! -s "${KUBECONFIG}" ]]; then
    echo "WARNING: ${KUBECONFIG} absent or empty; no cluster to clean up, exiting 0" >&2
    exit 0
fi

# Wait for the cluster API server to become reachable.
# This is a best-effort cleanup step (no errexit), so exit 0 if
# the API never comes back — we cannot clean up a cluster we
# cannot reach.
wait_for_api() {
    local retries=20
    local delay=15
    echo "Waiting for cluster API to become reachable..."
    for i in $(seq 1 "${retries}"); do
        if oc get --raw=/version &>/dev/null; then
            echo "Cluster API is reachable."
            return 0
        fi
        echo "  Attempt ${i}/${retries}: API not reachable, retrying in ${delay}s..."
        sleep "${delay}"
    done
    echo "WARNING: Cluster API not reachable after $(( retries * delay ))s — skipping cleanup."
    exit 0
}

wait_for_api

cp ${SECRETS_DIR}/clc-interop/secret-options-yaml ./options.yaml

# Set the dynamic vars based on provisioned hub cluster.
CYPRESS_CLC_OCP_IMAGE_VERSION=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' | sed 's/[^0-9.]*\([0-9.]*\).*/\1/')
export CYPRESS_CLC_OCP_IMAGE_VERSION

CYPRESS_BASE_URL=$(oc whoami --show-console)
export CYPRESS_BASE_URL

CYPRESS_HUB_API_URL=$(oc whoami --show-server)
export CYPRESS_HUB_API_URL

CYPRESS_OPTIONS_HUB_PASSWORD=$(cat $SHARED_DIR/kubeadmin-password)
export CYPRESS_OPTIONS_HUB_PASSWORD

CLOUD_PROVIDERS=$(cat $SECRETS_DIR/clc/ocp_cloud_providers)
export CLOUD_PROVIDERS

# run the test execution script
_runnerStatus=0
./execute_clc_interop_commands.sh || _runnerStatus=$?

# Single-copy publication (INTEROP-9665): publish each unique report document once
# JUnit documents (root testsuite/testsuites) -> ${ARTIFACT_DIR}/junit/ ; others -> ${ARTIFACT_DIR}/reports/
: "Publishing artifacts (one copy per unique report document)..."
typeset _reportsDir="reports"
typeset _junitDir="${ARTIFACT_DIR}/junit"
typeset _triageDir="${ARTIFACT_DIR}/reports"
typeset -i _seq=0
typeset -i _published_cases=0
typeset -i _published_junit=0
typeset -A _seenContent=()
typeset -A _seenDest=()
mkdir -p "${_junitDir}" "${_triageDir}"
# Reserve the carrier destination: a runner report with the carrier's name must
# be suffixed, not copied to the path the EXIT trap later overwrites.
_seenDest["${_junitDir}/${_carrierFile}"]=1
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
    # drop any trailing partial UTF-8 sequence, then orphaned lead bytes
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
        _publishFailed=1
        rm -f "${_tmpFind}"
    else
        while IFS= read -r -d '' _f; do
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
                    if ! cp -f -- "$_f" "${_out}"; then
                        _publishFailed=1
                        continue
                    fi
                    _seenContent["${_sum}"]=1
                    _cnt="$(_junit_cases "${_out}")"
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
                    if ! cp -f -- "$_f" "${_out}"; then
                        _publishFailed=1
                        continue
                    fi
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

# Rewrite JUnit classname to step name (INTEROP-9729): preserve name and suite
# Coherent split: namespaced JUnit docs publish as-is (classified, counted,
# never renamed, never remapped); see create for MAP_TESTS floor.
python3 <<'PYEOF' 2>/dev/null || _publishFailed=1
import os, pathlib, xml.etree.ElementTree as ET
artifact_dir = os.environ.get("ARTIFACT_DIR", "/tmp/artifacts")
_publish_failed = False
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
        # Coherent split: namespaced JUnit docs publish as-is
        if any("}" in elem.tag or any("}" in k and not k.startswith("{http://www.w3.org/XML/1998/namespace}") for k in elem.attrib) for elem in root.iter()):
            continue
        # Rewrite unqualified testcase elements only; namespaced documents
        # are left untouched so re-serialization cannot emit ns0: prefixes
        # the pinned downstream remapper rejects.
        changed = 0
        for e in root.iter():
            if e.tag.rsplit("}",1)[-1] != "testcase":
                continue
            e.set("classname", "acm-tests-clc-destroy")
            changed += 1
        if changed:
            _tmp = jf.with_name(f".rt-{os.urandom(4).hex()}.tmp")
            try:
                tree.write(_tmp, encoding="utf-8", xml_declaration=True)
                pathlib.Path(_tmp).replace(jf)
            except Exception:
                _publish_failed = True
                try:
                    pathlib.Path(_tmp).unlink(missing_ok=True)
                except Exception:
                    pass
                continue
    except Exception:
        continue
if _publish_failed:
    raise SystemExit(1)
PYEOF

# Component-first suite naming for spec carriers (INTEROP-9665c): prefix suites when MAP_TESTS true
# Coherent split: namespaced JUnit docs publish as-is (see above)
python3 <<'PYEOF' 2>/dev/null || _publishFailed=1
import os, pathlib, xml.etree.ElementTree as ET
artifact_dir = os.environ.get("ARTIFACT_DIR", "/tmp/artifacts")
_prefix_failed = False
prefix = os.environ.get("LP_QE__CR__TS_NAME__PFX__ACM", "")
if os.environ.get("MAP_TESTS", "false") == "true" and prefix:
    want = f"{prefix}--"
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
            # Coherent split: namespaced JUnit docs never remapped
            if any("}" in elem.tag or any("}" in k and not k.startswith("{http://www.w3.org/XML/1998/namespace}") for k in elem.attrib) for elem in root.iter()):
                continue
            suites = [e for e in root.iter() if _local(e.tag) == "testsuite"]
            changed = 0
            for suite in suites:
                name = suite.get("name", "")
                if not name:
                    continue
                if name.startswith("lp-interop--"):
                    continue
                suite.set("name", f"{want}{name}")
                changed += 1
            if changed:
                _tmp = jf.with_name(f".rt-{os.urandom(4).hex()}.tmp")
                try:
                    tree.write(_tmp, encoding="utf-8", xml_declaration=True)
                    pathlib.Path(_tmp).replace(jf)
                except Exception:
                    _prefix_failed = True
                    try:
                        pathlib.Path(_tmp).unlink(missing_ok=True)
                    except Exception:
                        pass
                    continue
        except Exception:
            continue
if _prefix_failed:
    raise SystemExit(1)
PYEOF

# Failing runner must fail the step (required test step)
if (( _runnerStatus != 0 )); then
    exit "${_runnerStatus}"
fi
