#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit

# --- JUnit carrier: one summary row on every exit path (INTEROP-9722) -------
# The cypress runner runs best-effort and its stdout is never captured into an
# artifact, so a failing smoke run used to leave the step with no JUnit row and
# nothing naming the failure. Publish exactly one JUnit document from a single
# EXIT trap, so early exits are covered as well:
#
#   ${ARTIFACT_DIR}/junit_acm-tests-clc-smoke.xml         one summary test case
#   ${SHARED_DIR}/junit_acm-tests-clc-smoke.xml            one flat copy (SHARED_DIR is flat-files-only)
#
# The row passes only when the runner exited 0 and the reports directory carries
# at least one test case; every other outcome publishes a failing row whose
# message names the condition and the runner exit code. The suite name stays
# acm-tests-clc-smoke unless the lane asks for test mapping, in which case the
# component-first prefix is applied through the same conditional expression the
# clc-create/grc family uses (ADR 0007 SS2):
#
#   ${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}<step name>
#
# Only the exit code and the condition go into the XML: never raw runner output
# and never a credential.
typeset _carrierFile="junit_acm-tests-clc-smoke.xml"
typeset _carrierSuite="acm-tests-clc-smoke"
typeset _runnerStatus=''
typeset _carrierCondition=''
typeset _carrierCases=0
typeset _publishedScanFailed=0

# _xml_escape STRING: escape STRING for XML text and attribute content.
_xml_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
        -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

# _xml_root FILE: print the first element name of FILE ('testsuite',
# 'mochawesome', ...), skipping the XML declaration, comments and doctype.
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

# _xml_probe FILE: classify FILE for the failure scan. Prints the root
# element name ('testsuite', 'testsuites', ...) for parseable XML, nothing
# for a file that is not XML at all, and the sentinel __parse-error__ for a
# file that carries a JUnit marker ("<testsuit") but does not parse: a
# carrier truncated mid-write while it recorded a failure is a masked-green
# risk, and the scan fails closed on it instead of skipping it.
_xml_probe() {
    python3 - "$1" <<'PYEOF' 2>/dev/null || true
import os, re, sys, xml.etree.ElementTree as ET
try:
    tag = ET.parse(sys.argv[1]).getroot().tag
    if "}" in tag:
        tag = tag.rsplit("}", 1)[1]
    print(tag)
except Exception:
    try:
        # An XML-named file that does not parse is anomalous no matter what
        # its head holds (a zero-byte or prolog-only truncated carrier
        # included); an extensionless or otherwise-named file is held to the
        # JUnit document-start check so HTML, JSON and log reports that
        # merely quote the marker mid-file stay skipped.
        if os.path.splitext(sys.argv[1])[1].lower() == ".xml":
            print("__parse-error__")
        else:
            with open(sys.argv[1], "rb") as fh:
                head = fh.read(262144)
            # A malformed JUnit DOCUMENT: after optional BOM, whitespace,
            # comments, XML declarations and doctypes in any order, the
            # document itself starts with the COMPLETE root name <testsuite
            # or <testsuites followed by a non-name character.
            prolog = re.compile(
                br"^(?:\xef\xbb\xbf|\s|<!--.*?-->|<\?xml[^>]*\?>|<!DOCTYPE[^>\[]*(?:\[[^\]]*\])?[^>]*>)*",
                re.DOTALL,
            )
            m = prolog.match(head)
            rest = head[m.end():] if m else b""
            # A complete root name is followed by whitespace, a tag
            # terminator, or the actual end of the file (the head read is
            # bounded, so only a short read counts as end-of-file).
            # A short read of the whole file counts as end-of-file; the
            # bound admits a namespace-prefixed root name.
            eof = len(head) < 262144 and len(rest) <= 64
            if re.match(br"^<testsuites?[\s/>]", rest) or (eof and re.match(br"^<testsuites?$", rest)):
                print("__parse-error__")
    except Exception:
        pass
PYEOF
}

# _junit_cases FILE: number of testcase elements in FILE, 0 if FILE does
# not parse as XML. Uses the same parser as the classname rewrite.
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

# _count_cases DIR: number of test cases in the JUnit documents under DIR. A
# document counts as JUnit when its root element is testsuite/testsuites, the
# same publication rule the clc-create step uses; anything else under reports/
# (cypress index files, html, videos) carries no test case.
_count_cases() {
    typeset _dir="$1" _f='' _root='' _n=''
    typeset -i _total=0
    # Counts the same JUnit documents publication accepts: root
    # classification, regardless of the file-name extension.
    if [[ -d "${_dir}" ]]; then
        typeset _tmpFind=""
        _tmpFind="$(mktemp)"
        if ! find "${_dir}" -type f -iname '*.xml' -print0 | LC_ALL=C sort -z > "${_tmpFind}"; then
            echo "WARNING: failed to list reports in ${_dir}" >&2
            rm -f "${_tmpFind}"
        else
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

# _junit_has_failures FILE: true (0) when FILE's JUnit reports failures>0
# or errors>0 or a testcase carries <failure> or <error>. Not a parser for
# non-JUnit XML: root check is done by the caller.
_junit_has_failures() {
    python3 -c '
import sys, xml.etree.ElementTree as ET
def _l(t):
    return t.rsplit("}", 1)[-1] if "}" in t else t
try:
    tree = ET.parse(sys.argv[1])
    root = tree.getroot()
    try:
        if int(root.get("failures", "0")) > 0:
            sys.exit(0)
    except ValueError:
        pass
    try:
        if int(root.get("errors", "0")) > 0:
            sys.exit(0)
    except ValueError:
        pass
    # Namespace-tolerant detection matches the count helper: a failing
    # namespaced testcase must fail the step, never count green.
    suites = []
    if _l(root.tag) in ("testsuite", "testsuites"):
        suites = [root] if _l(root.tag) == "testsuite" else []
        for elem in root.iter():
            if _l(elem.tag) == "testsuite":
                suites.append(elem)
    else:
        for elem in root.iter():
            if _l(elem.tag) == "testsuite":
                suites.append(elem)
    for s in suites:
        try:
            if int(s.get("failures", "0")) > 0:
                sys.exit(0)
        except ValueError:
            pass
        try:
            if int(s.get("errors", "0")) > 0:
                sys.exit(0)
        except ValueError:
            pass
        for tc in s.iter():
            if _l(tc.tag) != "testcase":
                continue
            for child in tc:
                if _l(child.tag) in ("failure", "error"):
                    sys.exit(0)
    if _l(root.tag) == "testsuites":
        try:
            if int(root.get("failures", "0")) > 0:
                sys.exit(0)
        except ValueError:
            pass
        try:
            if int(root.get("errors", "0")) > 0:
                sys.exit(0)
        except ValueError:
            pass
    sys.exit(1)
except SystemExit:
    raise
except Exception:
    sys.exit(1)
' "$1" 2>/dev/null
}

# _published_has_failures: true (0) when any published JUnit carrier under
# ${ARTIFACT_DIR}/junit, ${ARTIFACT_DIR}/reports or reports carries a failure.
# Published carriers are the single-copy outputs (INTEROP-9665); reports/ is
# also checked for the pre-publication case.
_published_has_failures() {
    # An unavailable interpreter can classify nothing: a failed scan, never
    # "no failures found".
    if ! command -v python3 >/dev/null 2>&1; then
        echo "WARNING: failure scan cannot run: python3 is unavailable; treating the scan as a failure" >&2
        _publishedScanFailed=1
        return 0
    fi
    typeset _base="" _f="" _root=""
    _publishedScanFailed=0
    for _base in "${ARTIFACT_DIR:-/tmp/artifacts}/junit" "${ARTIFACT_DIR:-/tmp/artifacts}/reports" "reports"; do
        if [[ -d "${_base}" ]]; then
            typeset _tmpFind=""
            _tmpFind="$(mktemp)"
            # No name filter: publication copies extensionless JUnit
            # unchanged, and _xml_probe skips unrelated non-JUnit files on
            # its own, so a truncated extensionless carrier cannot hide
            # behind its name.
            if ! find "${_base}" -type f -print0 | LC_ALL=C sort -z > "${_tmpFind}"; then
                echo "WARNING: failed to list reports in ${_base}" >&2
                rm -f "${_tmpFind}"
                _publishedScanFailed=1
                return 0
            fi
            while IFS= read -r -d '' _f; do
                _root="$(_xml_probe "${_f}")"
                case "${_root}" in
                    (__parse-error__)
                        echo "WARNING: ${_f} carries a JUnit marker but does not parse; treating the unparseable carrier as a failure" >&2
                        rm -f "${_tmpFind}"
                        # The scan itself failed (not a test-case failure):
                        # the summary carrier must say so.
                        _publishedScanFailed=1
                        return 0
                        ;;
                    (testsuite|testsuites)
                        if _junit_has_failures "${_f}"; then
                            rm -f "${_tmpFind}"
                            return 0
                        fi
                        ;;
                esac
            done < "${_tmpFind}"
            rm -f "${_tmpFind}"
        fi
    done
    return 1
}

# _carrier_evaluate: set _carrierCondition (empty only when the run passed) and
# _carrierCases from the recorded runner status and the reports directory.
_carrier_evaluate() {
    _carrierCases=0
    _carrierCondition=''
    if [[ -z "${_runnerStatus}" ]]; then
        _carrierCondition="the step exited before the cypress runner ran"
        return 0
    fi
    if (( _runnerStatus != 0 )); then
        _carrierCondition="the cypress runner failed"
        return 0
    fi
    if [[ ! -d reports ]]; then
        _carrierCondition="the cypress runner wrote no reports directory"
        return 0
    fi
    _carrierCases="$(_count_cases reports)"
    [[ -n "${_carrierCases}" ]] || _carrierCases=0
    if (( _carrierCases == 0 )); then
        _carrierCondition="the reports directory carries zero parseable test cases"
    fi
    return 0
}

# _carrier_document NAME FAILED MESSAGE: emit the carrier document on stdout.
_carrier_document() {
    typeset _name="$1" _failed="$2" _message="$3"
    if (( _failed )); then
        cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_name}" tests="1" failures="1" errors="0" skipped="0" time="0">
  <testcase name="${_name}: clc smoke outcome" classname="${_name}" time="0">
    <failure message="${_message}" type="clc-smoke-outcome">${_message}</failure>
  </testcase>
</testsuite>
EOF
    else
        cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_name}" tests="1" failures="0" errors="0" skipped="0" time="0">
  <testcase name="${_name}: clc smoke outcome" classname="${_name}" time="0"/>
</testsuite>
EOF
    fi
}

# _publish_junit_carrier: write the carrier and hand one copy to SHARED_DIR.
# It runs from an EXIT trap, so it must never change the exit status: errexit
# and tracing are off inside, and every step is checked rather than fatal.
_publish_junit_carrier() {
    typeset -i _exitRc=$?
    set +ex
    _carrier_evaluate
    # Failing testcase inside a spec carrier also marks the summary carrier failed.
    if [[ -z "${_carrierCondition}" ]] && _published_has_failures; then
        if (( _publishedScanFailed )); then
            _carrierCondition="the published JUnit scan failed"
        else
            _carrierCondition="one or more published JUnit carriers contain failing test cases"
        fi
    fi
    # A nonzero step exit with a clean runner verdict (for example a failed
    # report copy) must still mark the carrier failed, never green.
    if (( _exitRc != 0 )) && [[ -z "${_carrierCondition}" ]]; then
        _carrierCondition="the step failed after the cypress runner completed"
    fi

    typeset _name="${_carrierSuite}"
    if [[ "${MAP_TESTS:-false}" == "true" ]]; then
        _name="${LP_QE__CR__TS_NAME__PFX__ACM:+${LP_QE__CR__TS_NAME__PFX__ACM}--}${_name}"
    fi
    typeset _escapedName=''
    _escapedName="$(_xml_escape "${_name}")"

    typeset -i _failed=0
    typeset _message='' _escapedMessage='' _outA="${ARTIFACT_DIR}/${_carrierFile}" _outS="${SHARED_DIR}/${_carrierFile}"
    mkdir -p "$(dirname "${_outA}")" 2>/dev/null || true
    mkdir -p "$(dirname "${_outS}")" 2>/dev/null || true
    if [[ -n "${_carrierCondition}" ]]; then
        _failed=1
        _message="${_name}: ${_carrierCondition}"
        [[ -n "${_runnerStatus:-}" ]] && _message="${_message}; runner exit code ${_runnerStatus}"
        _message="${_message}; step exit code ${_exitRc}"
        _escapedMessage="$(_xml_escape "${_message}")"
    fi

    # Render the carrier once so neither destination depends on the other:
    # an unwritable ${ARTIFACT_DIR} must not cost ${SHARED_DIR} its copy.
    typeset _renderedCarrier=''
    if ! _renderedCarrier="$(_carrier_document "${_escapedName}" "${_failed}" "${_escapedMessage}")"; then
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
        [[ -n "${_runnerStatus:-}" ]] && _message="${_message}; runner exit code ${_runnerStatus}"
        _message="${_message}; step exit code ${_exitRc}"
        _escapedMessage="$(_xml_escape "${_message}")"
        # A delivery failure is a publication failure: the shared copy cannot
        # report a pass the artifact copy never made.
        _failed=1
        if ! _renderedCarrier="$(_carrier_document "${_escapedName}" "${_failed}" "${_escapedMessage}")"; then
            echo "WARNING: could not render the JUnit carrier with artifact-copy failure" >&2
        fi
    fi
    if ! printf '%s\n' "${_renderedCarrier}" > "${_outS}"; then
        echo "WARNING: could not copy the JUnit carrier into ${_outS}" >&2
    fi
    return 0
}
trap _publish_junit_carrier EXIT

typeset secretsDir="/tmp/secrets"
typeset optionFile="./options.yaml"
typeset awsCredFile="${CLUSTER_PROFILE_DIR}/.awscred"

if [[ "${SKIP_OCP_DEPLOY:-false}" == "true" ]]; then
    cp "${secretsDir}/ci/kubeconfig" "${SHARED_DIR}/kubeconfig"
    cp "${secretsDir}/ci/kubeadmin-password" "${SHARED_DIR}/kubeadmin-password"
fi

cp "${secretsDir}/clc-interop/secret-options-yaml" "${optionFile}"

if [[ -f "${awsCredFile}" ]]; then
    typeset awsAccKeyID=''
    typeset awsAccKeyToken=''

    # tracing off: AWS credentials
    set +x
    awsAccKeyID="$(sed -nE 's/^\s*aws_access_key_id\s*=\s*//p;T;q' "${awsCredFile}")"
    awsAccKeyToken="$(sed -nE 's/^\s*aws_secret_access_key\s*=\s*//p;T;q' "${awsCredFile}")"

    if [[ -z "${awsAccKeyID}" ]] || [[ -z "${awsAccKeyToken}" ]]; then
        echo "ERROR: Failed to extract AWS credentials from ${awsCredFile}" 1>&2
        exit 1
    fi

    yq -o json eval . "${optionFile}" |
    jq -c \
          --arg awsAccKeyID "${awsAccKeyID}" \
          --rawfile awsAccKeyToken <(printf '%s' "${awsAccKeyToken}") \
        '
          .options.connections.apiKeys.aws|=(
                .awsAccessKeyID=$awsAccKeyID |
                .awsSecretAccessKeyID=($awsAccKeyToken | rtrimstr("\n"))
            )
        ' |
    yq -p json -o yaml eval . > "${optionFile}.tmp"
    mv -f "${optionFile}.tmp" "${optionFile}"
    set -x

    unset awsAccKeyID awsAccKeyToken
fi

# tracing off: kubeadmin password
set +x
export CYPRESS_OPTIONS_HUB_PASSWORD=
CYPRESS_OPTIONS_HUB_PASSWORD="$(cat "${SHARED_DIR}/kubeadmin-password")"

typeset cypressBaseUrl=''
cypressBaseUrl="$(oc whoami --show-console)"
typeset cypressHubApiUrl=''
cypressHubApiUrl="$(oc whoami --show-server)"
typeset cypressOcpVersion=''
cypressOcpVersion="$(cat "${secretsDir}/clc/ocp_image_version")"
typeset cloudProviders=''
cloudProviders="$(cat "${secretsDir}/clc/ocp_cloud_providers")"

if [[ -z "${cypressBaseUrl}" ]] || [[ -z "${cypressHubApiUrl}" ]]; then
    echo "ERROR: Console URL or API URL is empty; oc whoami returned no usable value" 1>&2
    exit 1
fi

typeset clcStatus=0

CYPRESS_BASE_URL="${cypressBaseUrl}" \
CYPRESS_HUB_API_URL="${cypressHubApiUrl}" \
CYPRESS_CLC_OCP_IMAGE_VERSION="${cypressOcpVersion}" \
CLOUD_PROVIDERS="${cloudProviders}" \
bash +x ./execute_clc_interop_commands.sh || clcStatus=$?
set -x
_runnerStatus="${clcStatus}"

unset CYPRESS_OPTIONS_HUB_PASSWORD

# Single-copy publication (INTEROP-9665): publish each unique report document once
# JUnit documents (root testsuite/testsuites) -> ${ARTIFACT_DIR}/junit/ ; others -> ${ARTIFACT_DIR}/reports/
typeset reportStatus=0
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
        reportStatus=1
        rm -f "${_tmpFind}"
    else
        while IFS= read -r -d '' _f; do
            if ! _sum="$(sha256sum < "$_f" 2>/dev/null)"; then
                echo "WARNING: failed to hash ${_f}" >&2
                reportStatus=1
                continue
            fi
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
                        reportStatus=1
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
                        reportStatus=1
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
    reportStatus=1
fi
: "Published ${_published_junit} unique JUnit document(s) carrying ${_published_cases} test case(s)."

# Rewrite JUnit classname to step name (INTEROP-9729): preserve name and suite
# Coherent split: namespaced JUnit docs publish as-is (classified, counted,
# never renamed, never remapped); see create for MAP_TESTS floor.
python3 <<'PYEOF' 2>/dev/null || reportStatus=1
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
            e.set("classname", "acm-tests-clc-smoke")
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
python3 <<'PYEOF' 2>/dev/null || reportStatus=1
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

# Carrier decision (INTEROP-9722). The EXIT trap publishes the row; this only
# decides the exit status, so a run that carries no parseable test case can no
# longer stay green, and a run whose published carriers contain failures can
# no longer stay green (masked-failure fix: step must fail when spec JUnit
# carries failures>0 or errors>0).
_carrier_evaluate
typeset _specFailed=0
if _published_has_failures; then
    _specFailed=1
fi
typeset stepStatus=0
if (( clcStatus != 0 )); then
    stepStatus="${clcStatus}"
elif (( reportStatus != 0 )); then
    stepStatus="${reportStatus}"
elif [[ -n "${_carrierCondition}" ]]; then
    stepStatus=1
elif (( _specFailed != 0 )); then
    stepStatus=1
fi
exit "${stepStatus}"
