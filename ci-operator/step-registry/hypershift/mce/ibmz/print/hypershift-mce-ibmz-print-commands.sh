#!/bin/bash

set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"

echo "oc get no -o wide"
oc get no -o wide

echo "oc get co -o wide"
oc get co -o wide
