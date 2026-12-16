#!/bin/bash
set -euo pipefail

# INTEROP-9653 audit: fails when declaration and gate-step posture disagree
# Consumes stackrox carriers junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml and smoke counterpart

ARTIFACT_DIR="${ARTIFACT_DIR:-/tmp/artifacts}"
SHARED_DIR="${SHARED_DIR:-}"
INTEROP__OPP__ACS__EXPECTATION="${INTEROP__OPP__ACS__EXPECTATION:-}"
INTEROP__OPP__ACS__LANE="${INTEROP__OPP__ACS__LANE:-}"
INTEROP__OPP__ACS__TEST="${INTEROP__OPP__ACS__TEST:-}"

_SUITE_READINESS="lp-interop--ACS--OPP--stackrox-opp-readiness"
_SUITE_SMOKE="lp-interop--ACS--OPP--stackrox-opp-smoke"
# Finding 1 fix: carriers are written to flat file directly under SHARED_DIR by
# readiness/smoke steps (complete carrier, all classifications). Audit reads
# from SHARED_DIR flat paths; ARTIFACT_DIR fallback is harmless for local
# testing but not relied on in CI (each step runs in its own pod).
_CARRIER_READINESS="${SHARED_DIR}/junit_${_SUITE_READINESS}.xml"
if [[ ! -f "${_CARRIER_READINESS}" ]]; then
  _CARRIER_READINESS="${ARTIFACT_DIR}/junit_${_SUITE_READINESS}.xml"
fi
_CARRIER_SMOKE="${SHARED_DIR}/junit_${_SUITE_SMOKE}.xml"
if [[ ! -f "${_CARRIER_SMOKE}" ]]; then
  _CARRIER_SMOKE="${ARTIFACT_DIR}/junit_${_SUITE_SMOKE}.xml"
fi
_DECLARATION_TMP="$(mktemp)"
trap 'rm -f "${_DECLARATION_TMP:-}"' EXIT
cat <<'EOF' > "${_DECLARATION_TMP}"
# OPP ACS coverage-claims declaration (INTEROP-9653)
# Machine-readable record of what each lane may claim about ACS coverage.
# Derived by single rule from stanza INTEROP__OPP__ACS__EXPECTATION plus gate-step posture.
# Source: lane stanza env INTEROP__OPP__ACS__EXPECTATION (fail-closed: unset means required)
# Gate-step posture: presence of stackrox-opp-readiness and stackrox-opp-smoke in test stages
# Derivation rule: claim = INTEROP__OPP__ACS__EXPECTATION when gate steps present; otherwise indeterminate
# Evidence: carrier cases acs-absent-by-design (PASSED) and acs-required-but-absent (FAILED) in
#   junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml (suite lp-interop--ACS--OPP--stackrox-opp-readiness, 10 tests 6 skipped on run 2130828893987278848)
#   junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml (suite lp-interop--ACS--OPP--stackrox-opp-smoke, 5 tests 3 skipped on same run)
# Audit test fails when declaration and gate-step posture disagree.
# Preconditions satisfied: PR-A merged (openshift/release#89104 f2886f72 2026-11-30, #89653 ff76b90a 2026-12-08); lane stanzas carry explicit INTEROP__OPP__ACS__EXPECTATION
# Lane scope: live active OPP set ocp-5.0, ocp-5.1, ocp-5.2 (ocp-4.22 pending retirement per INTEROP-9790 New and openshift/release#90103 OPEN branch opp-disable-4.22 c63e56499b65)
version: 1
source:
  env: INTEROP__OPP__ACS__EXPECTATION
  fail_closed: unset-means-required
  carriers:
    - junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml
    - junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml
derivation_rule: claim == INTEROP__OPP__ACS__EXPECTATION when gate_steps_present else indeterminate
lanes:
  ocp-5.0-lpMainline-lp-interop--opp:
    cr--full-stack--aws:
      expectation: absent-by-design
      claim: acs-absent-by-design
      gate_steps:
        - stackrox-opp-readiness
        - stackrox-opp-smoke
      carriers:
        - junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml
        - junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml
    full-stack--fips--aws:
      expectation: absent-by-design
      claim: acs-absent-by-design
      gate_steps:
        - stackrox-opp-readiness
        - stackrox-opp-smoke
      carriers:
        - junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml
        - junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml
  ocp-5.1-lpMainline-lp-interop--opp:
    cr--full-stack--aws:
      expectation: absent-by-design
      claim: acs-absent-by-design
      gate_steps:
        - stackrox-opp-readiness
        - stackrox-opp-smoke
      carriers:
        - junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml
        - junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml
    full-stack--fips--aws:
      expectation: absent-by-design
      claim: acs-absent-by-design
      gate_steps:
        - stackrox-opp-readiness
        - stackrox-opp-smoke
      carriers:
        - junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml
        - junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml
  ocp-5.2-lpMainline-lp-interop--opp:
    cr--full-stack--aws:
      expectation: absent-by-design
      claim: acs-absent-by-design
      gate_steps:
        - stackrox-opp-readiness
        - stackrox-opp-smoke
      carriers:
        - junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml
        - junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml
    full-stack--fips--aws:
      expectation: absent-by-design
      claim: acs-absent-by-design
      gate_steps:
        - stackrox-opp-readiness
        - stackrox-opp-smoke
      carriers:
        - junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml
        - junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml
EOF
_DECLARATION="${_DECLARATION_TMP}"

# JUnit helper: extract classification case name from carrier
_extract_classification() {
  local file="$1"
  if [[ ! -f "${file}" ]]; then
    echo "missing-carrier"
    return 1
  fi
  # Extract testcase name for classification: include present and invalid cases
  python3 -c '
import sys, xml.etree.ElementTree as ET
path=sys.argv[1]
try:
    tree=ET.parse(path)
    root=tree.getroot()
    names=[]
    for tc in root.findall(".//testcase"):
        n=tc.get("name")
        if n in ("acs-absent-by-design","acs-required-but-absent","acs-state-indeterminate","acs-env-invalid","acs-expectation-invalid","acs-present","acs-selftest-failed"):
            names.append(n)
    if len(names)==1:
        print(names[0])
    elif len(names)==0:
        print("no-classification")
    else:
        print("multiple-classification:" + ",".join(names))
except Exception as e:
    print("parse-error:"+str(e))
' "${file}"
}

# Validate expectation is declared
if [[ "${INTEROP__OPP__ACS__EXPECTATION}" != "absent-by-design" && "${INTEROP__OPP__ACS__EXPECTATION}" != "required" ]]; then
  echo "[audit] FAIL: INTEROP__OPP__ACS__EXPECTATION must be required or absent-by-design (got: '${INTEROP__OPP__ACS__EXPECTATION}')" >&2
  echo "[audit] declaration and posture disagree: unset expectation fails closed as required" >&2
  exit 2
fi

# Fail closed on a partial identity: one of LANE/TEST set without the other
# skips the per-entry lookup below, so the audit would validate only the
# declaration shape. Both set or both unset; anything else is a wiring error.
if [[ -n "${INTEROP__OPP__ACS__LANE}" || -n "${INTEROP__OPP__ACS__TEST}" ]] && ! { [[ -n "${INTEROP__OPP__ACS__LANE}" && -n "${INTEROP__OPP__ACS__TEST}" ]]; }; then
  echo "[audit] FAIL: INTEROP__OPP__ACS__LANE and INTEROP__OPP__ACS__TEST must be set together (got lane='${INTEROP__OPP__ACS__LANE}' test='${INTEROP__OPP__ACS__TEST}')" >&2
  exit 2
fi

# Finding 3 fix: parse declaration YAML with python3 to verify active lane entry
# Minimal check: lanes/<lane>/<test> must exist, its expectation must match env,
# and its claim must be consistent. No full gate-step posture verification beyond
# this entry consistency (limitation noted).
if [[ -n "${INTEROP__OPP__ACS__LANE}" && -n "${INTEROP__OPP__ACS__TEST}" ]]; then
  if [[ -f "${_DECLARATION}" ]]; then
    _decl_check=$(python3 -c '
import sys
decl_path=sys.argv[1]
lane=sys.argv[2]
test=sys.argv[3]
expectation=sys.argv[4]
# Fallback parser scoped to generated declaration shape: version/source/lanes top-level keys; lanes -> <lane-key> -> <test-key> -> {expectation, claim, gate_steps, carriers}; two-space indentation, no anchors, no multiline scalars. yaml remains preferred path.
def _fallback_parse(path):
    def _scalar(value):
        # Match PyYAML plain-scalar handling for the declaration vocabulary:
        # a value wrapped in matching quotes means the unquoted text, so both
        # parsers read expectation and claim identically.
        if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
            return value[1:-1]
        return value
    lanes = {}
    current_top = None
    current_lane = None
    current_test = None
    in_list = None
    expected_list_indent = None
    with open(path) as f:
        lines = f.readlines()
    for idx, raw in enumerate(lines, 1):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        stripped = raw.lstrip()
        indent = len(raw) - len(stripped)
        if indent % 2 != 0:
            raise ValueError(f"unexpected indent {indent} at line {idx}")
        content = stripped.rstrip("\n")
        if content.startswith("- "):
            if in_list is None or indent != expected_list_indent:
                raise ValueError(f"unexpected list item at line {idx}: {raw.rstrip()}")
            continue
        if ":" not in content:
            raise ValueError(f"expected \":\" at line {idx}: {raw.rstrip()}")
        key, _, val = content.partition(":")
        key = _scalar(key.strip())
        val = _scalar(val.strip())
        if indent == 0:
            if key == "lanes":
                if val != "":
                    raise ValueError(f"lanes should have empty value at line {idx}")
                current_top = "lanes"
                current_lane = None
                current_test = None
                in_list = None
            elif key == "source":
                if val != "":
                    raise ValueError(f"source should have empty value at line {idx}")
                current_top = "source"
                current_lane = None
                current_test = None
                in_list = None
            elif key in ("version", "derivation_rule"):
                current_top = None
                in_list = None
                current_lane = None
                current_test = None
            else:
                raise ValueError(f"unexpected top-level key {repr(key)} at line {idx}")
        elif indent == 2:
            if current_top == "source":
                if key == "carriers":
                    if val != "":
                        raise ValueError(f"expected empty value for carriers at line {idx}")
                    in_list = "source_carriers"
                    expected_list_indent = 4
                elif key in ("env", "fail_closed"):
                    in_list = None
                else:
                    raise ValueError(f"unexpected source field {repr(key)} at line {idx}")
            elif current_top == "lanes":
                if val != "":
                    raise ValueError(f"expected empty value for lane at line {idx}")
                current_lane = key
                if current_lane in lanes:
                    raise ValueError(f"duplicate lane {repr(key)} at line {idx}")
                lanes[current_lane] = {}
                current_test = None
                in_list = None
            else:
                raise ValueError(f"unexpected indent 2 outside source/lanes at line {idx}")
        elif indent == 4:
            if current_top == "lanes":
                if current_lane is None:
                    raise ValueError(f"test entry outside lane at line {idx}")
                if val != "":
                    raise ValueError(f"expected empty value for test at line {idx}")
                current_test = key
                if current_test in lanes[current_lane]:
                    raise ValueError(f"duplicate test {repr(key)} at line {idx}")
                lanes[current_lane][current_test] = {}
                in_list = None
            else:
                raise ValueError(f"unexpected indent 4 outside lanes at line {idx}")
        elif indent == 6:
            if current_top == "lanes":
                if current_lane is None or current_test is None:
                    raise ValueError(f"field outside test at line {idx}")
                if key in ("expectation", "claim"):
                    lanes[current_lane][current_test][key] = val
                    in_list = None
                elif key in ("gate_steps", "carriers"):
                    if val != "":
                        raise ValueError(f"expected empty value for list field {repr(key)} at line {idx}")
                    in_list = key
                    expected_list_indent = 8
                else:
                    raise ValueError(f"unexpected field {repr(key)} at line {idx}")
            else:
                raise ValueError(f"unexpected indent 6 outside lanes at line {idx}")
        elif indent == 8:
            raise ValueError(f"unexpected indent 8 non-list at line {idx}: {raw.rstrip()}")
        else:
            raise ValueError(f"unexpected indent {indent} at line {idx}")
    return {"lanes": lanes}
try:
    import yaml
    with open(decl_path) as f:
        data = yaml.safe_load(f)
except ImportError:
    try:
        data = _fallback_parse(decl_path)
    except Exception as e:
        print(f"parse-error:{e}")
        sys.exit(0)
except Exception as e:
    print(f"parse-error:{e}")
    sys.exit(0)
lanes=data.get("lanes",{})
if lane not in lanes:
    print(f"missing-lane:{lane}")
    sys.exit(0)
lane_data=lanes[lane]
if test not in lane_data:
    print(f"missing-test:{test}")
    sys.exit(0)
entry=lane_data[test]
exp=entry.get("expectation","")
claim=entry.get("claim","")
if exp != expectation:
    print(f"expectation-mismatch:declaration={exp} env={expectation}")
    sys.exit(0)
# claim consistency: absent-by-design => acs-absent-by-design, required => acs-required-but-absent or acs-present (present case)
# For now enforce that claim exists and matches expected mapping for absent-by-design
if expectation == "absent-by-design" and claim != "acs-absent-by-design":
    print(f"claim-mismatch:expectation={expectation} claim={claim}")
    sys.exit(0)
if expectation == "required" and claim not in ("acs-present","acs-required-but-absent"):
    if not claim:
        print(f"claim-missing:expectation={expectation}")
        sys.exit(0)
    print(f"claim-mismatch:expectation={expectation} claim={claim}")
    sys.exit(0)
print("ok")
' "${_DECLARATION}" "${INTEROP__OPP__ACS__LANE}" "${INTEROP__OPP__ACS__TEST}" "${INTEROP__OPP__ACS__EXPECTATION}") || true
    if [[ "${_decl_check}" != "ok" ]]; then
      echo "[audit] FAIL: declaration entry mismatch for ${INTEROP__OPP__ACS__LANE}/${INTEROP__OPP__ACS__TEST}: ${_decl_check}" >&2
      exit 1
    fi
  else
    echo "[audit] FAIL: declaration file not found at ${_DECLARATION}" >&2
    exit 1
  fi
else
  # Fallback when lane/test env not wired: keep minimal file existence check but
  # do not grep (which matches header comments). Require valid YAML with lanes.
  if [[ -f "${_DECLARATION}" ]]; then
    if ! python3 -c '
import sys
decl_path=sys.argv[1]
# Fallback parser scoped to generated declaration shape: version/source/lanes top-level keys; lanes -> <lane-key> -> <test-key> -> {expectation, claim, gate_steps, carriers}; two-space indentation, no anchors, no multiline scalars. yaml remains preferred path.
def _fallback_parse(path):
    def _scalar(value):
        # Match PyYAML plain-scalar handling for the declaration vocabulary:
        # a value wrapped in matching quotes means the unquoted text, so both
        # parsers read expectation and claim identically.
        if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
            return value[1:-1]
        return value
    lanes = {}
    current_top = None
    current_lane = None
    current_test = None
    in_list = None
    expected_list_indent = None
    with open(path) as f:
        lines = f.readlines()
    for idx, raw in enumerate(lines, 1):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        stripped = raw.lstrip()
        indent = len(raw) - len(stripped)
        if indent % 2 != 0:
            raise ValueError(f"unexpected indent {indent} at line {idx}")
        content = stripped.rstrip("\n")
        if content.startswith("- "):
            if in_list is None or indent != expected_list_indent:
                raise ValueError(f"unexpected list item at line {idx}: {raw.rstrip()}")
            continue
        if ":" not in content:
            raise ValueError(f"expected \":\" at line {idx}: {raw.rstrip()}")
        key, _, val = content.partition(":")
        key = _scalar(key.strip())
        val = _scalar(val.strip())
        if indent == 0:
            if key == "lanes":
                if val != "":
                    raise ValueError(f"lanes should have empty value at line {idx}")
                current_top = "lanes"
                current_lane = None
                current_test = None
                in_list = None
            elif key == "source":
                if val != "":
                    raise ValueError(f"source should have empty value at line {idx}")
                current_top = "source"
                current_lane = None
                current_test = None
                in_list = None
            elif key in ("version", "derivation_rule"):
                current_top = None
                in_list = None
                current_lane = None
                current_test = None
            else:
                raise ValueError(f"unexpected top-level key {repr(key)} at line {idx}")
        elif indent == 2:
            if current_top == "source":
                if key == "carriers":
                    if val != "":
                        raise ValueError(f"expected empty value for carriers at line {idx}")
                    in_list = "source_carriers"
                    expected_list_indent = 4
                elif key in ("env", "fail_closed"):
                    in_list = None
                else:
                    raise ValueError(f"unexpected source field {repr(key)} at line {idx}")
            elif current_top == "lanes":
                if val != "":
                    raise ValueError(f"expected empty value for lane at line {idx}")
                current_lane = key
                if current_lane in lanes:
                    raise ValueError(f"duplicate lane {repr(key)} at line {idx}")
                lanes[current_lane] = {}
                current_test = None
                in_list = None
            else:
                raise ValueError(f"unexpected indent 2 outside source/lanes at line {idx}")
        elif indent == 4:
            if current_top == "lanes":
                if current_lane is None:
                    raise ValueError(f"test entry outside lane at line {idx}")
                if val != "":
                    raise ValueError(f"expected empty value for test at line {idx}")
                current_test = key
                if current_test in lanes[current_lane]:
                    raise ValueError(f"duplicate test {repr(key)} at line {idx}")
                lanes[current_lane][current_test] = {}
                in_list = None
            else:
                raise ValueError(f"unexpected indent 4 outside lanes at line {idx}")
        elif indent == 6:
            if current_top == "lanes":
                if current_lane is None or current_test is None:
                    raise ValueError(f"field outside test at line {idx}")
                if key in ("expectation", "claim"):
                    lanes[current_lane][current_test][key] = val
                    in_list = None
                elif key in ("gate_steps", "carriers"):
                    if val != "":
                        raise ValueError(f"expected empty value for list field {repr(key)} at line {idx}")
                    in_list = key
                    expected_list_indent = 8
                else:
                    raise ValueError(f"unexpected field {repr(key)} at line {idx}")
            else:
                raise ValueError(f"unexpected indent 6 outside lanes at line {idx}")
        elif indent == 8:
            raise ValueError(f"unexpected indent 8 non-list at line {idx}: {raw.rstrip()}")
        else:
            raise ValueError(f"unexpected indent {indent} at line {idx}")
    return {"lanes": lanes}
try:
    import yaml
    data = yaml.safe_load(open(decl_path))
    if not isinstance(data, dict) or "lanes" not in data or not isinstance(data.get("lanes"), dict) or not data["lanes"]:
        raise ValueError("missing or empty lanes")
    if not any(isinstance(v, dict) and len(v) > 0 for v in data["lanes"].values()):
        raise ValueError("empty declaration: no lanes with tests")
except ImportError:
    try:
        data = _fallback_parse(decl_path)
        if "lanes" not in data or not isinstance(data.get("lanes"), dict) or not data["lanes"]:
            raise ValueError("missing or empty lanes")
        if not any(isinstance(v, dict) and len(v) > 0 for v in data["lanes"].values()):
            raise ValueError("empty declaration: no lanes with tests")
    except Exception as e:
        print(f"parse-error:{e}", file=sys.stderr)
        sys.exit(1)
except Exception as e:
    print(f"parse-error:{e}", file=sys.stderr)
    sys.exit(1)
' "${_DECLARATION}"; then
      echo "[audit] FAIL: declaration file is not valid YAML" >&2
      exit 1
    fi
  else
    echo "[audit] FAIL: declaration file not found at ${_DECLARATION}" >&2
    exit 1
  fi
fi

# Extract carrier classifications
class_readiness=""
class_smoke=""
class_readiness=$(_extract_classification "${_CARRIER_READINESS}") || true
class_smoke=$(_extract_classification "${_CARRIER_SMOKE}") || true

echo "[audit] expectation=${INTEROP__OPP__ACS__EXPECTATION} readiness=${class_readiness} smoke=${class_smoke} lane=${INTEROP__OPP__ACS__LANE} test=${INTEROP__OPP__ACS__TEST}"

# Derivation rule: claim == expectation when gate steps present
# Gate posture for OPP lanes is present (both stackrox steps wired)
# Expected classification: absent-by-design => acs-absent-by-design; required => absent produces acs-required-but-absent, present produces acs-present
# Finding 2 fix: validate BOTH carriers in required mode strictly
if [[ "${INTEROP__OPP__ACS__EXPECTATION}" == "absent-by-design" ]]; then
  if [[ "${class_readiness}" != "acs-absent-by-design" ]]; then
    echo "[audit] FAIL: declaration claims acs-absent-by-design but readiness carrier is ${class_readiness}" >&2
    exit 1
  fi
  if [[ "${class_smoke}" != "acs-absent-by-design" ]]; then
    echo "[audit] FAIL: declaration claims acs-absent-by-design but smoke carrier is ${class_smoke}" >&2
    exit 1
  fi
else
  # required: accept only explicit valid present classifications, reject all else
  # Valid present for OPP lanes is acs-present (both carriers when ACS is present)
  # Reject: missing-carrier, parse-error, no-classification, multiple-classification,
  # acs-state-indeterminate, acs-env-invalid, acs-expectation-invalid,
  # acs-required-but-absent, acs-absent-by-design, acs-selftest-failed, any other
  for cls in "${class_readiness}" "${class_smoke}"; do
    case "${cls}" in
      acs-present)
        ;;
      *)
        echo "[audit] FAIL: lane requires ACS but carrier shows ${cls} (expected acs-present on both carriers)" >&2
        exit 1
        ;;
    esac
  done
fi

echo "[audit] PASS: declaration and posture agree"
exit 0
