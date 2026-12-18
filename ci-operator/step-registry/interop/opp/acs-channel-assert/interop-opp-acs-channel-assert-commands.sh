#!/bin/bash
set -euo pipefail
shopt -s inherit_errexit
shopt -u patsub_replacement 2>/dev/null || true

# INTEROP-9655: lane-side assertion that the deployed ACS operator policy
# enforces exactly one channel key and that it is stable. Fails loudly
# if zero, multiple, or unexpected channel, passes silent otherwise.
# Emits JUnit carrier lp-interop--OPP--policy-collection-acs-channel
# for triage visibility. Runs after acm-policies-openshift-plus.

_jn="policy-collection-acs-channel"
_jsuite="lp-interop--OPP--${_jn}"
_jfile="${ARTIFACT_DIR:-/tmp}/junit_${_jsuite}.xml"
_junit_start=$(date +%s)
_junit_done=0
_class="acm-aps-unclassified"
_class_detail="no classification recorded"
_props="${ARTIFACT_DIR:-/tmp}/acs-channel-assert.properties"

# --- helpers ---
_xml_escape() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  s="${s//\"/&quot;}"
  s="${s//\'/&apos;}"
  printf '%s' "${s}"
}

_junit_seed() {
  mkdir -p "$(dirname "${_jfile}")" 2>/dev/null || true
  local _tmp
  _tmp=$(mktemp "$(dirname "${_jfile}")/.junit-XXXXXX")
  cat > "${_tmp}" <<JUNITEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_jsuite}" tests="1" failures="1" errors="0" skipped="0" time="0">
  <testcase name="${_jn}" classname="interop-opp-acs-channel-assert" time="0">
    <failure message="step terminated before completion" type="StepTerminated">pre-seeded default failure; step did not reach terminal classification</failure>
  </testcase>
</testsuite>
JUNITEOF
  mv -f "${_tmp}" "${_jfile}"
}

_junit_emit() {
  (( _junit_done )) && return 0
  _junit_done=1
  local _jr="${1:-0}"
  local _je
  _je=$(date +%s) || _je=${_junit_start}
  local _jd=$((_je - _junit_start))
  local _fc=0 _ec=0 _fx=""
  if (( _jr != 0 )); then
    _fc=1
    local _msg _edetail
    _msg=$(_xml_escape "${_jn} failed: ${_class} - ${_class_detail}")
    _edetail=$(_xml_escape "${_class_detail}")
    if [[ "${_class}" == acm-aps-unclassified:* ]]; then
      _ec=1
      _fx="<error message=\"${_msg}\" type=\"${_class}\">${_edetail}</error>"
    else
      _fx="<failure message=\"${_msg}\" type=\"${_class}\">${_edetail}</failure>"
    fi
  fi
  local _tmp
  _tmp=$(mktemp "$(dirname "${_jfile}")/.junit-XXXXXX")
  cat > "${_tmp}" <<JUNITEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="${_jsuite}" tests="1" failures="${_fc}" errors="${_ec}" skipped="0" time="${_jd}">
  <testcase name="${_jn}" classname="interop-opp-acs-channel-assert" time="${_jd}">
    ${_fx}
  </testcase>
</testsuite>
JUNITEOF
  mv -f "${_tmp}" "${_jfile}" || {
    echo "ERROR: failed to move JUnit report" >&2
    rm -f "${_tmp}" "${_jfile}" 2>/dev/null || true
    return 1
  }
  rm -f "${_tmp}" 2>/dev/null || true
  if [[ -n "${SHARED_DIR:-}" ]]; then
    mkdir -p "${SHARED_DIR}/junit" 2>/dev/null || true
    cp "${_jfile}" "${SHARED_DIR}/junit/" 2>/dev/null || true
  fi
  local _counts
  _counts=$(python3 - "${_jfile}" <<'PYEOF' 2>/dev/null || echo "0 0 0"
import sys, xml.etree.ElementTree as ET
try:
    r = ET.parse(sys.argv[1]).getroot()
    print(r.get("tests", "0"), r.get("failures", "0"), r.get("errors", "0"))
except Exception:
    print("0 0 0")
PYEOF
)
  local _t _f _e
  read -r _t _f _e <<<"${_counts}"
  if (( _t < 1 )) || { (( _jr != 0 )) && (( _f + _e < 1 )); }; then
    echo ">>> JUNIT CONTRACT VIOLATION: tests=${_t} failures=${_f} errors=${_e} exit=${_jr}" >&2
    return 1
  fi
  echo ">>> JUNIT: ${_jfile} sha256=$(sha256sum "${_jfile}" | cut -d' ' -f1) bytes=$(wc -c < "${_jfile}")"
  return 0
}

_classify() {
  if [[ "${_class}" == "acm-aps-unclassified" ]]; then
    _class="${1}"
    _class_detail="${2}"
  fi
}

_on_exit() {
  local _rc="${1:-0}"
  set +e
  if ! _junit_emit "${_rc}"; then
    if (( _rc == 0 )); then _rc=1; fi
  fi
  exit "${_rc}"
}
_exit_rc=0
trap '_exit_rc=$?; _on_exit "${_exit_rc}"' EXIT
trap '_on_exit 143 TERM' TERM
trap '_on_exit 130 INT' INT

# --- main ---
if [[ -f "${SHARED_DIR}/kubeconfig" ]]; then
  export KUBECONFIG="${SHARED_DIR}/kubeconfig"
fi
ARTIFACT_DIR="${ARTIFACT_DIR:-/tmp/artifacts}"
mkdir -p "${ARTIFACT_DIR}"
_junit_seed
: > "${_props}"

echo ">>> PHASE: ACS channel assertion (expect exactly one channel=stable)"

# Source check: clone policy-collection at pinned ref and verify file
POLICY_COLLECTION_REF="${POLICY_COLLECTION_REF:-6d80aff5dda558516fced50640d028bce8dd2341}"
if [[ ! "${POLICY_COLLECTION_REF}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "ERROR: POLICY_COLLECTION_REF must be 40 hex, got '${POLICY_COLLECTION_REF}'" >&2
  _classify "acs-channel-query-failed" "POLICY_COLLECTION_REF invalid format"
  exit 1
fi

_tmp_clone=$(mktemp -d /tmp/policy-collection-acs-assert-XXXXXX)
cleanup_clone() { rm -rf "${_tmp_clone}" 2>/dev/null || true; }
trap '_exit_rc=$?; cleanup_clone; _on_exit "${_exit_rc}"' EXIT
trap '_exit_rc=$?; cleanup_clone; _on_exit 143 TERM' TERM
trap '_exit_rc=$?; cleanup_clone; _on_exit 130 INT' INT

echo ">>> cloning policy-collection at ${POLICY_COLLECTION_REF}"
if ! git clone --depth 1 --filter=blob:none https://github.com/stolostron/policy-collection.git "${_tmp_clone}/policy-collection" 2>&1; then
  echo "ERROR: failed to clone policy-collection" >&2
  _classify "acs-channel-query-failed" "git clone failed for policy-collection"
  exit 1
fi
if ! git -C "${_tmp_clone}/policy-collection" fetch --depth 1 origin "${POLICY_COLLECTION_REF}" 2>&1; then
  echo "ERROR: failed to fetch ref ${POLICY_COLLECTION_REF}" >&2
  _classify "acs-channel-query-failed" "git fetch failed for ${POLICY_COLLECTION_REF}"
  exit 1
fi
if ! git -C "${_tmp_clone}/policy-collection" checkout "${POLICY_COLLECTION_REF}" 2>&1; then
  echo "ERROR: failed to checkout ${POLICY_COLLECTION_REF}" >&2
  _classify "acs-channel-query-failed" "git checkout failed for ${POLICY_COLLECTION_REF}"
  exit 1
fi
_src_file="${_tmp_clone}/policy-collection/policygenerator/policy-sets/stable/openshift-plus/input-acs-central/policy-acs-operator-central.yaml"
if [[ ! -f "${_src_file}" ]]; then
  echo "ERROR: source file not found at ${_src_file}" >&2
  _classify "acs-channel-not-found" "source file missing at expected path"
  exit 1
fi

# Count channel keys in source file (raw grep, not yaml parse, to catch duplicates)
_src_channel_count=$(grep -c "^[[:space:]]*channel:" "${_src_file}" 2>/dev/null || true)
if [[ -z "${_src_channel_count}" ]]; then echo "WARNING: could not read ${_src_file}, treating as 0" >&2; _src_channel_count=0; fi
_src_channel_value=$(grep "^[[:space:]]*channel:" "${_src_file}" 2>/dev/null | head -n 1 | sed -E 's/^[[:space:]]*channel:[[:space:]]*//;s/[[:space:]]*$//' || echo "")

echo ">>> source check: count=${_src_channel_count} value='${_src_channel_value}' file=${_src_file}"

if [[ "${_src_channel_count}" -eq 0 ]]; then
  echo "ERROR: zero channel keys in source file" >&2
  _classify "acs-channel-not-found" "zero channel keys in ${_src_file}"
  exit 1
fi
if [[ "${_src_channel_count}" -gt 1 ]]; then
  echo "ERROR: multiple channel keys (${_src_channel_count}) in source file" >&2
  _classify "acs-channel-duplicate" "multiple channel keys (${_src_channel_count}) in ${_src_file}"
  exit 1
fi
if [[ "${_src_channel_value}" != "stable" ]]; then
  echo "ERROR: channel value '${_src_channel_value}' != stable" >&2
  _classify "acs-channel-unexpected" "channel '${_src_channel_value}' != stable in ${_src_file}"
  exit 1
fi

echo ">>> source check passed: exactly one channel=stable"

# Live cluster check: query OperatorPolicy and Policy templates
# Prefer OperatorPolicy CRD, fallback to Policy
_oc_get() {
  oc --request-timeout=30s "$@" 2>&1
}

# Try OperatorPolicy first
_live_json=""
_live_rc=0
_live_json=$(_oc_get get operatorpolicies.policy.open-cluster-management.io -A -o json 2>&1) || _live_rc=$?
if (( _live_rc == 0 )) && [[ -n "${_live_json}" ]]; then
  echo ">>> live check via OperatorPolicy"
  _live_result=$(python3 - "${_live_json}" <<'PY' 2>&1 || echo "error"
import json, sys
try:
    data=json.loads(sys.argv[1])
except Exception as e:
    print(f"error: json parse {e}")
    sys.exit(0)
channels=[]
for item in data.get("items", []):
    spec=item.get("spec",{})
    sub=spec.get("subscription",{})
    if sub.get("name")=="rhacs-operator":
        ch=sub.get("channel")
        if ch is not None:
            channels.append(ch)
print(f"count:{len(channels)}")
for c in channels:
    print(f"value:{c}")
PY
)
  echo "${_live_result}"
  if echo "${_live_result}" | grep -q "^error"; then
    echo "WARNING: OperatorPolicy parse error, falling back to Policy" >&2
  else
    _live_count=$(echo "${_live_result}" | grep "^count:" | cut -d: -f2 | tr -d ' ' || true)
    if [[ -n "${_live_count}" ]]; then
      if [[ "${_live_count}" -eq 0 ]]; then
        echo "ERROR: zero channel keys in live OperatorPolicy" >&2
        _classify "acs-channel-not-found" "zero channel keys in live OperatorPolicy (name rhacs-operator)"
        exit 1
      fi
      _live_value=$(echo "${_live_result}" | grep "^value:" 2>/dev/null | head -n 1 | cut -d: -f2- | sed 's/^ *//' || true)
      _live_extra=$(echo "${_live_result}" | grep "^value:" 2>/dev/null | wc -l | tr -d ' ' || true)
      if [[ -z "${_live_value}" ]]; then _live_value=""; fi
      if [[ -z "${_live_extra}" ]]; then _live_extra=0; fi
      if [[ "${_live_count}" -gt 1 ]]; then
        echo "ERROR: multiple channel keys (${_live_count}) in live OperatorPolicy" >&2
        _classify "acs-channel-duplicate" "multiple channel keys (${_live_count}) in live OperatorPolicy"
        exit 1
      fi
      if [[ "${_live_value}" != "stable" ]]; then
        echo "ERROR: live channel '${_live_value}' != stable" >&2
        _classify "acs-channel-unexpected" "live channel '${_live_value}' != stable"
        exit 1
      fi
      echo ">>> live OperatorPolicy check passed: exactly one channel=stable"
      cleanup_clone
      # restore traps without cleanup
      trap '_exit_rc=$?; _on_exit "${_exit_rc}"' EXIT
      trap '_on_exit 143 TERM' TERM
      trap '_on_exit 130 INT' INT
      exit 0
    fi
  fi
fi

# Fallback: check Policy objects in policies namespace
echo ">>> live check via Policy fallback"
_live_policy_json=""
_live_policy_rc=0
_live_policy_json=$(_oc_get get policies -n policies -o json 2>&1) || _live_policy_rc=$?
if (( _live_policy_rc != 0 )); then
  echo "ERROR: failed to get policies: ${_live_policy_json}" >&2
  _classify "acs-channel-query-failed" "oc get policies failed: $(echo "${_live_policy_json}" | head -c 200)"
  exit 1
fi

_live_policy_result=$(python3 - "${_live_policy_json}" <<'PY' 2>&1 || echo "error"
import json, sys
try:
    data=json.loads(sys.argv[1])
except Exception as e:
    print(f"error: json parse {e}")
    sys.exit(0)
channels=[]
for item in data.get("items", []):
    spec=item.get("spec",{})
    for tmpl in spec.get("policy-templates", []):
        obj=tmpl.get("objectDefinition",{})
        if obj.get("kind")=="OperatorPolicy":
            sub=obj.get("spec",{}).get("subscription",{})
            if sub.get("name")=="rhacs-operator":
                ch=sub.get("channel")
                if ch is not None:
                    channels.append(ch)
print(f"count:{len(channels)}")
for c in channels:
    print(f"value:{c}")
PY
)
echo "${_live_policy_result}"
if echo "${_live_policy_result}" | grep -q "^error"; then
  echo "ERROR: Policy parse error" >&2
  _classify "acs-channel-query-failed" "Policy json parse failed"
  exit 1
fi
_live_count=$(echo "${_live_policy_result}" | grep "^count:" | cut -d: -f2 | tr -d ' ' || true)

if [[ -z "${_live_count}" ]]; then
  echo "ERROR: could not determine live channel count" >&2
  _classify "acs-channel-query-failed" "live channel count undetermined"
  exit 1
fi
if [[ "${_live_count}" -eq 0 ]]; then
  echo "ERROR: zero channel keys in live Policy" >&2
  _classify "acs-channel-not-found" "zero channel keys in live Policy templates"
  exit 1
fi
_live_value=$(echo "${_live_policy_result}" | grep "^value:" 2>/dev/null | head -n 1 | cut -d: -f2- | sed 's/^ *//' || true)
if [[ -z "${_live_value}" ]]; then _live_value=""; fi
if [[ "${_live_count}" -gt 1 ]]; then
  echo "ERROR: multiple channel keys (${_live_count}) in live Policy" >&2
  _classify "acs-channel-duplicate" "multiple channel keys (${_live_count}) in live Policy"
  exit 1
fi
if [[ "${_live_value}" != "stable" ]]; then
  echo "ERROR: live channel '${_live_value}' != stable" >&2
  _classify "acs-channel-unexpected" "live channel '${_live_value}' != stable in Policy"
  exit 1
fi

echo ">>> live Policy check passed: exactly one channel=stable"

cleanup_clone
trap '_exit_rc=$?; _on_exit "${_exit_rc}"' EXIT
trap '_on_exit 143 TERM' TERM
trap '_on_exit 130 INT' INT
exit 0
