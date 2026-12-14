#!/bin/bash
set -euo pipefail

release_version_file="${SHARED_DIR}/dpf-openshift-version"
if [[ -s "${release_version_file}" ]] && [[ "$(<"${release_version_file}")" == 5.* ]]; then
    export NVIDIANETWORK_NNO_FALLBACK_CATALOGSOURCE_INDEX_IMAGE="${NVIDIANETWORK_NNO_FALLBACK_CATALOGSOURCE_INDEX_IMAGE:-registry.redhat.io/redhat/certified-operator-index:v4.22}"
fi

exec bash scripts/nno/run-signed-nno.sh deploy
