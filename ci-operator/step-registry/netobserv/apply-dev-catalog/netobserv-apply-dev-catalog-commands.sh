#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "1. Applying netobserv-dev CatalogSource..."

cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: netobserv-dev
  namespace: openshift-marketplace
spec:
  displayName: NetObserv development catalog
  image: quay.io/netobserv/network-observability-operator-catalog:v0.0.0-sha-1f0e6a72
  publisher: Me
  sourceType: grpc
  updateStrategy:
    registryPoll:
      interval: 1m
EOF

echo "2. Verifying CatalogSource status..."
TIMEOUT=300
INTERVAL=10
ELAPSED=0

while [ $ELAPSED -lt $TIMEOUT ]; do
	CATALOG_STATE=$(oc get catalogsource netobserv-dev -n openshift-marketplace -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)

	if [[ "$CATALOG_STATE" == "READY" ]]; then
		echo "CatalogSource netobserv-dev is READY"
		break
	elif [[ "$CATALOG_STATE" == "" ]]; then
		echo "Waiting for CatalogSource status to be populated... (${ELAPSED}s/${TIMEOUT}s)"
	else
		echo "CatalogSource state: ${CATALOG_STATE} (${ELAPSED}s/${TIMEOUT}s)"
	fi

	sleep $INTERVAL
	ELAPSED=$((ELAPSED + INTERVAL))
done

if [ $ELAPSED -ge $TIMEOUT ]; then
	echo "ERROR: CatalogSource netobserv-dev did not become READY within ${TIMEOUT} seconds"
	oc get catalogsource netobserv-dev -n openshift-marketplace -o yaml
	exit 1
fi

echo "3. Verifying catalog pod is running and ready..."
TIMEOUT=300
ELAPSED=0
RUNNING=false

while [ $ELAPSED -lt $TIMEOUT ]; do
	POD_NAME=$(oc get pods -n openshift-marketplace -l olm.catalogSource=netobserv-dev -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)

	if [[ -z "$POD_NAME" ]]; then
		echo "Waiting for catalog pod to be created... (${ELAPSED}s/${TIMEOUT}s)"
		sleep $INTERVAL
		ELAPSED=$((ELAPSED + INTERVAL))
		continue
	fi

	POD_PHASE=$(oc get pod "$POD_NAME" -n openshift-marketplace -o jsonpath='{.status.phase}' 2>/dev/null || true)
	POD_READY=$(oc get pod "$POD_NAME" -n openshift-marketplace -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)

	echo "Catalog pod: ${POD_NAME}, Phase: ${POD_PHASE}, Ready: ${POD_READY} (${ELAPSED}s/${TIMEOUT}s)"

	if [[ "$POD_PHASE" == "Running" ]] && [[ "$POD_READY" == "True" ]]; then
		echo "Catalog pod is running and ready"
		RUNNING=true
		break
	fi

	if [[ "$POD_PHASE" == "Failed" ]]; then
		echo "ERROR: Catalog pod is in a failed state: ${POD_PHASE}"
		oc get pod "$POD_NAME" -n openshift-marketplace -o yaml
		oc logs "$POD_NAME" -n openshift-marketplace --tail=50 || true
		exit 1
	fi

	WAITING_REASON=$(oc get pod "$POD_NAME" -n openshift-marketplace -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)
	if [[ "$WAITING_REASON" == "CrashLoopBackOff" ]] || [[ "$WAITING_REASON" == "ImagePullBackOff" ]] || [[ "$WAITING_REASON" == "ErrImagePull" ]]; then
		echo "ERROR: Catalog pod container is in a failing state: ${WAITING_REASON}"
		oc get pod "$POD_NAME" -n openshift-marketplace -o yaml
		oc logs "$POD_NAME" -n openshift-marketplace --tail=50 || true
		exit 1
	fi

	sleep $INTERVAL
	ELAPSED=$((ELAPSED + INTERVAL))
done

if ! $RUNNING; then
	echo "ERROR: Catalog pod for netobserv-dev did not become ready within ${TIMEOUT} seconds"
	if [[ -n "${POD_NAME:-}" ]]; then
		echo "--- Pod YAML ---"
		oc get pod "$POD_NAME" -n openshift-marketplace -o yaml 2>/dev/null || true
		echo "--- Pod logs (last 50 lines) ---"
		oc logs "$POD_NAME" -n openshift-marketplace --tail=50 2>/dev/null || true
	fi
	exit 1
fi

echo "CatalogSource netobserv-dev setup complete."
