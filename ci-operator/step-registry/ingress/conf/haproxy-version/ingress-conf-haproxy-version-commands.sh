#!/bin/bash

set -o errexit
set -o nounset
set -o pipefail

echo "Info: ingress-conf-haproxy-version running"
echo "  HAPROXY_VERSION='${HAPROXY_VERSION:-<unset>}'"

if [[ -z "${HAPROXY_VERSION:-}" ]]; then
  echo "Error: HAPROXY_VERSION must be set"
  exit 1
fi

echo "Annotating ingresses.config.openshift.io/cluster with default HAProxy version: ${HAPROXY_VERSION}"

oc annotate ingress.config cluster \
  unsupported.ingress.openshift.io/default-haproxy-version="${HAPROXY_VERSION}" \
  --overwrite

# Check if the CRD has the effectiveHAProxyVersion status field.
# On upgrade jobs the initial cluster runs an older operator that
# doesn't have this field yet, so skip verification.
crd_field=""
if ! crd_field=$(oc get crd ingresscontrollers.operator.openshift.io \
  -o jsonpath='{.spec.versions[?(@.name=="v1")].schema.openAPIV3Schema.properties.status.properties.effectiveHAProxyVersion}' 2>&1); then
  echo "Error: failed to query IngressController CRD: ${crd_field}"
  exit 1
fi

if echo "${crd_field}" | grep -q type; then
  echo "Verifying default IngressController reports expected HAProxy version..."
  timeout 120s bash <<EOV
until
  effective=\$(oc get ingresscontroller default -n openshift-ingress-operator -o jsonpath='{.status.effectiveHAProxyVersion}') && \
  [[ "\${effective}" == "${HAPROXY_VERSION}" ]];
do
  echo "  effectiveHAProxyVersion=\${effective:-<empty>}, waiting for ${HAPROXY_VERSION}..."
  sleep 10
done
echo "Confirmed: default IngressController effectiveHAProxyVersion=\${effective}"
EOV

  # The operator reports the effective version as soon as it updates the
  # deployment, so wait for the router rollout to finish before tests start.
  echo "Waiting for the default router rollout to complete..."
  oc -n openshift-ingress rollout status deployment/router-default --timeout=10m

  # Old router pods can stay Terminating for up to 1h (terminationGracePeriodSeconds),
  # so only check pods that are not being deleted.
  echo "Verifying the HAProxy binary version running in the default router pods..."
  pods=$(oc -n openshift-ingress get pods \
    -l ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default \
    -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}')
  if [[ -z "${pods}" ]]; then
    echo "Error: no running default router pods found"
    exit 1
  fi
  version_pattern="^HAProxy version ${HAPROXY_VERSION//./\\.}\\."
  for pod in ${pods}; do
    binary=$(oc -n openshift-ingress exec "${pod}" -c haproxy -- /usr/sbin/haproxy -v | head -n1)
    echo "  ${pod}: ${binary}"
    if ! grep -Eq "${version_pattern}" <<< "${binary}"; then
      echo "Error: pod ${pod} does not run HAProxy ${HAPROXY_VERSION}"
      exit 1
    fi
  done
  echo "Confirmed: all default router pods run HAProxy ${HAPROXY_VERSION}"
else
  echo "effectiveHAProxyVersion not in CRD (pre-upgrade cluster), skipping verification"
fi
