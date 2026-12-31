#!/bin/bash
set -o errexit
set -o nounset
set -o pipefail

# For disconnected or otherwise unreachable environments, we want to
# have steps use an HTTP(S) proxy to reach the API server. This proxy
# configuration file should export HTTP_PROXY, HTTPS_PROXY, and NO_PROXY
# environment variables, as well as their lowercase equivalents (note
# that libcurl doesn't recognize the uppercase variables).
if test -f "${SHARED_DIR}/proxy-conf.sh"
then
	# shellcheck disable=SC1090
	source "${SHARED_DIR}/proxy-conf.sh"
fi

export CLUSTER_CSI_DRIVER_NAME="secrets-store.csi.k8s.io"
export E2E_PROVIDER_DAEMONSET_LOCATION=${SHARED_DIR}/e2e-provider.yaml
export E2E_PROVIDER_NAMESPACE=openshift-cluster-csi-drivers
export E2E_PROVIDER_SERVICE_ACCOUNT=csi-secrets-store-e2e-provider-sa
export E2E_PROVIDER_APP_LABEL=csi-secrets-store-e2e-provider
export E2E_PROVIDER_SELECTOR="app=${E2E_PROVIDER_APP_LABEL}"

# Require OLMConfig roleAggregation.disable=true for provider e2es
# (azure/aws/gcp/vault/coverage), verify owned-CRD admin/edit/view ClusterRoles
# no longer carry aggregation labels, and verify default admin/edit/view no
# longer grant SecretProviderClass / SecretProviderClassPodStatus access.
#
# Checked generated roles (CSV owned CRDs):
#   SecretProviderClass / SecretProviderClassPodStatus × admin|edit|view
# crdview roles are intentionally excluded (CRD get into view, not CR verbs).
SPC_API_GROUP="secrets-store.csi.x-k8s.io"

# Returns 0 when ClusterRole $1 has no rules for SPC_API_GROUP resources.
clusterrole_has_no_spc_rules() {
	local clusterrole=$1
	local matched
	# Portable dump of apiGroups|resources per rule; match the owned API group.
	matched=$(oc get clusterrole "${clusterrole}" -o jsonpath='{range .rules[*]}{.apiGroups}{"|"}{.resources}{"\n"}{end}' \
		| grep -F "${SPC_API_GROUP}" || true)
	if [[ -n "${matched}" ]]; then
		echo "  FAIL ClusterRole/${clusterrole}: still has ${SPC_API_GROUP} rules:"
		echo "${matched}" | sed 's/^/    /'
		return 1
	fi
	echo "  OK   ClusterRole/${clusterrole}: no ${SPC_API_GROUP} rules"
	return 0
}

# Effect check: aggregated admin/edit/view must drop owned-CR rules, and subjects
# bound only to edit/view must not can-i SecretProviderClass / SPCPodStatus.
verify_default_roles_deny_spc_access() {
	local check_ns="sscsi-olm-agg-check"
	local sa_edit="tenant-edit"
	local sa_view="tenant-view"
	local as_edit="system:serviceaccount:${check_ns}:${sa_edit}"
	local as_view="system:serviceaccount:${check_ns}:${sa_view}"

	echo "Verifying default admin/edit/view ClusterRoles no longer include owned-CR rules"
	local aggregated
	for aggregated in admin edit view; do
		if ! clusterrole_has_no_spc_rules "${aggregated}"; then
			return 1
		fi
	done

	echo "Creating temporary namespace ${check_ns} for can-i checks"
	oc delete namespace "${check_ns}" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
	local waited=0
	while oc get namespace "${check_ns}" >/dev/null 2>&1; do
		if [[ "${waited}" -ge 60 ]]; then
			echo "ERROR: namespace ${check_ns} still exists after delete wait"
			return 1
		fi
		sleep 2
		waited=$((waited + 2))
	done
	oc create namespace "${check_ns}"
	oc create serviceaccount "${sa_edit}" -n "${check_ns}"
	oc create serviceaccount "${sa_view}" -n "${check_ns}"
	oc adm policy add-role-to-user edit -z "${sa_edit}" -n "${check_ns}"
	oc adm policy add-role-to-user view -z "${sa_view}" -n "${check_ns}"

	echo "Waiting for edit/view bindings to deny SecretProviderClass and SecretProviderClassPodStatus access"
	# Use '|' separators: system:serviceaccount:... contains colons.
	local i remaining resource verb result as_user role_name entry
	local -a checks=(
		"edit|${as_edit}|create|secretproviderclasses"
		"edit|${as_edit}|get|secretproviderclasses"
		"edit|${as_edit}|create|secretproviderclasspodstatuses"
		"edit|${as_edit}|get|secretproviderclasspodstatuses"
		"view|${as_view}|get|secretproviderclasses"
		"view|${as_view}|list|secretproviderclasses"
		"view|${as_view}|get|secretproviderclasspodstatuses"
		"view|${as_view}|list|secretproviderclasspodstatuses"
	)
	for i in $(seq 1 30); do
		remaining=0
		echo "--- can-i attempt ${i}/30 ---"
		for entry in "${checks[@]}"; do
			IFS='|' read -r role_name as_user verb resource <<<"${entry}"
			# oc auth can-i prints "no" and exits 1 when denied; do not append another "no".
			result=$(oc auth can-i "${verb}" "${resource}.${SPC_API_GROUP}" --as="${as_user}" -n "${check_ns}" 2>/dev/null || true)
			result=$(echo -n "${result}" | tr -d '[:space:]')
			if [[ -z "${result}" ]]; then
				result="no"
			fi
			if [[ "${result}" != "no" ]]; then
				echo "  FAIL role=${role_name} as=${as_user} can-i ${verb} ${resource}: got '${result}', expected 'no'"
				remaining=$((remaining + 1))
			else
				echo "  OK   role=${role_name} as=${as_user} can-i ${verb} ${resource}: no"
			fi
		done
		if [[ "${remaining}" -eq 0 ]]; then
			echo "Default edit/view bindings deny owned-CR access"
			oc delete namespace "${check_ns}" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
			return 0
		fi
		echo "${remaining} can-i check(s) still allowed; retrying in 2s (aggregation reconcile may lag)"
		sleep 2
		for aggregated in admin edit view; do
			clusterrole_has_no_spc_rules "${aggregated}" || true
		done
	done

	echo "ERROR: default edit/view still allow owned-CR access after roleAggregation.disable"
	for aggregated in admin edit view; do
		echo "--- ClusterRole/${aggregated} ---"
		oc get clusterrole "${aggregated}" -o jsonpath='{range .rules[*]}{.apiGroups}{"|"}{.resources}{"|"}{.verbs}{"\n"}{end}' \
			| grep -F "${SPC_API_GROUP}" || echo "(no ${SPC_API_GROUP} rules in dump)"
	done
	oc delete namespace "${check_ns}" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
	return 1
}

disable_olm_role_aggregation() {
	echo "=== OLM role aggregation disable (required) ==="
	echo "Requiring OLMConfig.spec.features.roleAggregation.disable=true"
	oc get olmconfig cluster
	oc explain olmconfig.spec.features.roleAggregation.disable >/dev/null
	oc patch olmconfig cluster --type=merge -p '{"spec":{"features":{"roleAggregation":{"disable":true}}}}'

	local disabled
	disabled=$(oc get olmconfig cluster -o jsonpath='{.spec.features.roleAggregation.disable}')
	echo "OLMConfig.spec.features.roleAggregation=$(oc get olmconfig cluster -o jsonpath='{.spec.features.roleAggregation}')"
	if [[ "${disabled}" != "true" ]]; then
		echo "ERROR: OLMConfig.spec.features.roleAggregation.disable is '${disabled}', expected 'true'"
		return 1
	fi
	echo "OLMConfig roleAggregation.disable verified=true"

	# role:aggregation-label pairs for owned CRDs that previously aggregated into
	# the default admin/edit/view ClusterRoles.
	local -a roles=(
		"secretproviderclasses.secrets-store.csi.x-k8s.io-v1-admin:aggregate-to-admin"
		"secretproviderclasses.secrets-store.csi.x-k8s.io-v1-edit:aggregate-to-edit"
		"secretproviderclasses.secrets-store.csi.x-k8s.io-v1-view:aggregate-to-view"
		"secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io-v1-admin:aggregate-to-admin"
		"secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io-v1-edit:aggregate-to-edit"
		"secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io-v1-view:aggregate-to-view"
	)

	echo "Checking that OLM owned-CRD admin/edit/view ClusterRoles exist and have no aggregation labels"
	local entry role label_key
	for entry in "${roles[@]}"; do
		role="${entry%%:*}"
		if ! oc get clusterrole "${role}" >/dev/null 2>&1; then
			echo "ERROR: expected ClusterRole ${role} not found (operator CSV owned-CRD roles should exist after subscribe)"
			return 1
		fi
		echo "  found ClusterRole/${role}"
	done

	# OLM strips aggregation labels asynchronously after disable flips.
	echo "Waiting for olm.opgroup.permissions/aggregate-to-* labels to be removed"
	local i remaining label labels
	for i in $(seq 1 30); do
		remaining=0
		echo "--- label attempt ${i}/30 ---"
		for entry in "${roles[@]}"; do
			role="${entry%%:*}"
			label_key="${entry##*:}"
			label=$(oc get clusterrole "${role}" -o jsonpath="{.metadata.labels.olm\.opgroup\.permissions/${label_key}}" 2>/dev/null || true)
			labels=$(oc get clusterrole "${role}" -o jsonpath='{.metadata.labels}' 2>/dev/null || true)
			if [[ -n "${label}" ]]; then
				echo "  FAIL ClusterRole/${role}: still has olm.opgroup.permissions/${label_key}=${label} labels=${labels}"
				remaining=$((remaining + 1))
			else
				echo "  OK   ClusterRole/${role}: olm.opgroup.permissions/${label_key} absent labels=${labels}"
			fi
		done
		if [[ "${remaining}" -eq 0 ]]; then
			echo "All owned-CRD admin/edit/view aggregation labels cleared"
			if ! verify_default_roles_deny_spc_access; then
				return 1
			fi
			echo "=== OLM role aggregation disable PASSED ==="
			return 0
		fi
		echo "${remaining} ClusterRole(s) still carry aggregation labels; retrying in 2s"
		sleep 2
	done

	echo "ERROR: aggregation labels still present on one or more owned-CRD ClusterRoles after disable"
	for entry in "${roles[@]}"; do
		role="${entry%%:*}"
		echo "--- ClusterRole/${role} ---"
		oc get clusterrole "${role}" -o yaml
	done
	return 1
}

disable_olm_role_aggregation

echo "Creating ClusterCSIDriver ${CLUSTER_CSI_DRIVER_NAME}"
oc apply -f - <<EOF
apiVersion: operator.openshift.io/v1
kind: ClusterCSIDriver
metadata:
    name: ${CLUSTER_CSI_DRIVER_NAME}
spec:
  managementState: Managed
EOF
echo "Created ClusterCSIDriver ${CLUSTER_CSI_DRIVER_NAME}"

# e2e-provider must be privileged to bind to a unix domain socket on the host.
echo "Creating E2E Provider ServiceAccount"
oc create serviceaccount -n ${E2E_PROVIDER_NAMESPACE} ${E2E_PROVIDER_SERVICE_ACCOUNT}
oc adm policy add-scc-to-user privileged system:serviceaccount:${E2E_PROVIDER_NAMESPACE}:${E2E_PROVIDER_SERVICE_ACCOUNT}
echo "Created E2E Provider ServiceAccount"

echo "Creating E2E Provider DaemonSet"
cat <<EOF >${E2E_PROVIDER_DAEMONSET_LOCATION}
apiVersion: apps/v1
kind: DaemonSet
metadata:
  labels:
    app: ${E2E_PROVIDER_APP_LABEL}
  name: csi-secrets-store-e2e-provider
  namespace: ${E2E_PROVIDER_NAMESPACE}
spec:
  updateStrategy:
    type: RollingUpdate
  selector:
    matchLabels:
      app: ${E2E_PROVIDER_APP_LABEL}
  template:
    metadata:
      labels:
        app: ${E2E_PROVIDER_APP_LABEL}
    spec:
      serviceAccountName: ${E2E_PROVIDER_SERVICE_ACCOUNT}
      containers:
        - name: e2e-provider
          image: ${SECRETS_STORE_E2E_PROVIDER_IMAGE}
          imagePullPolicy: IfNotPresent
          args:
            - --endpoint=unix:///provider/e2e-provider.sock
          resources:
            requests:
              cpu: 50m
              memory: 100Mi
            limits:
              cpu: 50m
              memory: 100Mi
          securityContext:
            privileged: true
          volumeMounts:
            - mountPath: "/provider"
              name: providervol
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
            - matchExpressions:
              - key: type
                operator: NotIn
                values:
                - virtual-kubelet
      volumes:
        - name: providervol
          hostPath:
            path: "/var/run/secrets-store-csi-providers"
      nodeSelector:
        kubernetes.io/os: linux
EOF

echo "Using E2E Provider DaemonSet file ${E2E_PROVIDER_DAEMONSET_LOCATION}"
cat ${E2E_PROVIDER_DAEMONSET_LOCATION}

oc create -f ${E2E_PROVIDER_DAEMONSET_LOCATION}
echo "Created E2E Provider DaemonSet from file ${E2E_PROVIDER_DAEMONSET_LOCATION}"

echo "Getting list of worker nodes on the cluster"
oc get nodes --selector='node-role.kubernetes.io/worker' --no-headers
NUM_WORKER_NODES=$(oc get nodes --selector='node-role.kubernetes.io/worker' --no-headers | wc -l)
echo "NUM_WORKER_NODES = ${NUM_WORKER_NODES}"

echo "Waiting for E2E Provider pods to be Ready"
E2E_PROVIDER_GET_ARGS="-n ${E2E_PROVIDER_NAMESPACE} --selector=${E2E_PROVIDER_SELECTOR}"
OC_WAIT_ARGS="--for=jsonpath=.status.numberReady=${NUM_WORKER_NODES} --timeout=300s"
if ! oc wait daemonset ${E2E_PROVIDER_GET_ARGS} ${OC_WAIT_ARGS}; then
	oc describe daemonset ${E2E_PROVIDER_GET_ARGS}
	oc get daemonset ${E2E_PROVIDER_GET_ARGS} -o yaml
	echo "Wait failed, E2E Provider pods did not reach Ready state"
	exit 1
fi
oc get pods ${E2E_PROVIDER_GET_ARGS}
echo "E2E Provider pods are Ready"
