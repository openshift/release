#!/bin/bash
set -euo pipefail
umask 077

if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_UPGRADE_TYPE:-}" ]]; then
    UPGRADE_TYPE="${MULTISTAGE_PARAM_OVERRIDE_UPGRADE_TYPE}"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_VERSION:-}" ]]; then
    VERSION="${MULTISTAGE_PARAM_OVERRIDE_VERSION}"
fi
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_TO_OCP_VERSION:-}" ]]; then
    TO_OCP_VERSION="${MULTISTAGE_PARAM_OVERRIDE_TO_OCP_VERSION}"
fi

if [[ "${UPGRADE_TYPE}" != "canary" ]]; then
    exit 0
fi

from_version="${VERSION}"
to_version="${TO_OCP_VERSION}"

deploy_version=$(python3 /eco-ci-cd/playbooks/compute/roles/ocp_upgrade/scripts/resolve-cincinnati-edge.py \
    eus-install --from "${from_version}" --to "${to_version}")
printf '%s' "${deploy_version}" > "${SHARED_DIR}/nrop-upgrades-deploy-version"
