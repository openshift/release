#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Remove the Quay resources this CI run deployed, inside the cluster,
# mirroring how the deploy steps installed them: the QuayRegistry(ies) plus
# operator (Subscription/CSV/OperatorGroup), mailpit and jaeger all live in
# the quay-enterprise namespace, and the ART FBC CatalogSource sits in
# openshift-marketplace. Discover what exists rather than assume, delete
# exactly that, best-effort throughout: cleanup must never fail the post
# phase. Deletions are asynchronous (wait=false) to stay fast.

# QuayRegistries anywhere in the cluster. On a CI cluster every QuayRegistry
# was created by this run's deploy step, so deleting all of them removes
# exactly what the run deployed.
while read -r qr_ns qr_name; do
    if [[ -n "${qr_name}" ]]; then
        echo "Deleting QuayRegistry ${qr_name} in namespace ${qr_ns}..."
        oc delete quayregistry "${qr_name}" -n "${qr_ns}" --ignore-not-found --wait=false || true
    fi
done < <(oc get quayregistry -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)

# The namespace holding the operator, its workloads, mailpit and jaeger.
if oc get namespace quay-enterprise >/dev/null 2>&1; then
    echo "Deleting namespace quay-enterprise (quay operator subscription, CSV, pods, mailpit, jaeger)..."
    oc delete namespace quay-enterprise --ignore-not-found --wait=false || true
    # Bounded wait: quay-deprovision (the next post step) tears down the
    # external storage buckets, and a Quay pod that is still terminating can
    # keep writing to them, making the bucket deletion fail silently (its
    # errors are || true). The QuayRegistry deletion above lets the operator
    # finalize its resources, and the namespace goes once its contents are
    # gone - so waiting for the namespace bounds the wait for the writers.
    # A hung finalizer must not block the post phase forever: cap the wait
    # and proceed with a warning.
    echo "Waiting up to 10m for quay-enterprise to terminate before the storage teardown..."
    if ! oc wait namespace/quay-enterprise --for=delete --timeout=600s 2>/dev/null; then
        echo "WARNING: quay-enterprise is still terminating after 10m; proceeding with the storage teardown anyway." >&2
    fi
fi

# Only the CatalogSource this run created is removed, matched by the display
# name the deploy step sets - never a platform catalog such as
# redhat-operators that stable-catalog jobs consume unchanged.
if [[ -n "${QUAY_OPERATOR_SOURCE:-}" ]]; then
    display_name=$(oc get catalogsource "${QUAY_OPERATOR_SOURCE}" -n openshift-marketplace \
        -o jsonpath='{.spec.displayName}' 2>/dev/null || true)
    if [[ "${display_name}" == "Quay ART FBC Operator Catalog" ]]; then
        echo "Deleting CatalogSource ${QUAY_OPERATOR_SOURCE}..."
        oc delete catalogsource "${QUAY_OPERATOR_SOURCE}" -n openshift-marketplace --ignore-not-found || true
    fi
fi

echo "In-cluster Quay deprovision complete."
