#!/bin/bash

set -euxo pipefail; shopt -s inherit_errexit

oc wait "mcp/${LPC_LP_CNV__MCP__NAME}" \
    --for=condition=Updated \
    --timeout="${LPC_LP_CNV__MCP__WAIT_TIMEOUT}" \
    1> /dev/null

true
