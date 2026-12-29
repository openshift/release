#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit

# Runs the lp-chaos PyTest CDI clone resiliency suite

typeset stepPrefix='redhat-lp-chaos-lp-cnv-cdi-clone-resiliency'

cd "${IENG_PYTEST__ROOT}"

# `exec` lets Prow's timeout/abort `SIGINT` reach pytest directly for clean-up.
exec python3 -m pytest \
    -c pytest.ini \
    -m cnv__cdi \
    --junitxml="${ARTIFACT_DIR}/junit--${stepPrefix}.xml" \
    'test--suites/ts--CNV/'
