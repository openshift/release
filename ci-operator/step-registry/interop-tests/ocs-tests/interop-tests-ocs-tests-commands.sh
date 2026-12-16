#!/bin/bash

set -euo pipefail
shopt -s inherit_errexit

# --- Trace-to-file: always capture, dump on failure only ---
_xtrace_log="/tmp/xtrace-$(basename "$0" .sh).log"
exec {_xtrace_fd}>"${_xtrace_log}"
BASH_XTRACEFD=${_xtrace_fd}
set -x

# shellcheck disable=SC2154
_opp_cleanup() {
  _exit_code="${1:-$?}"
  set +x 2>/dev/null
  # Scrub credentials before copying
  sed -i -E \
    -e 's/(password|token|secret|key|credential)=[^ ]*/\1=REDACTED/gi' \
    -e 's/Bearer [A-Za-z0-9._~+\/=-]+/Bearer [REDACTED]/g' \
    -e 's/password=[^ &]+/password=[REDACTED]/g' \
    -e 's/token=[^ &]+/token=[REDACTED]/g' \
    -e 's|://[^:@/]*:[^:@/]*@|://[REDACTED]:[REDACTED]@|g' \
    "${_xtrace_log}" 2>/dev/null || true
  if [[ ${_exit_code} -ne 0 && -n "${ARTIFACT_DIR:-}" ]]; then
    cp "${_xtrace_log}" "${ARTIFACT_DIR}/" 2>/dev/null || true
    echo ">>> TRACE: xtrace log saved to artifacts (exit code ${_exit_code})"
  fi
}
trap '_opp_cleanup' EXIT

echo ">>> PHASE: initialization"

CLUSTER_VERSION=$(oc get clusterVersion version -o jsonpath='{$.status.desired.version}')
OCP_MAJOR_MINOR=$(echo "${CLUSTER_VERSION}" | cut -d '.' -f1,2)
OCP_VERSION="${OCP_MAJOR_MINOR}"

OCS_VERSION=$(
  oc get csv -n openshift-storage -o json 2>>"${ARTIFACT_DIR}/oc-read-errors.log" |
    jq -r '
      [ .items[] | select(.metadata.name | test("^(ocs-(client-)?|odf-)operator")) ] |
      first | .spec.version // empty
    ' | cut -d. -f1,2
) || true
if [[ -z "${OCS_VERSION}" ]]; then
    # ERROR: OCS_VERSION not set or CSV lookup failed; list openshift-storage CSVs after failure (namespace may be missing).
    oc get csv -n openshift-storage -o custom-columns=NAME:.metadata.name,VERSION:.spec.version,PHASE:.status.phase 2>&1 || true
    exit 1
fi

CLUSTER_NAME=$([[ -f "${SHARED_DIR}/CLUSTER_NAME" ]] && cat "${SHARED_DIR}/CLUSTER_NAME" || echo "cluster-name")
CLUSTER_DOMAIN="${CLUSTER_DOMAIN:-release-ci.cnv-qe.rhood.us}"
LOGS_FOLDER="${ARTIFACT_DIR}/ocs-tests"
LOGS_CONFIG="$(mktemp /tmp/ocs-tests-config.XXXXXX.yaml)"
CLUSTER_PATH="${ARTIFACT_DIR}/ocs-tests"

export BIN_FOLDER="${LOGS_FOLDER}/bin"

# Function to clean up folders
cleanup() {
    rm -f "${LOGS_CONFIG}"
    if [[ -n "${_cluster_ps:-}" ]]; then
        rm -f "${_cluster_ps}"
    fi
    if [[ -n "${_merged_ps:-}" ]]; then
        rm -f "${_merged_ps}"
    fi
    # Tear down local auth copy created for run-ci.
    [[ -d "${CLUSTER_PATH}/auth" ]] && rm -rf "${CLUSTER_PATH}/auth"
}

_propagate_junit() {
    local shared_junit="${SHARED_DIR}/junit"
    mkdir -p "${shared_junit}"
    # ocs-tests writes JUnit into ${ARTIFACT_DIR}/ocs-tests/
    local ocs_dir="${ARTIFACT_DIR}/ocs-tests"
    if compgen -G "${ocs_dir}"/junit*.xml > /dev/null 2>&1; then
        cp -v "${ocs_dir}"/junit*.xml "${shared_junit}/"
    fi
}

_restore_acm_subscription() {
    # Restores the ACM openshift-plus Subscription removed for the OCS run.
    # Runs first in the EXIT trap: a failure in the later, fallible cleanup
    # and JUnit propagation steps must not skip the restore. A failed
    # restore is reported, never silent (CodeRabbit 4831934851 follow-up).
    if [[ -f /tmp/acm-policy-subscription-backup.yaml ]]; then
        if ! oc apply -f /tmp/acm-policy-subscription-backup.yaml 2>/dev/null; then
            echo "WARNING: failed to restore the ACM openshift-plus subscription from its backup" >&2
        fi
    fi
}

# Initialize before the trap registration: shellcheck does not register
# assignments made inside trap bodies (SC2154), and the EXIT traps below
# assign _jrc from $? at trap time.
_jrc=0

if [ "${MAP_TESTS}" = "true" ]; then
    # Avoid conflicts with the older versioned yq from the image:
    # Write /tmp/bin/yq as a tiny script (#!/bin/sh; exit 1), so yq --version fails and ExitTrap EnsureReqs downloads latest yq (replacing the stub).
    eval "$(
        curl -fsSL https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/refs/heads/main/libs/bash/ci-operator/interop/common/ExitTrap--PostProcessPrep.sh
    )"
    trap '
        _jrc=$?
        set +e
        _restore_acm_subscription
        _opp_cleanup "${_jrc}"
        cleanup
        _propagate_junit
        mkdir -p /tmp/bin
        printf "%s\n" "#!/bin/sh" "exit 1" > /tmp/bin/yq && chmod +x /tmp/bin/yq
        PATH="/tmp/bin:${PATH}"
        LP_IO__ET_PPP__NEW_TS_NAME="${LP_QE__CR__TS_NAME__PFX__ODF:+${LP_QE__CR__TS_NAME__PFX__ODF}--}%s" \
            ExitTrap--PostProcessPrep junit--odf__interop-tests__ocs-tests__interop-tests-ocs-tests.xml
        exit "${_jrc}"
    ' EXIT
else
    trap '_jrc=$?; set +e; _restore_acm_subscription; _opp_cleanup "${_jrc}"; cleanup; _propagate_junit; exit "${_jrc}"' EXIT
fi

#
# Remove the ACM Subscription to allow OCS interop tests full control of operators
#
OUTPUT=$(oc get subscription.apps.open-cluster-management.io -n policies openshift-plus-sub 2>/dev/null || true)
if [[ "$OUTPUT" != "" ]]; then
	oc get subscription.apps.open-cluster-management.io -n policies openshift-plus-sub -o yaml > /tmp/acm-policy-subscription-backup.yaml
	oc delete subscription.apps.open-cluster-management.io -n policies openshift-plus-sub
fi

# Overwrite OCS Test data folder
export OCSCI_DATA_DIR="${ARTIFACT_DIR}"

mkdir -p "${LOGS_FOLDER}"
mkdir -p "${CLUSTER_PATH}/auth"
mkdir -p "${CLUSTER_PATH}/data"
mkdir -p "${BIN_FOLDER}"

export PATH="${BIN_FOLDER}:${PATH}"

if [ -s "${KUBECONFIG}" ]; then
    oc whoami
    cp -v "${KUBECONFIG}"              "${CLUSTER_PATH}/auth/kubeconfig"
    cp -v "${KUBEADMIN_PASSWORD_FILE}" "${CLUSTER_PATH}/auth/kubeadmin-password"
else #login for ROSA & Hypershift platforms
    (set +x; eval "$(cat "${SHARED_DIR}/api.login")")
fi

# --- Merge ODF Quay pull credentials into the cluster pull secret ---
ODF_QUAY_CREDENTIALS_FILE="/tmp/secrets/odf-quay-credentials/rhceph-dev"
if [[ -f "${ODF_QUAY_CREDENTIALS_FILE}" ]]; then
    echo ">>> Merging ODF Quay pull credentials into cluster pull secret"
    _cluster_ps=$(mktemp)
    _merged_ps=$(mktemp)
    oc get secret/pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > "${_cluster_ps}"
    jq -s '.[0] * .[1]' "${_cluster_ps}" "${ODF_QUAY_CREDENTIALS_FILE}" > "${_merged_ps}"
    oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson="${_merged_ps}"
    rm -f "${_cluster_ps}" "${_merged_ps}"
    echo ">>> quay.io/rhceph-dev credentials merged — ocs-must-gather will authenticate"
else
    echo ">>> WARNING: ODF Quay credentials not found at ${ODF_QUAY_CREDENTIALS_FILE}"
    echo ">>> ocs-must-gather may fail with 'unauthorized' errors"
fi

# Create ocs-tests config overwrite file
cat > "${LOGS_CONFIG}" << __EOF__
---
RUN:
  bin_dir: "${BIN_FOLDER}"
  log_dir: "${LOGS_FOLDER}"
REPORTING:
  default_ocs_must_gather_image: "registry.redhat.io/odf4/ocs-must-gather-rhel9"
  default_ocs_must_gather_latest_tag: "v${ODF_VERSION_MAJOR_MINOR}"
DEPLOYMENT:
  skip_download_client: True
__EOF__

# Append ENV_DATA in ocs-tests config file for vsphere platform
if [[ -f "${SHARED_DIR}/vsphere_context.sh" ]]; then
    declare vsphere_datacenter
    declare vsphere_datastore
    declare vsphere_cluster
    # Tracing is disabled while govc.sh is sourced, otherwise xtrace expands
    # GOVC_PASSWORD into the publicly readable build log.
    set +x
    source "${SHARED_DIR}/vsphere_context.sh"
    source "${SHARED_DIR}/govc.sh"

    cat >> "${LOGS_CONFIG}" << __APPENDED_ENV_DATA__
ENV_DATA:
  platform: "vsphere"
  vsphere_user: "${GOVC_USERNAME}"
  vsphere_password: "${GOVC_PASSWORD}"
  vsphere_datacenter: "${vsphere_datacenter}"
  vsphere_cluster: "${vsphere_cluster}"
  vsphere_datastore: "${vsphere_datastore}"
__APPENDED_ENV_DATA__
    set -x
fi

EXTRA_ARGS=""
if [[ "${DISABLE_ENVIRONMENT_CHECKER}" == "true" ]]; then
    EXTRA_ARGS="--disable-environment-checker"
fi

START_TIME=$(date "+%s")

run-ci --color=yes -o cache_dir=/tmp tests/ -m 'acceptance and not ui' -k "${OCS_TEST_FILTER}" \
  --ocsci-conf "${LOGS_CONFIG}" \
  --collect-logs \
  --ocs-version  "${OCS_VERSION}"                    \
  --ocp-version  "${OCP_VERSION}"                    \
  --cluster-path "${CLUSTER_PATH}"                   \
  --cluster-name "${CLUSTER_NAME}"                   \
  --html         "${CLUSTER_PATH}/test-results.html" \
  --junit-xml    "${CLUSTER_PATH}/junit.xml"         \
  ${EXTRA_ARGS} \
  || /bin/true

# Rewrite JUnit classname to step name (INTEROP-9729): preserve name and suite
python3 <<'PYEOF' 2>/dev/null || true
import os, pathlib, xml.etree.ElementTree as ET
artifact_dir = os.environ.get("ARTIFACT_DIR", "/tmp/artifacts")
candidates = []
candidates.extend(pathlib.Path(f"{artifact_dir}/ocs-tests").glob("junit*.xml"))
candidates.extend(pathlib.Path(f"{artifact_dir}/ocs-tests").glob("junit-*.xml"))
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
            tc.set("classname", "interop-tests-ocs-tests")
            changed += 1
        if changed:
            tree.write(str(jf), encoding="utf-8", xml_declaration=True)
    except Exception:
        continue
PYEOF

FINISH_TIME=$(date "+%s")
DIFF_TIME=$((FINISH_TIME-START_TIME))

if [[ ${DIFF_TIME} -le 1800 ]]; then
    # ERROR: tests finished too quickly (DIFF_TIME sec <= 1800)
    exit 1
fi

#
# Restore the ACM subscription
#
if [[ -f /tmp/acm-policy-subscription-backup.yaml ]]; then
	oc apply -f /tmp/acm-policy-subscription-backup.yaml
fi

true
