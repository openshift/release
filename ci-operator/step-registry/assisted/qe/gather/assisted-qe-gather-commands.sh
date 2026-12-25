#!/bin/bash
set -euo pipefail
# A failed stop means a remote phase may still be running or writing logs;
# publication is fail-closed in that case.
status=0
if [[ -s "${SHARED_DIR}/qe-workspace" ]]; then
    source "${SHARED_DIR}/qe-ssh.sh"
    qe_stop || status=1
    if (( status == 0 )); then
        qe_remote gather "$QE_GATHER_TIMEOUT" <<'REMOTE' || status=$?
[[ -f "$WORKSPACE/results.py" ]] || exit 0
"$QE_PYTHON" "$WORKSPACE/results.py" publish "$WORKSPACE"
REMOTE
        for name in datahub-s3-access-key datahub-s3-secret-key; do
            credential="/var/run/assisted-qe-vault/$name/$name"
            if [[ -s "$credential" ]]; then
                work=$(cat "${SHARED_DIR}/qe-workspace")
                qe_ssh "umask 077; cat > '$work/secrets/$name'" < "$credential"
            fi
        done
        datahub_status=0
        qe_remote datahub "$QE_DATAHUB_UPLOAD_TIMEOUT" <<'REMOTE' || datahub_status=$?
[[ -d "$WORKSPACE/logs" || -d "$WORKSPACE/results" ]] || exit 0
mkdir -p "$HOME/test_artifacts"
for directory in "$WORKSPACE/logs" "$WORKSPACE/results" "$WORKSPACE/assisted-test-infra/assisted_test_infra_logs"; do
    [[ ! -d "$directory" ]] || cp -a "$directory/." "$HOME/test_artifacts/"
done
if [[ ! -s "$QE_SECRETS_DIR/datahub-s3-access-key" || ! -s "$QE_SECRETS_DIR/datahub-s3-secret-key" ]]; then
    printf '%s\n' 'Datahub S3 credentials were not provided; detailed output remains on the leased host.' \
        > "$WORKSPACE/public/datahub-status.txt"
    exit 0
fi
"$QE_PYTHON" -m venv "$WORKSPACE/datahub-venv"
"$WORKSPACE/datahub-venv/bin/pip" install --quiet s3cmd
upload="$WORKSPACE/datahub-upload"
rm -rf "$upload"
mkdir -p "$upload"
cp -a "$HOME/test_artifacts/." "$upload/"
for credential in datahub-s3-access-key datahub-s3-secret-key; do
    rm -f "$upload/$credential"
done
"$QE_PYTHON" - "$upload" <<'PYTHON'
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
s3_host='https://minio-s3-ecosystem-qe-ai--pipeline.apps.gpc.ocp-hub.prod.psi.redhat.com'
upload_log="$WORKSPACE/logs/datahub-upload.log"
upload_rc=0
timeout --signal=KILL 600 bash -c "cd '$upload' && '$WORKSPACE/datahub-venv/bin/s3cmd' sync . 's3://eco-bucket/$JOB_NAME/$BUILD_NUMBER/' \
    --access_key='$(cat "$QE_SECRETS_DIR/datahub-s3-access-key")' \
    --secret_key='$(cat "$QE_SECRETS_DIR/datahub-s3-secret-key")' \
    --host='$s3_host' \
    --host-bucket='$s3_host/eco-bucket' \
    --verbose" > "$upload_log" 2>&1 || upload_rc=$?
if (( upload_rc != 0 )) || grep -Eq 'S3 ARTIFACT UPLOAD SKIPPED|Status: Failed' "$upload_log"; then
    printf '%s\n' 'Datahub upload failed; detailed output remains on the leased host.' \
        > "$WORKSPACE/public/datahub-status.txt"
    exit 0
fi
datahub_url="https://minio-s3-ecosystem-qe-ai--pipeline.apps.gpc.ocp-hub.prod.psi.redhat.com/eco-bucket/$JOB_NAME/$BUILD_NUMBER/index.html"
cat > "$WORKSPACE/public/datahub.html" <<EOF
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>Assisted QE run artifacts</title></head>
<body><p><a href="$datahub_url">Open detailed Assisted QE logs in Datahub</a></p></body>
</html>
EOF
REMOTE
        mkdir -p "${ARTIFACT_DIR}"
        if (( datahub_status != 0 )); then
            printf '%s\n' 'Datahub upload did not complete; detailed output remains on the leased host.' \
                > "${ARTIFACT_DIR}/datahub-status.txt"
        fi
        work=$(cat "${SHARED_DIR}/qe-workspace")
        qe_ssh "tar -C '$work/public' -cf - ." | tar -C "${ARTIFACT_DIR}" -xf - || status=1
        if [[ -s "${ARTIFACT_DIR}/datahub.html" ]]; then
            datahub_url=$(sed -n 's/.*href="\([^"]*\)".*/\1/p' "${ARTIFACT_DIR}/datahub.html")
            printf 'Detailed Assisted QE logs: %s\n' "$datahub_url"
        fi
    fi
fi
exit "$status"
