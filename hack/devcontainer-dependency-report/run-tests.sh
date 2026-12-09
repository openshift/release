#!/bin/bash
# Run the devcontainer dependency report unit tests.
# Used by the devcontainer-dependency-report-python-test presubmit (change-scoped) and locally.
set -euo pipefail

python3 -m unittest discover -s hack/devcontainer-dependency-report -p 'test_*.py' -v
