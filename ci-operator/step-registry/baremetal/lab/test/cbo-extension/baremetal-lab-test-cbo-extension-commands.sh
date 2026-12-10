#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

export HOME=/tmp/home
mkdir -p "${HOME}"
mkdir -p "${ARTIFACT_DIR}/junit"

# Decompress and prepare the CBO test extension binary
echo "Preparing cluster-baremetal-operator test extension binary..."
BINARY=/tmp/cluster-baremetal-operator-tests-ext
gunzip -c /usr/bin/cluster-baremetal-operator-tests-ext.gz > "${BINARY}"
chmod +x "${BINARY}"

# Verify binary
${BINARY} info

echo "$(date +%s)" > "${SHARED_DIR}/TEST_TIME_TEST_START"
echo "Running CBO test suite: ${TEST_SUITE}"

# Serial/disruptive suites must not run concurrently. Parallel suites keep the
# binary default so this step can also execute conformance/parallel tests.
run_suite_args=()
if [[ "${TEST_SUITE}" != *parallel* ]]; then
    run_suite_args+=(-c 1)
fi

evidence_dir="${ARTIFACT_DIR}/firmware-evidence"
watch_pid=""
if [[ "${CBO_FIRMWARE_EVIDENCE:-}" == "true" ]]; then
    mkdir -p "${evidence_dir}"
    (
        while true; do
            printf '%s ' "$(date -Is)"
            oc get bmh -n openshift-machine-api -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.operationalStatus}{"\n"}{end}' || true
            sleep 10
        done
    ) > "${evidence_dir}/bmh-watch.txt" 2>&1 &
    watch_pid=$!
fi

ret_value=0
${BINARY} run-suite "${run_suite_args[@]}" --junit-path "${ARTIFACT_DIR}/junit.xml" "${TEST_SUITE}" || ret_value=$?

if [[ -n "${watch_pid}" ]]; then
    kill "${watch_pid}" || true
    wait "${watch_pid}" || true
fi

if [[ "${CBO_FIRMWARE_EVIDENCE:-}" == "true" ]]; then
    oc get bmh -n openshift-machine-api -o yaml > "${evidence_dir}/bmh.yaml" || true
    oc get hostfirmwarecomponents -n openshift-machine-api -o yaml > "${evidence_dir}/hfc.yaml" || true
    oc get hostupdatepolicy -n openshift-machine-api -o yaml > "${evidence_dir}/hup.yaml" || true
    oc get events -n openshift-machine-api --sort-by=.lastTimestamp > "${evidence_dir}/events.txt" || true
    oc logs -n openshift-machine-api deploy/metal3 --all-containers --since=6h > "${evidence_dir}/metal3-current.log" || true
    oc logs -n openshift-machine-api deploy/metal3 --all-containers --previous > "${evidence_dir}/metal3-previous.log" || true
fi

if [[ "${CBO_FAIL_ON_JUNIT:-}" == "true" && "${ret_value}" -eq 0 && -f "${ARTIFACT_DIR}/junit.xml" ]]; then
    if grep -q '<failure' "${ARTIFACT_DIR}/junit.xml" || grep -Eq 'failures="[1-9]' "${ARTIFACT_DIR}/junit.xml"; then
        echo "CBO junit contains failures"
        ret_value=1
    fi
fi

echo "$(date +%s)" > "${SHARED_DIR}/TEST_TIME_TEST_END"

if [ "${ret_value}" -eq 0 ]; then
    echo "CBO extension tests passed"
    exit 0
else
    echo "CBO extension tests failed with exit code ${ret_value}"
    exit "${ret_value}"
fi
