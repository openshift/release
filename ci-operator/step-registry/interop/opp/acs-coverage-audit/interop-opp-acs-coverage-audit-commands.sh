#!/bin/bash
set -euo pipefail

# INTEROP-9653 audit: fails when declaration and gate-step posture disagree
# Consumes stackrox carriers junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml and smoke counterpart

ARTIFACT_DIR="${ARTIFACT_DIR:-/tmp/artifacts}"
SHARED_DIR="${SHARED_DIR:-}"
INTEROP__OPP__ACS__EXPECTATION="${INTEROP__OPP__ACS__EXPECTATION:-}"

_SUITE_READINESS="lp-interop--ACS--OPP--stackrox-opp-readiness"
_SUITE_SMOKE="lp-interop--ACS--OPP--stackrox-opp-smoke"
_CARRIER_READINESS="${ARTIFACT_DIR}/junit_lp-interop--ACS--OPP--stackrox-opp-readiness.xml"
_CARRIER_SMOKE="${ARTIFACT_DIR}/junit_lp-interop--ACS--OPP--stackrox-opp-smoke.xml"
_DECLARATION="ci-operator/config/RedHatQE/interop-testing/opp-acs-coverage-claims.yaml"

# JUnit helper: extract classification case name from carrier
_extract_classification() {
  local file="$1"
  if [[ ! -f "${file}" ]]; then
    echo "missing-carrier"
    return 1
  fi
  # Extract testcase name for classification: acs-absent-by-design, acs-required-but-absent, acs-state-indeterminate
  python3 -c '
import sys, xml.etree.ElementTree as ET
path=sys.argv[1]
try:
    tree=ET.parse(path)
    root=tree.getroot()
    names=[]
    for tc in root.findall(".//testcase"):
        n=tc.get("name")
        if n in ("acs-absent-by-design","acs-required-but-absent","acs-state-indeterminate","acs-env-invalid"):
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

# Extract carrier classifications
class_readiness=""
class_smoke=""
class_readiness=$(_extract_classification "${_CARRIER_READINESS}") || true
class_smoke=$(_extract_classification "${_CARRIER_SMOKE}") || true

echo "[audit] expectation=${INTEROP__OPP__ACS__EXPECTATION} readiness=${class_readiness} smoke=${class_smoke}"

# Derivation rule: claim == expectation when gate steps present
# Gate posture for OPP lanes is present (both stackrox steps wired)
# Expected classification: absent-by-design => acs-absent-by-design; required => absent produces acs-required-but-absent, present produces passed assertions
expected_class=""
if [[ "${INTEROP__OPP__ACS__EXPECTATION}" == "absent-by-design" ]]; then
  expected_class="acs-absent-by-design"
else
  expected_class="acs-required-but-absent"
  # For required lanes, if ACS present then classification would be present-related cases; but for audit we check that absent-by-design claim does not appear on required
fi

# Audit: readiness carrier must match expected
if [[ "${expected_class}" == "acs-absent-by-design" ]]; then
  if [[ "${class_readiness}" != "acs-absent-by-design" ]]; then
    echo "[audit] FAIL: declaration claims acs-absent-by-design but readiness carrier is ${class_readiness}" >&2
    exit 1
  fi
  if [[ "${class_smoke}" != "acs-absent-by-design" ]]; then
    echo "[audit] FAIL: declaration claims acs-absent-by-design but smoke carrier is ${class_smoke}" >&2
    exit 1
  fi
else
  # required lanes must not carry absent-by-design
  if [[ "${class_readiness}" == "acs-absent-by-design" ]]; then
    echo "[audit] FAIL: lane requires ACS but carrier shows absent-by-design" >&2
    exit 1
  fi
fi

# Also verify declaration file is reachable and consistent
if [[ -f "${_DECLARATION}" ]]; then
  if ! grep -q "${INTEROP__OPP__ACS__EXPECTATION}" "${_DECLARATION}"; then
    echo "[audit] WARN: declaration file does not contain expectation ${INTEROP__OPP__ACS__EXPECTATION}" >&2
  fi
fi

echo "[audit] PASS: declaration and posture agree"
exit 0
