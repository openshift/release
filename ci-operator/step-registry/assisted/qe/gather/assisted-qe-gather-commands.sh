#!/bin/bash
set -euo pipefail
# A failed stop means a remote phase may still be running or writing logs;
# publication is fail-closed in that case.
status=0
work=
[[ -s "${SHARED_DIR}/qe-workspace" ]] && work=$(cat "${SHARED_DIR}/qe-workspace")
if [[ -n "$work" ]]; then
    source "${SHARED_DIR}/qe-ssh.sh"
    qe_stop || status=1
    if (( status == 0 )); then
        # Sanitized public artifacts first: only explicitly generated,
        # successfully sanitized files may reach Prow.
        publish_rc=0
        qe_remote gather "$QE_GATHER_TIMEOUT" <<'REMOTE' || publish_rc=$?
[[ -f "$WORKSPACE/results.py" ]] || exit 3
"$QE_PYTHON" "$WORKSPACE/results.py" publish "$WORKSPACE"
REMOTE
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
        # Datahub is best effort and uploads only the private per-run snapshot.
        for name in datahub-s3-access-key datahub-s3-secret-key; do
            credential="/var/run/assisted-qe-vault/$name/$name"
            if [[ -s "$credential" ]]; then
                qe_ssh "umask 077; cat > '$work/secrets/$name'" < "$credential"
            fi
        done
        datahub_status=0
        qe_remote datahub "$QE_DATAHUB_UPLOAD_TIMEOUT" <<'REMOTE' || datahub_status=$?
set -euo pipefail
snapshot="$WORKSPACE/snapshot"
mkdir -p "$snapshot"
for directory in logs results; do
    [[ ! -d "$WORKSPACE/$directory" ]] || { mkdir -p "$snapshot/$directory"; cp -a "$WORKSPACE/$directory/." "$snapshot/$directory/"; }
done
infra="$WORKSPACE/assisted-test-infra/assisted_test_infra_logs"
if [[ -d "$infra" ]]; then
    mkdir -p "$snapshot/assisted-test-infra"
    cp -a "$infra" "$snapshot/assisted-test-infra/"
fi
if [[ ! -s "$QE_SECRETS_DIR/datahub-s3-access-key" || ! -s "$QE_SECRETS_DIR/datahub-s3-secret-key" ]]; then
    printf '%s\n' 'Datahub S3 credentials were not provided; detailed output remains on the leased host.' \
        > "$WORKSPACE/datahub-status.txt"
    exit 0
fi
if command -v s3cmd >/dev/null 2>&1; then
    s3cmd_bin=s3cmd
else
    "$QE_PYTHON" -m venv "$WORKSPACE/datahub-venv"
    "$WORKSPACE/datahub-venv/bin/pip" install --quiet s3cmd
    s3cmd_bin="$WORKSPACE/datahub-venv/bin/s3cmd"
fi
"$QE_PYTHON" - "$snapshot" <<'PYTHON'
import html
import sys
from pathlib import Path

root = Path(sys.argv[1])
entries = sorted(path.relative_to(root).as_posix() for path in root.rglob('*') if path.is_file())
with open(root / 'index.html', 'w') as out:
    out.write('<!doctype html>\n<html lang="en">\n<head><meta charset="utf-8">'
              '<title>Assisted QE run artifacts</title></head>\n<body>\n<ul>\n')
    for entry in entries:
        out.write('<li><a href="{}">{}</a></li>\n'.format(html.escape(entry), html.escape(entry)))
    out.write('</ul>\n</body>\n</html>\n')
PYTHON
s3_host='minio-s3-ecosystem-qe-ai--pipeline.apps.gpc.ocp-hub.prod.psi.redhat.com'
s3cfg="$WORKSPACE/.s3cfg"
printf '[default]\naccess_key = %s\nsecret_key = %s\nhost_base = %s\nhost_bucket = %s/eco-bucket\nuse_https = True\n' \
    "$(cat "$QE_SECRETS_DIR/datahub-s3-access-key")" \
    "$(cat "$QE_SECRETS_DIR/datahub-s3-secret-key")" \
    "$s3_host" "$s3_host" > "$s3cfg"
chmod 600 "$s3cfg"
upload_log="$WORKSPACE/logs/datahub-upload.log"
upload_rc=0
(cd "$snapshot" && "$s3cmd_bin" --config="$s3cfg" sync . "s3://eco-bucket/$JOB_NAME/$BUILD_NUMBER/" --verbose) \
    > "$upload_log" 2>&1 || upload_rc=$?
rm -f "$s3cfg"
if (( upload_rc != 0 )) || grep -Eq 'S3 ARTIFACT UPLOAD SKIPPED|Status: Failed' "$upload_log"; then
    printf '%s\n' 'Datahub upload failed; detailed output remains on the leased host.' \
        > "$WORKSPACE/datahub-status.txt"
    exit 0
fi
printf '%s\n' 'Detailed Assisted QE logs were uploaded to the internal Datahub artifact store.' \
    > "$WORKSPACE/datahub-status.txt"
printf '%s\n' "https://${s3_host}/eco-bucket/$JOB_NAME/$BUILD_NUMBER/index.html" > "$WORKSPACE/datahub-url.txt"
REMOTE
        if qe_ssh "[[ -f '$work/datahub-status.txt' ]]"; then
            qe_ssh "cat '$work/datahub-status.txt'" > "${ARTIFACT_DIR}/datahub-status.txt" || status=1
        elif (( datahub_status != 0 )); then
            printf '%s\n' 'Datahub upload did not complete; detailed output remains on the leased host.' \
                > "${ARTIFACT_DIR}/datahub-status.txt"
        fi
        # Link only on a confirmed upload.
        if qe_ssh "[[ -f '$work/datahub-url.txt' ]]"; then
            datahub_url=$(qe_ssh "cat '$work/datahub-url.txt'")
            printf '<!doctype html>\n<html lang="en">\n<head><meta charset="utf-8"><title>Assisted QE run artifacts</title></head>\n<body><p><a href="%s">Open detailed Assisted QE logs in Datahub</a></p></body>\n</html>\n' \
                "$datahub_url" > "${ARTIFACT_DIR}/datahub.html"
            printf 'Detailed Assisted QE logs: %s\n' "$datahub_url"
        fi
    fi
fi
exit "$status"
