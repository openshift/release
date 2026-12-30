#!/bin/bash
# Thin launcher: sanitized public artifacts are produced on the host by
# ci/junit.py (status only); the Datahub upload is best effort via
# ci/gather/datahub.py (internal-only). The internal URL is never written to public
# output; only sanitized JUnit and status files are published.
set -euo pipefail
status=0
work=
[[ -s "${SHARED_DIR}/qe-workspace" ]] && work=$(cat "${SHARED_DIR}/qe-workspace")
if [[ -n "$work" ]]; then
    source "${SHARED_DIR}/qe-ssh.sh"
    qe_check_pin
    qe_ssh "touch '$work/stop' && flock -w 60 '$work/workload.lock' true"

    publish_rc=0
    if ! qe_ssh "python3 '$ci_dir/ci/junit.py' publish '$work'"; then
        publish_rc=1
    fi
    mkdir -p "${ARTIFACT_DIR}"
    partial="${ARTIFACT_DIR}/.partial"
    rm -rf "$partial"
    mkdir -p "$partial"
    if (( publish_rc == 0 )) && qe_ssh "tar -C '$work/public' -cf - ." | tar -C "$partial" -xf -; then
        for report in "$partial"/junit_*.xml "$partial"/results-status.txt; do
            [[ -f "$report" && ! -L "$report" ]] || continue
            mv -- "$report" "${ARTIFACT_DIR}/"
        done
        rm -rf "$partial"
    else
        rm -rf "$partial"
        printf '%s\n' 'Test results could not be sanitized; see the internal host artifacts.' \
            > "${ARTIFACT_DIR}/results-status.txt"
        status=1
    fi
    # Datahub is best effort; upload only the private per-run snapshot.
    for name in datahub-s3-access-key datahub-s3-secret-key; do
        credential="/var/run/assisted-qe-vault/$name/$name"
        qe_put_secret "$name" "$credential" ||
            echo "Gather could not stage a Datahub credential" >&2
    done
    datahub_status=0
    printf -v datahub_cmd 'umask 077; JOB_NAME=%q BUILD_NUMBER=%q python3 %q %q' \
        "${JOB_NAME:-local}" "${BUILD_ID:-0}" "$ci_dir/ci/gather/datahub.py" "$work"
    qe_ssh "$datahub_cmd" || datahub_status=$?
    if qe_ssh "[[ -f '$work/datahub-status.txt' ]]"; then
        qe_ssh "cat '$work/datahub-status.txt'" > "${ARTIFACT_DIR}/datahub-status.txt" || status=1
    elif (( datahub_status != 0 )); then
        printf '%s\n' 'Datahub upload did not complete; detailed output remains on the leased host.' \
            > "${ARTIFACT_DIR}/datahub-status.txt"
    fi
fi

exit "$status"
