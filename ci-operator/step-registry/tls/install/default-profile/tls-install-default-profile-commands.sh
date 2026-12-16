#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"

oc adm wait-for-stable-cluster --timeout=3h

observed_profile=$(oc get apiserver/cluster -o jsonpath='{.spec.tlsSecurityProfile.type}')
if [[ "${observed_profile}" != "Modern" ]]; then
  echo "Expected the installer default APIServer tlsSecurityProfile.type 'Modern', found '${observed_profile}'"
  exit 1
fi
observed_adherence=$(oc get apiserver/cluster -o jsonpath='{.spec.tlsAdherence}')
if [[ "${observed_adherence}" != "StrictAllComponents" ]]; then
  echo "Expected the installer default APIServer spec.tlsAdherence 'StrictAllComponents', found '${observed_adherence:-<unset>}'" >&2
  exit 1
fi

echo "APIServer reports the installer default tlsSecurityProfile.type 'Modern'."
