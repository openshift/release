#!/bin/bash
set -euo pipefail

release_version_file="${SHARED_DIR}/dpf-openshift-version"
if [[ -s "${release_version_file}" ]]; then
    release_version="$(<"${release_version_file}")"
    if [[ "${release_version}" == 5.* && "${release_version}" != 5.0 && "${release_version}" != 5.0.* ]]; then
        export NVIDIANETWORK_NNO_FALLBACK_CATALOGSOURCE_INDEX_IMAGE="${NVIDIANETWORK_NNO_FALLBACK_CATALOGSOURCE_INDEX_IMAGE:-registry.redhat.io/redhat/certified-operator-index:v4.22}"
    fi
fi

export OPERATOR_YAML_STEP=nno-install-signed-driver
exec bash scripts/nno/run-signed-nno.sh deploy
