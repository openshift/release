#!/bin/bash
set -euo pipefail
[[ -s "${SHARED_DIR}/qe-workspace" ]] || exit 0
source "${SHARED_DIR}/qe-ssh.sh"
qe_stop
status=0
qe_remote gather "$QE_GATHER_TIMEOUT" <<'REMOTE' || status=$?
[[ -f "$WORKSPACE/results.py" ]] || exit 0
"$QE_PYTHON" "$WORKSPACE/results.py" publish "$WORKSPACE"
REMOTE
work=$(cat "${SHARED_DIR}/qe-workspace")
datahub_status=0
qe_remote datahub "$QE_DATAHUB_UPLOAD_TIMEOUT" <<'REMOTE' || datahub_status=$?
source "$WORKSPACE/api.env"
source "$VENV/bin/activate"
[[ -s "$OCM_VAULT_CRED" ]]
playbook="$BASE_REPO_DIR/linchpin-workspace/hooks/ansible/ocp-edge-setup/upload-logs-to-datahub.yaml"
extravars="$BASE_REPO_DIR/linchpin-workspace/hooks/ansible/ocp-edge-setup/extravars.yaml"
vault="$BASE_REPO_DIR/linchpin-workspace/hooks/ansible/ocp-edge-setup/vault_files/datahub_secret.yaml"
[[ -f "$playbook" && -f "$extravars" && -f "$vault" ]]

# Keep detailed logs and original JUnit on the internal Datahub only.
mkdir -p "$HOME/test_artifacts"
cp -a "$WORKSPACE/logs/." "$HOME/test_artifacts/"
cp -a "$WORKSPACE/results/." "$HOME/test_artifacts/"
rm -f "$HOME/test_artifacts/datahub.log" "$HOME/test_artifacts/datahub-upload.log"
sudo -n chown -R "$(id -un):$(id -gn)" "$HOME/test_artifacts" || true

cd "$BASE_REPO_DIR/linchpin-workspace"
upload_log="$WORKSPACE/logs/datahub-upload.log"
upload_rc=0
PROJECT_NAME="$JOB_NAME" ANSIBLE_FORCE_COLOR=false ansible-playbook \
    -i localhost, \
    --connection=local \
    hooks/ansible/ocp-edge-setup/upload-logs-to-datahub.yaml \
    --vault-password-file "$OCM_VAULT_CRED" \
    -e @hooks/ansible/ocp-edge-setup/extravars.yaml \
    -e @hooks/ansible/ocp-edge-setup/vault_files/datahub_secret.yaml \
    > "$upload_log" 2>&1 || upload_rc=$?

# The existing uploader ignores S3 sync errors, so inspect its failure summaries too.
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
qe_ssh "tar -C '$work/public' -cf - ." | tar -C "${ARTIFACT_DIR}" -xf - || status=1
if [[ -s "${ARTIFACT_DIR}/datahub.html" ]]; then
    datahub_url=$(sed -n 's/.*href="\([^"]*\)".*/\1/p' "${ARTIFACT_DIR}/datahub.html")
    printf 'Detailed Assisted QE logs: %s\n' "$datahub_url"
fi
exit "$status"
