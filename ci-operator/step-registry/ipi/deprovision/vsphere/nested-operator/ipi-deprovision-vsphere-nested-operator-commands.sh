#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Tears down the nested vCenter environment this job provisioned, by deleting
# its NestedEnvironment object; the controller's finalizer destroys the nested
# inventory and the VMs. The delete is a label delete on the lease, exactly
# like the lease deprovision step, so it works even when the job's own
# namespace is already gone. The GC sweep remains the backstop for anything
# this misses.

if [[ "${CLUSTER_PROFILE_NAME:-}" != "vsphere-elastic" ]]; then
  echo "using legacy sibling of this step"
  exit 0
fi

if [[ -z "${LEASED_RESOURCE:-}" ]]; then
  echo "Failed to acquire lease"
  exit 1
fi

export KUBECONFIG="${SA_KUBECONFIG:-/var/run/vault/vsphere-ibmcloud-ci/vsphere-capacity-manager-kubeconfig}"

oc delete nestedenv -l "boskos-lease-group=${LEASED_RESOURCE}" -n vsphere-infra-helpers \
  --ignore-not-found=true --wait=true --timeout=30m
