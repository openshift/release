#!/bin/bash
set -xeuo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/ci-functions.sh"
ci_script_prologue
trap_subprocesses_on_term

PMLOGS_DIR=/var/log/pcp/pmlogger

# Used with the 'reduced' host PCP profile: package the logs on the host and transfer a single compressed
# archive, which is verified and unpacked into the same layout as the plain copy below, because
# downstream PCP tooling looks for <hostname>/Latest in this step's artifacts. A host without PCP
# logs is not an error, but failing to package, transfer or verify existing logs is.
LOCAL_TMP=""
REMOTE_TMP=""
readonly REMOTE_TMP_RE='^/tmp/pmlogs\.[A-Za-z0-9]{8}$'

fail() {
    echo "ERROR: $*"
    exit 1
}

cleanup_compressed() {
    if [ -n "${LOCAL_TMP}" ] ; then
        chmod -R u+w "${LOCAL_TMP}" || true
        rm -rf "${LOCAL_TMP}" || echo "WARNING: Failed to remove '${LOCAL_TMP}'"
    fi
    if [[ "${REMOTE_TMP}" =~ ${REMOTE_TMP_RE} ]] && ! ssh "${IP_ADDRESS}" "rm -rf '${REMOTE_TMP}'" ; then
        echo "WARNING: Failed to remove '${REMOTE_TMP}' on '${IP_ADDRESS}'"
    fi
}

collect_pmlogs_compressed() {
    local rc=0
    ssh "${IP_ADDRESS}" "[ -d '${PMLOGS_DIR}' ]" || rc=$?
    if [ "${rc}" -eq 1 ] ; then
        echo "No PCP logs to collect: the '${PMLOGS_DIR}' directory does not exist on '${IP_ADDRESS}'"
        return 0
    elif [ "${rc}" -ne 0 ] ; then
        fail "Cannot check for '${PMLOGS_DIR}' on '${IP_ADDRESS}' (ssh exit code ${rc}), the host may be unreachable"
    fi

    trap cleanup_compressed EXIT

    # Stop logging so that the archive volumes are complete and do not change while being packaged
    if ! ssh "${IP_ADDRESS}" "sudo systemctl stop pmlogger" ; then
        echo "WARNING: Failed to stop pmlogger on '${IP_ADDRESS}', its archive may change while being packaged"
    fi

    local remote_tmp
    remote_tmp="$(ssh "${IP_ADDRESS}" "mktemp -d /tmp/pmlogs.XXXXXXXX")" || \
        fail "Failed to create a temporary directory on '${IP_ADDRESS}'"
    [[ "${remote_tmp}" =~ ${REMOTE_TMP_RE} ]] || \
        fail "Unexpected temporary directory '${remote_tmp}' created on '${IP_ADDRESS}'"
    REMOTE_TMP="${remote_tmp}"
    local -r remote_archive="${REMOTE_TMP}/pmlogs.tar.gz"

    # Archive the same top-level entries as 'scp -r ${PMLOGS_DIR}/*' would copy, as the host user.
    # Symbolic links are archived as such, and rejected below. Files changing while being archived
    # (tar exit status 1, only if pmlogger could not be stopped) are accepted with a warning, as the
    # plain copy of a live directory would accept them.
    local remote_info
    if ! remote_info="$(ssh "${IP_ADDRESS}" bash -s -- "${PMLOGS_DIR}" "${remote_archive}" <<'EOF'
set -euo pipefail
cd "$1"
shopt -s nullglob
entries=(*)
if [ "${#entries[@]}" -eq 0 ] ; then
    echo "ERROR: The '$1' directory is empty" >&2
    exit 1
fi
echo "raw_bytes=$(du -scb -- "${entries[@]}" | tail -1 | cut -f1)"
rc=0
tar --create --gzip --file "$2" -- "${entries[@]}" || rc=$?
if [ "${rc}" -eq 1 ] ; then
    echo "WARNING: Some files changed while being archived" >&2
elif [ "${rc}" -ne 0 ] ; then
    exit "${rc}"
fi
echo "archive_bytes=$(stat -c %s "$2")"
echo "archive_sha256=$(sha256sum "$2" | cut -d' ' -f1)"
EOF
)" ; then
        fail "Failed to package '${PMLOGS_DIR}' into '${remote_archive}' on '${IP_ADDRESS}', see the errors above"
    fi
    local raw_bytes remote_bytes remote_sha256
    raw_bytes="$(sed -n 's/^raw_bytes=//p' <<< "${remote_info}")"
    remote_bytes="$(sed -n 's/^archive_bytes=//p' <<< "${remote_info}")"
    remote_sha256="$(sed -n 's/^archive_sha256=//p' <<< "${remote_info}")"
    if [ -z "${raw_bytes}" ] || [ -z "${remote_bytes}" ] || [ -z "${remote_sha256}" ] ; then
        fail "Unexpected output while packaging the logs on '${IP_ADDRESS}': ${remote_info}"
    fi

    LOCAL_TMP="$(mktemp -d)"
    local -r archive="${LOCAL_TMP}/pmlogs.tar.gz"
    local -r members="${LOCAL_TMP}/members.txt"
    local -r stage_dir="${LOCAL_TMP}/stage"

    scp "${IP_ADDRESS}:${remote_archive}" "${archive}" || \
        fail "Failed to copy '${remote_archive}' (${remote_bytes} bytes) from '${IP_ADDRESS}'"
    local local_bytes local_sha256
    local_bytes="$(stat -c %s "${archive}")"
    local_sha256="$(sha256sum "${archive}" | cut -d' ' -f1)"
    if [ "${local_bytes}" != "${remote_bytes}" ] || [ "${local_sha256}" != "${remote_sha256}" ] ; then
        fail "The transferred archive does not match the original: ${remote_bytes} bytes with sha256" \
            "${remote_sha256} on '${IP_ADDRESS}', ${local_bytes} bytes with sha256 ${local_sha256} here"
    fi
    gzip -t "${archive}" || fail "The transferred archive is not a valid gzip file"

    # Only regular files and directories with relative names are expected
    tar --list --verbose --gzip --file "${archive}" > "${members}" || fail "Failed to list the archive members"
    local unexpected
    unexpected="$(awk 'substr($1, 1, 1) != "-" && substr($1, 1, 1) != "d"' "${members}")"
    [ -z "${unexpected}" ] || \
        fail "The collected logs contain entries other than regular files and directories:" $'\n' "${unexpected}"
    unexpected="$(tar --list --gzip --file "${archive}" | grep -E '^/|(^|/)\.\.(/|$)' || true)"
    [ -z "${unexpected}" ] || fail "The archive contains unsafe member names:" $'\n' "${unexpected}"

    # Unpack without restoring the archived owners or special permission bits
    mkdir "${stage_dir}"
    tar --extract --gzip --file "${archive}" --directory "${stage_dir}" --no-same-owner --no-same-permissions || \
        fail "Failed to unpack the transferred archive"
    rm -f "${archive}"
    local archived_files staged_files
    archived_files="$(grep -c '^-' "${members}" || true)"
    staged_files="$(find "${stage_dir}" -type f | wc -l)"
    [ "${staged_files}" -eq "${archived_files}" ] || \
        fail "Unpacked ${staged_files} files while the archive lists ${archived_files}"

    # Every <hostname>/Latest folio must come with a complete PCP archive
    local latest_dirs dir meta base complete
    mapfile -t latest_dirs < <(find "${stage_dir}" -mindepth 2 -maxdepth 2 -type f -name Latest -printf '%h\n' | sort)
    [ "${#latest_dirs[@]}" -gt 0 ] || fail "No PCP archive folio (<hostname>/Latest) found in the collected logs"
    for dir in "${latest_dirs[@]}" ; do
        complete=false
        for meta in "${dir}"/*.meta "${dir}"/*.meta.xz ; do
            [ -s "${meta}" ] || continue
            base="${meta%.xz}"
            base="${base%.meta}"
            if { [ -s "${base}.index" ] || [ -s "${base}.index.xz" ] ; } && \
               { [ -s "${base}.0" ] || [ -s "${base}.0.xz" ] ; } ; then
                complete=true
                break
            fi
        done
        "${complete}" || \
            fail "No complete PCP archive (.meta, .index and .0 files) next to '${dir#"${stage_dir}/"}/Latest'"
    done

    # Publish the verified logs without overwriting anything, removing a partial copy on failure
    local entry name
    local placed=()
    for entry in "${stage_dir}"/* ; do
        name="$(basename "${entry}")"
        if [ -e "${ARTIFACT_DIR}/${name}" ] || [ -L "${ARTIFACT_DIR}/${name}" ] ; then
            fail "'${name}' already exists in '${ARTIFACT_DIR}'"
        fi
    done
    for entry in "${stage_dir}"/* ; do
        name="$(basename "${entry}")"
        placed+=("${ARTIFACT_DIR}/${name}")
        if ! cp -R -- "${entry}" "${ARTIFACT_DIR}/" || ! diff -r -q "${entry}" "${ARTIFACT_DIR}/${name}" ; then
            rm -rf -- "${placed[@]}"
            fail "Failed to copy the collected logs into '${ARTIFACT_DIR}', removed the partial copy"
        fi
    done

    echo "Collected ${raw_bytes} bytes of PCP logs from '${IP_ADDRESS}' as a ${remote_bytes}-byte compressed archive"
}

case "${MICROSHIFT_HOST_PCP_PROFILE}" in
default)
    ;;
reduced)
    collect_pmlogs_compressed
    exit 0
    ;;
*)
    fail "Unsupported MICROSHIFT_HOST_PCP_PROFILE '${MICROSHIFT_HOST_PCP_PROFILE}', expected 'default' or 'reduced'"
    ;;
esac

if ssh "${IP_ADDRESS}" "[ -d \"${PMLOGS_DIR}\" ]" ; then
    scp -r "${IP_ADDRESS}:${PMLOGS_DIR}/*" "${ARTIFACT_DIR}/"
else
    echo "ERROR: The '${PMLOGS_DIR}' directory does not exist on '${IP_ADDRESS}', skipping copy"
fi
