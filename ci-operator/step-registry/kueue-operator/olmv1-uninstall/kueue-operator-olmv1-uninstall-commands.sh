#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Uninstall the Kueue operator installed via OLMv1 (ClusterExtension).
# Deletes the ClusterExtension CR, waits for full removal, and verifies that
# all Kueue CRDs, CRs, and pods are cleaned up.

OO_INSTALL_NAMESPACE=openshift-kueue-operator
PACKAGE=kueue-operator

CLEANUP_FAILURES=0

echo "=== Kueue OLMv1 Uninstall ==="

# Step 1: Delete the ClusterExtension CR
echo "Deleting ClusterExtension ${PACKAGE}..."
if oc get clusterextension "${PACKAGE}" >/dev/null 2>&1; then
    oc delete clusterextension "${PACKAGE}" --timeout=5m
    echo "ClusterExtension ${PACKAGE} delete initiated"
else
    echo "ClusterExtension ${PACKAGE} not found, skipping deletion"
fi

# Step 2: Wait for the ClusterExtension to be fully removed
echo "Waiting for ClusterExtension ${PACKAGE} to be fully removed..."
for i in {1..60}; do
    if ! oc get clusterextension "${PACKAGE}" >/dev/null 2>&1; then
        echo "ClusterExtension ${PACKAGE} fully removed"
        break
    fi
    if [[ $i -eq 60 ]]; then
        echo "WARNING: ClusterExtension ${PACKAGE} still present after 10 minutes"
        oc get clusterextension "${PACKAGE}" -o yaml || true
    fi
    sleep 10
done

# Step 3: Verify no Kueue CRDs remain
echo "Checking for remaining Kueue CRDs..."
REMAINING_CRDS=$(oc get crds -o name 2>/dev/null | grep -i kueue || true)
if [[ -n "${REMAINING_CRDS}" ]]; then
    echo "WARNING: Found remaining Kueue CRDs:"
    echo "${REMAINING_CRDS}"
    # Attempt cleanup of remaining CRDs
    for crd in ${REMAINING_CRDS}; do
        echo "Deleting ${crd}..."
        oc delete "${crd}" --timeout=2m || { echo "WARNING: Failed to delete ${crd}"; CLEANUP_FAILURES=$((CLEANUP_FAILURES + 1)); }
    done
else
    echo "PASS: No Kueue CRDs remain"
fi

# Step 4: Verify no Kueue CRs remain (workloads, queues, resourceflavors, etc.)
echo "Checking for remaining Kueue custom resources..."
KUEUE_CR_TYPES="workloads clusterqueues localqueues resourceflavors admissionchecks workloadpriorityclasses"
CR_FOUND=false
for cr_type in ${KUEUE_CR_TYPES}; do
    REMAINING=$(oc get "${cr_type}" --all-namespaces -o name 2>/dev/null || true)
    if [[ -n "${REMAINING}" ]]; then
        echo "WARNING: Found remaining ${cr_type}:"
        echo "${REMAINING}"
        CR_FOUND=true
    fi
done
if [[ "${CR_FOUND}" == "false" ]]; then
    echo "PASS: No Kueue custom resources remain"
fi

# Step 5: Verify no Kueue pods remain in the install namespace
echo "Checking for remaining pods in ${OO_INSTALL_NAMESPACE}..."
if oc get namespace "${OO_INSTALL_NAMESPACE}" >/dev/null 2>&1; then
    REMAINING_PODS=$(oc get pods -n "${OO_INSTALL_NAMESPACE}" -o name 2>/dev/null || true)
    if [[ -n "${REMAINING_PODS}" ]]; then
        echo "WARNING: Found remaining pods in ${OO_INSTALL_NAMESPACE}:"
        echo "${REMAINING_PODS}"
    else
        echo "PASS: No pods remain in ${OO_INSTALL_NAMESPACE}"
    fi
else
    echo "PASS: Namespace ${OO_INSTALL_NAMESPACE} does not exist"
fi

# Step 6: Clean up the namespace
echo "Deleting namespace ${OO_INSTALL_NAMESPACE}..."
if oc get namespace "${OO_INSTALL_NAMESPACE}" >/dev/null 2>&1; then
    oc delete namespace "${OO_INSTALL_NAMESPACE}" --timeout=5m || { echo "WARNING: Failed to delete namespace ${OO_INSTALL_NAMESPACE}"; CLEANUP_FAILURES=$((CLEANUP_FAILURES + 1)); }
    echo "Namespace ${OO_INSTALL_NAMESPACE} deleted"
else
    echo "Namespace ${OO_INSTALL_NAMESPACE} already removed"
fi

# Step 7: Summary
echo ""
echo "=== Kueue OLMv1 Uninstall Summary ==="
echo "ClusterExtension:  $(oc get clusterextension "${PACKAGE}" 2>/dev/null && echo 'STILL PRESENT' || echo 'removed')"
echo "Kueue CRDs:        $(oc get crds -o name 2>/dev/null | grep -ci kueue || echo 0) remaining"
echo "Namespace:          $(oc get namespace "${OO_INSTALL_NAMESPACE}" 2>/dev/null && echo 'STILL PRESENT' || echo 'removed')"
echo "=== Uninstall complete ==="

if [ "${CLEANUP_FAILURES}" -gt 0 ]; then
  echo "WARNING: ${CLEANUP_FAILURES} cleanup operation(s) had failures"
  echo "Some resources may need manual cleanup"
fi
