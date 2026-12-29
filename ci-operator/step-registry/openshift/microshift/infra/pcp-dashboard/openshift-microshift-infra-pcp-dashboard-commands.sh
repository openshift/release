#!/bin/bash
set -xeuo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/ci-functions.sh"
trap_subprocesses_on_term

EDGE_TOOLING_DIR="${EDGE_TOOLING_DIR:-/opt/app-root/src/edge-tooling}"
PCP_SCRIPTS="${EDGE_TOOLING_DIR}/plugins/microshift-ci/scripts/pcp-graphs"
LOCAL_ARTIFACTS=$(mktemp -d)

# Construct GCS path to the metal-tests step's scenario-info.
# The metal-tests step uploads scenario-info (including the VM PCP archives) to GCS,
# but these files are no longer on the hypervisor by the time this post step runs.
if [ "${JOB_TYPE}" == "presubmit" ]; then
    GCS_JOB_PATH="pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}/${JOB_NAME}/${BUILD_ID}"
elif [ "${JOB_TYPE}" == "batch" ]; then
    GCS_JOB_PATH="pr-logs/pull/batch/${JOB_NAME}/${BUILD_ID}"
else
    GCS_JOB_PATH="logs/${JOB_NAME}/${BUILD_ID}"
fi
GCS_BASE="gs://test-platform-results-public/${GCS_JOB_PATH}"

# The metal-tests artifacts may still be uploading when this step starts. Prow
# writes the step's finished.json after the upload attempt, whatever the test
# result, so wait up to 5 minutes for it to exist before listing the artifacts.
# Each check is time-limited and the wait is measured from the start of the step.
METAL_TESTS_FINISHED="${GCS_BASE}/artifacts/${JOB_NAME_SAFE}/openshift-microshift-e2e-metal-tests/finished.json"
until timeout -k 10 30 gsutil -q stat "${METAL_TESTS_FINISHED}"; do
    if [ "${SECONDS}" -ge 300 ]; then
        echo "WARNING: metal-tests artifact upload was not confirmed after ${SECONDS}s, the PCP dashboard may be missing guest archives"
        break
    fi
    sleep 10
done

# Find the scenario-info files in the artifacts of this test
SCENARIO_GCS="${GCS_BASE}/artifacts/${JOB_NAME_SAFE}/openshift-microshift-e2e-metal-tests/artifacts/scenario-info/"
SCENARIO_FILES=$(gsutil ls -r "${SCENARIO_GCS}" 2>/dev/null | grep -E '(pcp-archives\.tar(\.gz)?|junit\.xml)$' || true)

if [ -n "${SCENARIO_FILES}" ]; then
    echo "Downloading VM PCP archives from GCS..."
    while IFS= read -r gcs_file; do
        rel="${gcs_file#"${SCENARIO_GCS}"}"
        # Skip object names that would be copied outside LOCAL_ARTIFACTS
        [[ "/${rel}/" != */../* ]] || continue
        # generate-dashboard.sh reads VM archives only as pcp-archives.tar, so
        # pcp-archives.tar.gz is staged under that name (tar xf detects the
        # compression), unless a valid pcp-archives.tar of the same VM, which
        # is listed before it, is already staged.
        dest="${LOCAL_ARTIFACTS}/${rel%.gz}"
        if [[ "${rel}" == *.gz ]] && tar -tf "${dest}" &>/dev/null; then
            continue
        fi
        mkdir -p "$(dirname "${dest}")"
        # Stage a file only after its download completed and, for an archive,
        # only when tar can list it, so an archive tar cannot read is skipped
        if gsutil -q cp "${gcs_file}" "${dest}.download" &&
            { [[ "${rel}" == *junit.xml ]] || tar -tf "${dest}.download" &>/dev/null; }; then
            mv -f "${dest}.download" "${dest}"
        else
            rm -f "${dest}.download"
        fi
    done <<< "${SCENARIO_FILES}"
else
    echo "WARNING: could not find scenario junit.xml or VM PCP archives in GCS at ${SCENARIO_GCS}"
fi

# Copy hypervisor PCP logs published by the openshift-microshift-infra-pmlogs step.
# Each entry (a host directory or a file) is copied separately, so a failed copy
# only discards that entry.
PMLOGS_GCS="${GCS_BASE}/artifacts/${JOB_NAME_SAFE}/openshift-microshift-infra-pmlogs/artifacts"
PMLOGS_ENTRIES=$(gsutil ls "${PMLOGS_GCS}/" 2>/dev/null || true)

if [ -n "${PMLOGS_ENTRIES}" ]; then
    mkdir -p "${LOCAL_ARTIFACTS}/pmlogs"
    while IFS= read -r gcs_entry; do
        name=$(basename "${gcs_entry}")
        # Skip entry names that would be copied outside the pmlogs directory
        [[ -n "${name}" && "${name}" != . && "${name}" != .. ]] || continue
        if ! gsutil -q cp -r "${PMLOGS_GCS}/${name}" "${LOCAL_ARTIFACTS}/pmlogs/" ; then
            echo "WARNING: failed to copy hypervisor pmlogger data ${name}, skipping"
            rm -rf "${LOCAL_ARTIFACTS:?}/pmlogs/${name}"
        fi
    done <<< "${PMLOGS_ENTRIES}"
else
    echo "WARNING: could not find hypervisor pmlogger data in GCS at ${PMLOGS_GCS}"
fi

# Generate the interactive PCP dashboard (stored as a regular artifact)
echo "Generating PCP dashboard..."
bash "${PCP_SCRIPTS}/generate-dashboard.sh" \
    --local "${LOCAL_ARTIFACTS}" \
    --output "${ARTIFACT_DIR}/pcp-dashboard.html"

# generate-dashboard.sh exits 0 without writing the dashboard when it finds no
# PCP archives, so only link to a dashboard that was generated
if [ ! -s "${ARTIFACT_DIR}/pcp-dashboard.html" ]; then
    echo "PCP dashboard was not generated, skipping the Spyglass link"
    exit 0
fi

# Build a gcsweb link to the interactive dashboard.
# Spyglass does not execute JavaScript in custom-link HTML, so the toggle
# provides a link to the full interactive dashboard instead.
STEP_NAME="openshift-microshift-infra-pcp-dashboard"
GCSWEB_BASE="https://gcs.ci.openshift.org/gcs/test-platform-results-public"
DASHBOARD_URL="${GCSWEB_BASE}/${GCS_JOB_PATH}/artifacts/${JOB_NAME_SAFE}/${STEP_NAME}/artifacts/pcp-dashboard.html"

cat > "${ARTIFACT_DIR}/custom-link-pcp.html" <<LINKEOF
<html>
<head>
  <title>PCP Performance Dashboard</title>
  <style>
    body { background-color: #303030; color: #fff; font-family: "Roboto", "Helvetica", "Arial", sans-serif; padding: 16px; margin: 0; }
    a { color: #4fc3f7; font-size: 1.1em; }
    p { color: #bbb; margin-top: 8px; font-size: 0.9em; }
  </style>
</head>
<body>
  <a href="${DASHBOARD_URL}" target="_blank">Open Interactive PCP Performance Dashboard</a>
  <p>Interactive charts require JavaScript, which is not available in Spyglass view.</p>
</body>
</html>
LINKEOF
