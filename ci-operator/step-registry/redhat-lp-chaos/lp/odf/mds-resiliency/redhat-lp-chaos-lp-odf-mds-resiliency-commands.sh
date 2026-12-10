#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit

# Runs the lp-chaos PyTest ODF MDS resiliency suite

typeset stepPrefix='redhat-lp-chaos-lp-odf-mds-resiliency'

cd "${IENG_PYTEST__ROOT}"

# `exec` lets Prow's timeout/abort `SIGINT` reach pytest directly for clean-up.
exec python3 -m pytest \
    -c pytest.ini \
    -m odf__mds \
    --junitxml="${ARTIFACT_DIR}/junit--${stepPrefix}.xml" \
    'test--suites/ts--ODF/'
