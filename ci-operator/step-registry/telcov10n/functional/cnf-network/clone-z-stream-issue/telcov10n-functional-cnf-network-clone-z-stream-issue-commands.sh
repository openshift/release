#!/bin/bash
set -e
set -o pipefail

PYTHON_SCRIPT="clone-z-stream-issue.py"
SCRIPTS_FOLDER="/eco-ci-cd/scripts"
CLUSTER_VERSION_FILE="${SHARED_DIR}/cluster_version"
JIRA_CREDENTIALS_DIR=/var/run/jira-token

echo "Checking if the job should be skipped..."
if [ -f "${SHARED_DIR}/skip.txt" ]; then
  echo "Detected skip.txt file — skipping the job"
  exit 0
fi

echo "Validate JOB_TYPE variable: ${JOB_TYPE}"
if [ "$JOB_TYPE" = "presubmit" ]; then
  echo "JOB_TYPE=presubmit — skipping script"
  exit 0
fi

if [[ ! -f "$CLUSTER_VERSION_FILE" ]]; then
  echo "Error: Cluster version file not found: '$CLUSTER_VERSION_FILE'." >&2
  exit 1
fi

# Keep OAuth credentials out of shell traces and command arguments.
set +x
JIRA_CLIENT_ID="$(<"$JIRA_CREDENTIALS_DIR/client_id")"
JIRA_CLIENT_SECRET="$(<"$JIRA_CREDENTIALS_DIR/client_secret")"
if [[ -z "$JIRA_CLIENT_ID" || -z "$JIRA_CLIENT_SECRET" ]]; then
  echo "Error: Jira OAuth client_id and client_secret must both be nonempty." >&2
  exit 1
fi
export JIRA_CLIENT_ID JIRA_CLIENT_SECRET

Z_STREAM_VERSION="$(<"$CLUSTER_VERSION_FILE")"
if [[ -z "$Z_STREAM_VERSION" ]]; then
  echo "Error: Z stream version file is empty: '$Z_STREAM_VERSION'." >&2
  exit 1
fi

echo "Content of shared_dir is: $(ls -la $SHARED_DIR)"

echo "Running Z stream issue clone - $Z_STREAM_VERSION"

cd $SCRIPTS_FOLDER
python3 $PYTHON_SCRIPT \
  --z-stream-version "$Z_STREAM_VERSION" \
  --shared-dir "$SHARED_DIR"

