#!/bin/bash
set -euo pipefail

export OPERATOR_YAML_STEP=nno-test-gpudirect
exec bash scripts/nno/run-signed-nno.sh gpudirect
