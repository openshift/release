#!/bin/bash
# Thin bootstrap: the deploy logic is baked into the opp-deploy-scripts image
# (built by the ocp-5.x lpMainline lp-interop--opp configs from this same
# script) so the multi-stage test command configmap stays under the
# Kubernetes 1MiB limit. Entry point: /usr/bin/opp-deploy-compliance-main.sh
set -euo pipefail
exec /usr/bin/opp-deploy-compliance-main.sh
