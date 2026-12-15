#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail
set -x

echo "Checking if the job should be skipped..."
if [ -f "${SHARED_DIR}/skip.txt" ]; then
  echo "Detected skip.txt file — skipping the job"
  exit 0
fi

echo "Failed" >> ${SHARED_DIR}/job_status.txt

# TEMPORARY — DROP THIS COMMIT BEFORE MERGE:
# Fetch the TELCOV10N-1500 verifier fix from the eco-ci-cd fork branch
# instead of using the copy baked into the image, so the fix can be
# exercised before the quay.io/telcov10n-ci/eco-ci-cd image is promoted.
# curl -f plus the marker grep fail the step loudly if the branch is
# missing or the fetched script is not the fixed version.
VERIFY_URL="${VERIFY_URL:-https://raw.githubusercontent.com/rdiazcam/eco-ci-cd/fix/slcm-verify-junit-reports/scripts/fail_if_any_test_failed.py}"
curl -sfL "${VERIFY_URL}" -o /tmp/fail_if_any_test_failed.py
echo "Fetched verifier; recursive-glob fix marker count (expect >= 1):"
grep -c "searched recursively" /tmp/fail_if_any_test_failed.py

python3 /tmp/fail_if_any_test_failed.py && echo "Passed" > ${SHARED_DIR}/job_status.txt

