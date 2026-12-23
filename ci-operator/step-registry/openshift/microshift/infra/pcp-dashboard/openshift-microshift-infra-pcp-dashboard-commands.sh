#!/bin/bash
set -xeuo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/ci-functions.sh"
trap_subprocesses_on_term

EDGE_TOOLING_DIR="${EDGE_TOOLING_DIR:-/opt/app-root/src/edge-tooling}"
PCP_SCRIPTS="${EDGE_TOOLING_DIR}/plugins/microshift-ci/scripts/pcp-graphs"
STEP_NAME="openshift-microshift-infra-pcp-dashboard"
GCSWEB_BASE="https://gcs.ci.openshift.org/gcs/test-platform-results-public"
DASHBOARD="${ARTIFACT_DIR}/pcp-dashboard.html"

if [ "${JOB_TYPE}" == "presubmit" ]; then
    GCS_JOB_PATH="pr-logs/pull/${REPO_OWNER}_${REPO_NAME}/${PULL_NUMBER}/${JOB_NAME}/${BUILD_ID}"
else
    GCS_JOB_PATH="logs/${JOB_NAME}/${BUILD_ID}"
fi
GCS_BASE="gs://test-platform-results-public/${GCS_JOB_PATH}"

# The PCP archives are read from the artifacts that earlier steps of this job
# uploaded to GCS, so the CI host is not accessed:
# - openshift-microshift-infra-pmlogs: the host pmlogger directory, with one
#   <hostname>/ subdirectory holding the Latest folio and the archive files.
# - openshift-microshift-e2e-metal-tests: scenario-info/<scenario>/junit.xml
#   and the VM archives scenario-info/<scenario>/vms/<vm>/pcp/pcp-archives.tar
#   or pcp-archives.tar.gz.
# LOCAL_ARTIFACTS is laid out as the scenario-info directory read by
# generate-dashboard.sh --local: <scenario>/junit.xml,
# <scenario>/vms/<vm>/pcp/pcp-archives.tar and pmlogs/<hostname>/Latest.
PMLOGS_DIR="openshift-microshift-infra-pmlogs/artifacts/"
SCENARIO_DIR="openshift-microshift-e2e-metal-tests/artifacts/scenario-info/"
LOCAL_ARTIFACTS=$(mktemp -d)

HOST_COUNT=0
HOST_STATUS=""
VM_COUNT=0
VM_STATUS=""
# Set by split_object_url: the <test> directory under ${GCS_BASE}/artifacts
# that the inputs came from, and the path of the object below its producer
# directory
TEST_DIR=""
REL_PATH=""
# Set by prepare_vm_archive: why a VM archive is skipped
VM_REASON=""

# List the objects matching a GCS wildcard URL. Returns 1 when nothing
# matches and 2 when the listing fails. gsutil errors are kept in the log.
gcs_ls() {
    local -r url="$1"
    local err rc=0
    err=$(mktemp)
    gsutil ls "${url}" 2>"${err}" || rc=$?
    cat "${err}" >&2
    if [ "${rc}" -ne 0 ]; then
        if grep -q "matched no objects" "${err}"; then
            rc=1
        else
            rc=2
        fi
    fi
    rm -f "${err}"
    return "${rc}"
}

# Set REL_PATH to the path of a listed object below
# ${GCS_BASE}/artifacts/<test>/<dir>, and TEST_DIR to <test>. Fails unless
# REL_PATH matches the producer layout given as a regular expression and has
# no '.' or '..' components, so that the copy keeps that layout below
# LOCAL_ARTIFACTS.
split_object_url() {
    local -r url="$1" dir="$2" layout="$3"
    local -r rel="${url#"${GCS_BASE}/artifacts/"}"
    local -r test_dir="${rel%%/*}"
    REL_PATH="${rel#"${test_dir}/${dir}"}"
    if [ "${rel}" == "${url}" ] || [ "${REL_PATH}" == "${rel}" ] || ! [[ "${REL_PATH}" =~ ${layout} ]]; then
        echo "WARNING: skipping unexpected object ${url}" >&2
        return 1
    fi
    case "/${REL_PATH}/" in
        */./*|*/../*)
            echo "WARNING: skipping unexpected object ${url}" >&2
            return 1
            ;;
    esac
    TEST_DIR="${test_dir}"
}

# Print the arguments separated by ", "
join_list() {
    local -r first="$1"
    shift
    printf '%s' "${first}" "${@/#/, }"
}

# Download a GCS object. The destination only appears once it is complete.
fetch_object() {
    local -r url="$1" dest="$2"
    mkdir -p "$(dirname "${dest}")"
    if gsutil -q cp "${url}" "${dest}.part" && mv "${dest}.part" "${dest}"; then
        return 0
    fi
    rm -f "${dest}.part"
    echo "WARNING: failed to download ${url}" >&2
    return 1
}

collect_host_archives() {
    local urls url host rc=0
    local -A hosts=() failed=()
    local -a skipped=() sorted_hosts=()

    urls=$(gcs_ls "${GCS_BASE}/artifacts/*/${PMLOGS_DIR}*/*") || rc=$?
    case "${rc}" in
        0) ;;
        1) HOST_STATUS="none published by openshift-microshift-infra-pmlogs"; return 0 ;;
        *) HOST_STATUS="listing the openshift-microshift-infra-pmlogs artifacts failed"; return 0 ;;
    esac

    while IFS= read -r url; do
        [ -n "${url}" ] || continue
        split_object_url "${url}" "${PMLOGS_DIR}" '^[^/]+/[^/]+$' || continue
        host="${REL_PATH%%/*}"
        hosts["${host}"]=1
        # Only the PCP archive files are needed: the Latest folio, the index,
        # the metadata and the data volumes, which may be xz-compressed
        [[ "${REL_PATH##*/}" =~ ^(Latest|.+\.(index|meta|[0-9]+)(\.xz)?)$ ]] || continue
        fetch_object "${url}" "${LOCAL_ARTIFACTS}/pmlogs/${REL_PATH}" || failed["${host}"]=1
    done <<< "${urls}"

    # Only complete host archives are rendered
    if [ "${#hosts[@]}" -gt 0 ]; then
        mapfile -t sorted_hosts < <(printf '%s\n' "${!hosts[@]}" | sort)
    fi
    for host in "${sorted_hosts[@]}"; do
        if [ -n "${failed[${host}]:-}" ]; then
            skipped+=("${host} (download failed)")
        elif [ ! -f "${LOCAL_ARTIFACTS}/pmlogs/${host}/Latest" ]; then
            skipped+=("${host} (no Latest folio)")
        else
            HOST_COUNT=$((HOST_COUNT + 1))
            continue
        fi
        rm -rf "${LOCAL_ARTIFACTS:?}/pmlogs/${host}"
    done

    HOST_STATUS="${HOST_COUNT} archive(s) prepared"
    if [ "${#skipped[@]}" -gt 0 ]; then
        HOST_STATUS+=", skipped $(join_list "${skipped[@]}")"
    fi
}

# Provide <vm_dir>/pcp-archives.tar, the only VM archive form that
# generate-dashboard.sh reads, which skips a VM whose tar cannot be extracted.
# An uncompressed pcp-archives.tar is used as it is, unless it is not a valid
# tar and a pcp-archives.tar.gz can be used instead. The gzip-compressed
# archive is decompressed once to a temporary file, which is installed only
# after gzip completed successfully. On failure, VM_REASON says why the VM is
# skipped.
prepare_vm_archive() {
    local -r vm_dir="$1" tar_url="$2" gz_url="$3"
    local -r dest="${LOCAL_ARTIFACTS}/${vm_dir}/pcp-archives.tar"

    if [ -n "${tar_url}" ]; then
        if [ -z "${gz_url}" ]; then
            fetch_object "${tar_url}" "${dest}" && return 0
            VM_REASON="pcp-archives.tar download failed"
            return 1
        fi
        if fetch_object "${tar_url}" "${dest}" && tar -tf "${dest}" >/dev/null; then
            echo "${vm_dir}: both archive forms found, using pcp-archives.tar"
            return 0
        fi
        rm -f "${dest}"
        echo "${vm_dir}: pcp-archives.tar is unusable, using pcp-archives.tar.gz"
    fi

    if ! fetch_object "${gz_url}" "${dest}.gz"; then
        VM_REASON="pcp-archives.tar.gz download failed"
        return 1
    fi
    if gzip -dc "${dest}.gz" > "${dest}.part" && mv "${dest}.part" "${dest}"; then
        rm -f "${dest}.gz"
        return 0
    fi
    rm -f "${dest}.gz" "${dest}.part"
    VM_REASON="pcp-archives.tar.gz could not be decompressed"
    return 1
}

collect_scenario_archives() {
    local urls url vm_dir rc=0
    local -A tar_urls=() gz_urls=() vm_dirs=()
    local -a skipped=() sorted_vm_dirs=()

    # Scenario results for the dashboard. Without junit.xml the status of the
    # scenario is shown as unknown.
    urls=$(gcs_ls "${GCS_BASE}/artifacts/*/${SCENARIO_DIR}*/junit.xml") || rc=$?
    if [ "${rc}" -eq 0 ]; then
        while IFS= read -r url; do
            [ -n "${url}" ] || continue
            split_object_url "${url}" "${SCENARIO_DIR}" '^[^/]+/junit\.xml$' || continue
            fetch_object "${url}" "${LOCAL_ARTIFACTS}/${REL_PATH}" || true
        done <<< "${urls}"
    fi

    rc=0
    urls=$(gcs_ls "${GCS_BASE}/artifacts/*/${SCENARIO_DIR}*/vms/*/pcp/pcp-archives.tar*") || rc=$?
    case "${rc}" in
        0) ;;
        1) VM_STATUS="none published by openshift-microshift-e2e-metal-tests"; return 0 ;;
        *) VM_STATUS="listing the openshift-microshift-e2e-metal-tests artifacts failed"; return 0 ;;
    esac

    while IFS= read -r url; do
        [ -n "${url}" ] || continue
        split_object_url "${url}" "${SCENARIO_DIR}" \
            '^[^/]+/vms/[^/]+/pcp/pcp-archives\.tar(\.gz)?$' || continue
        vm_dir="${REL_PATH%/*}"
        if [ "${REL_PATH##*/}" == "pcp-archives.tar" ]; then
            tar_urls["${vm_dir}"]="${url}"
        else
            gz_urls["${vm_dir}"]="${url}"
        fi
        vm_dirs["${vm_dir}"]=1
    done <<< "${urls}"

    if [ "${#vm_dirs[@]}" -eq 0 ]; then
        VM_STATUS="none published by openshift-microshift-e2e-metal-tests"
        return 0
    fi

    mapfile -t sorted_vm_dirs < <(printf '%s\n' "${!vm_dirs[@]}" | sort)
    for vm_dir in "${sorted_vm_dirs[@]}"; do
        VM_REASON=""
        if prepare_vm_archive "${vm_dir}" "${tar_urls[${vm_dir}]:-}" "${gz_urls[${vm_dir}]:-}"; then
            VM_COUNT=$((VM_COUNT + 1))
        else
            rm -rf "${LOCAL_ARTIFACTS:?}/${vm_dir}"
            skipped+=("${vm_dir} (${VM_REASON})")
        fi
    done

    VM_STATUS="${VM_COUNT} of ${#vm_dirs[@]} archive(s) prepared"
    if [ "${#skipped[@]}" -gt 0 ]; then
        VM_STATUS+=", skipped $(join_list "${skipped[@]}")"
    fi
}

collect_host_archives
collect_scenario_archives
INPUTS="host: ${HOST_STATUS}; VMs: ${VM_STATUS}"

if [ "${HOST_COUNT}" -eq 0 ] && [ "${VM_COUNT}" -eq 0 ]; then
    echo "PCP dashboard not generated: no PCP archives to render (${INPUTS})"
    exit 0
fi

# Generate the interactive PCP dashboard (stored as a regular artifact)
echo "Generating PCP dashboard..."
rc=0
bash "${PCP_SCRIPTS}/generate-dashboard.sh" \
    --local "${LOCAL_ARTIFACTS}" \
    --output "${DASHBOARD}" || rc=$?

if [ "${rc}" -ne 0 ]; then
    rm -f "${DASHBOARD}"
    echo "PCP dashboard not generated: generate-dashboard.sh exited with status ${rc} (${INPUTS})"
    exit "${rc}"
fi
if [ ! -s "${DASHBOARD}" ]; then
    rm -f "${DASHBOARD}"
    echo "PCP dashboard not generated: generate-dashboard.sh produced no dashboard (${INPUTS})"
    exit 0
fi

# Build a gcsweb link to the interactive dashboard in the artifacts of this
# step. Spyglass does not execute JavaScript in custom-link HTML, so the toggle
# provides a link to the full interactive dashboard instead.
DASHBOARD_URL="${GCSWEB_BASE}/${GCS_JOB_PATH}/artifacts/${JOB_NAME_SAFE:-${TEST_DIR}}/${STEP_NAME}/artifacts/pcp-dashboard.html"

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

echo "PCP dashboard generated: ${DASHBOARD_URL} (${INPUTS})"
