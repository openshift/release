#!/bin/bash
# Thin bootstrap: the deploy logic is baked into the opp-deploy-compliance-scripts image
# (built by the ocp-5.x lpMainline lp-interop--opp configs; readable source
# interop-opp-deploy-compliance-commands.txt) so the multi-stage test command configmap
# stays under the Kubernetes 1MiB limit. Entry point: /usr/bin/opp-deploy-compliance-main.sh
set -euo pipefail
exec /usr/bin/opp-deploy-compliance-main.sh
