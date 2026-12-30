#!/bin/bash
# Thin launcher: sanitized public artifacts are produced on the host by
# ci/lib/junit.py (status only); the Datahub upload is best effort via
# ci/steps/gather/datahub.py (internal-only). The internal URL is never written to public
# output; only sanitized JUnit and status files are published.
set -euo pipefail
status=0
work=
[[ -s "${SHARED_DIR}/qe-workspace" ]] && work=$(cat "${SHARED_DIR}/qe-workspace")
if [[ -n "$work" ]]; then
    source "${SHARED_DIR}/qe-ssh.sh"
    ci_dir=$(qe_ci_dir)
    qe_ssh "[[ -d '$ci_dir/ci' ]]" || { echo 'ci tools checkout missing on the host; setup must run first' >&2; exit 1; }

    # A failed stop means a phase may still be writing logs; publish stays fail-closed.
    if ! qe_ssh "python3 '$ci_dir/ci/lib/stop_run.py' '$work'"; then
        status=1
    else
        publish_rc=0
        if ! qe_ssh "python3 '$ci_dir/ci/lib/junit.py' publish '$work'"; then
            publish_rc=1
        fi
        mkdir -p "${ARTIFACT_DIR}"
        partial="${ARTIFACT_DIR}/.partial"
        rm -rf "$partial"
        mkdir -p "$partial"
        if (( publish_rc == 0 )) && qe_ssh "tar -C '$work/public' -cf - ." | tar -C "$partial" -xf -; then
            find "$partial" -mindepth 1 -maxdepth 1 -exec mv -t "${ARTIFACT_DIR}" {} +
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
            if [[ -s "$credential" ]]; then
                qe_ssh "umask 077; cat > '$work/secrets/$name'" < "$credential" || \
                    echo "gather: could not transfer $name; continuing without it" >&2
            fi
        done
        datahub_status=0
        printf -v datahub_cmd 'JOB_NAME=%q BUILD_NUMBER=%q python3 %q %q' \
            "${JOB_NAME:-local}" "${BUILD_ID:-0}" "$ci_dir/ci/steps/gather/datahub.py" "$work"
        qe_ssh "$datahub_cmd" || datahub_status=$?
        if qe_ssh "[[ -f '$work/datahub-status.txt' ]]"; then
            qe_ssh "cat '$work/datahub-status.txt'" > "${ARTIFACT_DIR}/datahub-status.txt" || status=1
        elif (( datahub_status != 0 )); then
            printf '%s\n' 'Datahub upload did not complete; detailed output remains on the leased host.' \
                > "${ARTIFACT_DIR}/datahub-status.txt"
        fi
    fi
fi
exit "$status"
