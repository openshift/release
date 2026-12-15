#!/bin/bash
set -e
set -o pipefail

echo "Gathering report..."
  
GDRIVE_FOLDER_NAME="${JOB_NAME}"
GDRIVE_PARENT_ID="$(cat /var/reporter/GDRIVE_FOLDER_ID)"
LOCAL_DOWNLOAD_DIR="${ARTIFACT_DIR}"
GOOGLE_SERVICE_ACCOUNT_KEY=$(cat /var/reporter/SERVICE_ACCOUNT_KEY | sed "s/^'//; s/'$//")
  
export GDRIVE_FOLDER_NAME GDRIVE_PARENT_ID LOCAL_DOWNLOAD_DIR GOOGLE_SERVICE_ACCOUNT_KEY
  
echo "Running script to download report"
python3 scripts/slcm/download_from_gdrive.py


# TEMPORARY REHEARSAL DEBUG AID: pause the step so the container can be
# inspected while it is alive (oc exec into the test container of the
# gather-report pod). Delete /tmp/pause_gather to let the step continue.
touch /tmp/pause_gather
echo "Debug pause: delete /tmp/pause_gather in this container to continue"
while [[ -f /tmp/pause_gather ]]; do
  sleep 10
done
echo "Debug pause released"

echo "Storing cluster-context.xml reports in shared directory"
context_count=0
while IFS= read -r -d '' xml; do
  rel="${xml#"${LOCAL_DOWNLOAD_DIR}/"}"
  # Only reports under a junit_* directory are copied.
  if [[ ! "${rel}" =~ (^|/)(junit_[^/]*)/ ]]; then
    continue
  fi
  # SHARED_DIR is backed by a Kubernetes Secret that only carries regular
  # files (no subdirectories, 1MiB cap), so the relative path is flattened
  # into the destination name instead of recreating the directory tree.
  dest="${SHARED_DIR}/${rel//\//_}"
  if [[ -e "${dest}" ]]; then
    echo "WARNING: ${dest} already exists, overwriting with ${xml}" >&2
  fi
  cp "${xml}" "${dest}"
  context_count=$((context_count + 1))
done < <(find "${LOCAL_DOWNLOAD_DIR}" -type f -path '*/junit_*/*' -name 'cluster-context.xml' -print0)

if [[ ${context_count} -eq 0 ]]; then
  echo "WARNING: no cluster-context.xml files found under ${LOCAL_DOWNLOAD_DIR}" >&2
else
  echo "Copied ${context_count} cluster-context.xml file(s) to ${SHARED_DIR}"
fi
