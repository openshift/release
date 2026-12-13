#!/bin/bash
set -euo pipefail

if [[ -f scripts/ci/operator_yaml.py ]]; then
    python3 scripts/ci/operator_yaml.py gather || echo "Operator YAML archive could not be assembled" >&2
else
    echo "This nvidia-ci test image does not include the operator YAML collector."
fi
