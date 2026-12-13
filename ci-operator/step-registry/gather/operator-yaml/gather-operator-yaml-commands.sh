#!/bin/bash
set -euo pipefail

if [[ ! -f scripts/ci/operator_yaml.py ]]; then
    echo "This nvidia-ci test image does not include the operator YAML collector."
    exit 0
fi

if python3 scripts/ci/operator_yaml.py gather; then
    exit 0
else
    status=$?
fi

# Keep packager failures local to this step. Prow's best-effort setting applies to the whole workflow.
echo "Operator YAML archive could not be assembled (exit code ${status})." >&2
if [[ -n "${ARTIFACT_DIR:-}" ]] && mkdir -p "${ARTIFACT_DIR}"; then
    printf '{"schemaVersion":1,"steps":[],"status":"failed","exitCode":%d}\n' "${status}" > "${ARTIFACT_DIR}/operator-yaml-index.json" ||
        echo "Could not write the operator YAML failure index." >&2
fi
