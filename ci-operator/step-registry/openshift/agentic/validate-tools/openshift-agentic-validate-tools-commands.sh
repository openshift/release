#!/bin/bash
set -euo pipefail

export VALIDATION_MODE=tools
exec python3 /opt/agentic-validation/openshift-agentic-validate-commands.py execute
