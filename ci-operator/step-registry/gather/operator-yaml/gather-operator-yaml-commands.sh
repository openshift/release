#!/bin/bash
set -euo pipefail

if [[ -f scripts/ci/operator_yaml.py ]]; then
    exec python3 scripts/ci/operator_yaml.py gather
else
    echo "This nvidia-ci test image does not include the operator YAML collector."
fi
