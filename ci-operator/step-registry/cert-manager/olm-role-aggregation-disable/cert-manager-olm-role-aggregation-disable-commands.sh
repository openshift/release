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

# Require OLMConfig roleAggregation.disable=true before cert-manager e2e.
# Fail the job if the field cannot be set. Then verify CSV-owned admin/edit/view
# ClusterRoles no longer carry olm.opgroup.permissions/aggregate-to-* labels,
# and default admin/edit/view no longer grant OLM-aggregated operator CRs.
#
# OLM role name: <crd-name>-<version>-<admin|edit|view>
# Edit roles are required only for namespaced CRDs. Cluster-scoped edit roles
# are included when present.

# crd-name version scope(namespaced|cluster)
OWNED_CRDS=(
	"certificates.cert-manager.io v1 namespaced"
	"certificaterequests.cert-manager.io v1 namespaced"
	"issuers.cert-manager.io v1 namespaced"
	"challenges.acme.cert-manager.io v1 namespaced"
	"orders.acme.cert-manager.io v1 namespaced"
	"istiocsrs.operator.openshift.io v1alpha1 namespaced"
	"clusterissuers.cert-manager.io v1 cluster"
	"certmanagers.operator.openshift.io v1alpha1 cluster"
	"approverpolicymanagers.operator.openshift.io v1alpha1 cluster"
	"http01proxies.operator.openshift.io v1alpha1 cluster"
	"trustmanagers.operator.openshift.io v1alpha1 cluster"
	"bundles.trust.cert-manager.io v1alpha1 cluster"
	"certificaterequestpolicies.policy.cert-manager.io v1alpha1 cluster"
)

# group|resource pairs that OLM aggregated into default admin/edit/view.
# Do not include Certificates, Issuers, Challenges, or Orders: those stay on
# default roles via cert-manager-edit/view (rbac.authorization.k8s.io/aggregate-to-*).
# operator.openshift.io is shared with the platform, so match resource names.
AGGREGATED_RULES=(
	"cert-manager.io|clusterissuers"
	"operator.openshift.io|istiocsrs"
	"operator.openshift.io|certmanagers"
	"operator.openshift.io|approverpolicymanagers"
	"operator.openshift.io|http01proxies"
	"operator.openshift.io|trustmanagers"
	"trust.cert-manager.io|bundles"
	"policy.cert-manager.io|certificaterequestpolicies"
)

# can-i targets: role|verb|resource.group (pipe-delimited so resource names stay intact)
CAN_I_CHECKS=(
	"edit|create|istiocsrs.operator.openshift.io"
	"edit|get|istiocsrs.operator.openshift.io"
	"view|get|istiocsrs.operator.openshift.io"
	"view|list|istiocsrs.operator.openshift.io"
	"view|get|certmanagers.operator.openshift.io"
	"view|get|clusterissuers.cert-manager.io"
)

# Returns 0 when ClusterRole $1 has no rule matching group|resource.
clusterrole_lacks_rule() {
	local clusterrole=$1
	local group=$2
	local resource=$3
	local matched
	matched=$(oc get clusterrole "${clusterrole}" -o jsonpath='{range .rules[*]}{.apiGroups}{"|"}{.resources}{"\n"}{end}' \
		| grep -F "${group}" | grep -F "${resource}" || true)
	if [[ -n "${matched}" ]]; then
		echo "FAIL ClusterRole/${clusterrole}: still has ${group}/${resource} rules:"
		echo "${matched}" | sed 's/^/  /'
		return 1
	fi
	echo "OK ClusterRole/${clusterrole}: no ${group}/${resource} rules"
	return 0
}

verify_default_roles_deny_cert_manager_access() {
	local check_ns="cmo-olm-agg-check"
	local sa_edit="tenant-edit"
	local sa_view="tenant-view"
	local as_edit="system:serviceaccount:${check_ns}:${sa_edit}"
	local as_view="system:serviceaccount:${check_ns}:${sa_view}"

	echo "Verifying default admin/edit/view ClusterRoles no longer include OLM-aggregated operator CR rules"
	local aggregated entry group resource
	for aggregated in admin edit view; do
		for entry in "${AGGREGATED_RULES[@]}"; do
			group="${entry%%|*}"
			resource="${entry#*|}"
			# Edit is namespace-scoped; cluster-scoped CRs are not aggregated into edit.
			if [[ "${aggregated}" == "edit" && "${resource}" != "istiocsrs" ]]; then
				continue
			fi
			if ! clusterrole_lacks_rule "${aggregated}" "${group}" "${resource}"; then
				return 1
			fi
		done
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

	echo "Waiting for edit/view bindings to deny OLM-aggregated operator CR access"
	local i remaining verb result as_user role_name rest
	for i in $(seq 1 30); do
		remaining=0
		echo "--- can-i attempt ${i}/30 ---"
		for entry in "${CAN_I_CHECKS[@]}"; do
			role_name="${entry%%|*}"
			rest="${entry#*|}"
			verb="${rest%%|*}"
			resource="${rest#*|}"
			if [[ "${role_name}" == "edit" ]]; then
				as_user="${as_edit}"
			else
				as_user="${as_view}"
			fi
			# oc auth can-i prints "no" and exits 1 on deny. Do not append another
			# "no" via || echo, or a deny becomes "no\nno" and falsely fails.
			result=$(oc auth can-i "${verb}" "${resource}" --as="${as_user}" -n "${check_ns}" 2>/dev/null || true)
			result=$(echo -n "${result}" | tr -d '[:space:]')
			if [[ "${result}" != "no" ]]; then
				echo "FAIL role=${role_name} as=${as_user} can-i ${verb} ${resource}: got '${result}', expected 'no'"
				remaining=$((remaining + 1))
			else
				echo "OK role=${role_name} as=${as_user} can-i ${verb} ${resource}: no"
			fi
		done
		if [[ "${remaining}" -eq 0 ]]; then
			echo "Default edit/view bindings deny OLM-aggregated operator CR access"
			oc delete namespace "${check_ns}" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
			return 0
		fi
		echo "${remaining} can-i check(s) still allowed; retrying in 2s (aggregation reconcile may lag)"
		sleep 2
	done

	echo "ERROR: default edit/view still allow OLM-aggregated operator CR access after roleAggregation.disable"
	oc delete namespace "${check_ns}" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
	return 1
}

# Prints role:label_key lines for owned CRDs. Edit is required for namespaced
# CRDs and included for cluster-scoped CRDs only when the ClusterRole exists.
owned_role_entries() {
	local spec name version scope suffix role
	for spec in "${OWNED_CRDS[@]}"; do
		name="${spec%% *}"
		version="${spec#* }"
		version="${version%% *}"
		scope="${spec##* }"
		for suffix in admin edit view; do
			if [[ "${scope}" == "cluster" && "${suffix}" == "edit" ]]; then
				role="${name}-${version}-edit"
				if ! oc get clusterrole "${role}" >/dev/null 2>&1; then
					continue
				fi
			fi
			printf '%s-%s-%s:aggregate-to-%s\n' "${name}" "${version}" "${suffix}" "${suffix}"
		done
	done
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

	local -a roles=()
	local entry role label_key
	while IFS= read -r entry; do
		roles+=("${entry}")
	done < <(owned_role_entries)

	echo "Checking that cert-manager owned-CRD admin/edit/view ClusterRoles exist"
	for entry in "${roles[@]}"; do
		role="${entry%%:*}"
		if ! oc get clusterrole "${role}" >/dev/null 2>&1; then
			echo "ERROR: expected ClusterRole ${role} not found (operator CSV owned-CRD roles should exist after install)"
			return 1
		fi
		echo "found ClusterRole/${role}"
	done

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
				echo "FAIL ClusterRole/${role}: still has olm.opgroup.permissions/${label_key}=${label} labels=${labels}"
				remaining=$((remaining + 1))
			else
				echo "OK ClusterRole/${role}: olm.opgroup.permissions/${label_key} absent labels=${labels}"
			fi
		done
		if [[ "${remaining}" -eq 0 ]]; then
			echo "All owned-CRD admin/edit/view aggregation labels cleared"
			if ! verify_default_roles_deny_cert_manager_access; then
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
