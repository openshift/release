#!/bin/bash
set -o nounset
set -o errexit
set -o pipefail

: "${KUBECONFIG:?The test cluster kubeconfig must be provided by ci-operator}"

# Cluster-pool jobs receive a cluster-admin kubeconfig from ci-operator.  Do
# not replace it with SHARED_DIR/kubeconfig: for custom cluster-pool
# workflows that file can contain the build pod's service-account kubeconfig.
# ACM installation needs cluster-wide access (including CRDs and the MCH
# pull-secret), so fall back to the cluster-claim kubeadmin credentials when
# the supplied kubeconfig is not privileged enough.
acm_admin_kubeconfig=""
cleanup_acm_admin_kubeconfig() {
  if [[ -n "${acm_admin_kubeconfig}" ]]; then
    rm -f "${acm_admin_kubeconfig}"
  fi
}

if [[ "$(oc auth can-i get clusteroperators.config.openshift.io 2>/dev/null || true)" != "yes" ]]; then
  if [[ -z "${KUBEADMIN_PASSWORD_FILE:-}" || ! -r "${KUBEADMIN_PASSWORD_FILE}" ]]; then
    echo "The supplied kubeconfig is not cluster-admin and no kubeadmin password is available" >&2
    exit 1
  fi

  api_server="$(oc whoami --show-server)"
  acm_admin_kubeconfig="$(mktemp -t acm-mch-kubeconfig.XXXXXX)"
  # Do not echo or trace the kubeadmin password.
  oc login \
    --server="${api_server}" \
    --username=kubeadmin \
    --password="$(<"${KUBEADMIN_PASSWORD_FILE}")" \
    --insecure-skip-tls-verify=true \
    --kubeconfig="${acm_admin_kubeconfig}" \
    >/dev/null 2>&1
  export KUBECONFIG="${acm_admin_kubeconfig}"
fi

echo "ACM setup identity: $(oc whoami)"

if [[ -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
    source "${SHARED_DIR}/proxy-conf.sh"
fi

DEFAULT_OPERATOR_SOURCE="redhat-operators"
DEFAULT_OPERATOR_SOURCE_DISPLAY="Red Hat Operators"

namespaces_to_check=(
  "${MCH_NAMESPACE}"
  "multicluster-engine"
)

function get_failed_pods_by_name {
  oc get pods \
    -n ${1} \
    --field-selector=status.phase!=Running,status.phase!=Succeeded \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
}

function dump_multiclusterhub_pod_logs {
  echo
  echo "Dumping logs for failing PODs..."
  echo
  for ns in "${namespaces_to_check[@]}"; do
   for failed_pod_name in $(get_failed_pods_by_name ${ns}); do
     echo "Gathering '${failed_pod_name}' POD logs in the '${ns}' namespace..."
     echo
     set -x
     oc -n ${ns} describe pod/${failed_pod_name} > ${ARTIFACT_DIR}/${ns}_${failed_pod_name}.describe.txt
     oc -n ${ns} logs pods/$failed_pod_name > ${ARTIFACT_DIR}/${ns}_${failed_pod_name}.logs
     set +x
     echo
   done
  done
}

function show_multiclusterhub_related_objects {
  echo
  echo "### $(date) ###"
  echo
  set -x
  oc get clusterversions,node,mcp,co,operators || echo
  oc get subscriptions.operators.coreos.com -A || echo
  oc get ClusterManagementAddOn || echo
  oc get operator advanced-cluster-management.open-cluster-management -oyaml || echo
  oc get operator multicluster-engine.multicluster-engine -oyaml || echo
  oc -n ${MCH_NAMESPACE} get mch multiclusterhub -oyaml || echo
  set +x
  echo
  for ns in "${namespaces_to_check[@]}"; do
    echo
    echo "------ ${ns} namespace ------"
    echo
    set -x
    oc -n ${ns} get configmaps,secrets,all || echo
    set +x
  done
}

# Create the image pull secret for MCH when the target credentials allow it.
# Some Hive cluster claims intentionally give the CI service account limited
# namespace permissions and do not allow Secret creation in the MCH namespace.
# In that case, MCH uses the cluster-wide pull secret instead.
mch_pull_secret_file=""
mch_pull_secret_is_temporary=false
ci_pull_secret_file=/var/run/telcov10n/ztp-left-shifting/b64-pull-secret
cleanup_pull_secret() {
  if [[ "${mch_pull_secret_is_temporary}" == true && -n "${mch_pull_secret_file}" ]]; then
    rm -f "${mch_pull_secret_file}"
  fi
  cleanup_acm_admin_kubeconfig
}
trap cleanup_pull_secret EXIT

if [[ -n "${IMAGE_PULL_SECRET}" ]]; then
  if oc auth can-i create secrets -n "${MCH_NAMESPACE}" >/dev/null 2>&1; then
    if [[ -n "${CLUSTER_PROFILE_DIR:-}" && -r "${CLUSTER_PROFILE_DIR}/pull-secret" ]]; then
      mch_pull_secret_file="${CLUSTER_PROFILE_DIR}/pull-secret"
    elif [[ -r "${ci_pull_secret_file}" ]]; then
      mch_pull_secret_file="$(mktemp -t acm-mch-pull-secret.XXXXXX)"
      mch_pull_secret_is_temporary=true
      # Disable tracing while decoding credentials; never print their contents.
      [[ $- == *x* ]] && was_tracing=true || was_tracing=false
      set +x
      base64 --decode < "${ci_pull_secret_file}" > "${mch_pull_secret_file}"
      if [[ "${was_tracing}" == true ]]; then
        set -x
      fi
    else
      mch_pull_secret_file="$(mktemp -t acm-mch-pull-secret.XXXXXX)"
      mch_pull_secret_is_temporary=true
      oc -n openshift-config get secret/pull-secret \
        -o jsonpath='{.data.\.dockerconfigjson}' \
        | base64 --decode > "${mch_pull_secret_file}"
    fi

    if [[ ! -s "${mch_pull_secret_file}" ]]; then
      echo "Unable to obtain a pull secret for the MultiClusterHub" >&2
      exit 1
    fi

    oc create secret generic "${IMAGE_PULL_SECRET}" \
      -n "${MCH_NAMESPACE}" \
      --from-file=.dockerconfigjson="${mch_pull_secret_file}" \
      --type=kubernetes.io/dockerconfigjson
  else
    echo "Cannot create ${IMAGE_PULL_SECRET} in ${MCH_NAMESPACE}; using the cluster-wide pull secret"
    IMAGE_PULL_SECRET=""
  fi
else
  echo "No explicit MCH image pull secret requested; using the cluster-wide pull secret"
fi

image_pull_secret_spec=""
if [[ -n "${IMAGE_PULL_SECRET}" ]]; then
  image_pull_secret_spec="  imagePullSecret: ${IMAGE_PULL_SECRET}"
fi

annotations="annotations: {}"
if [ -n "${MCH_CATALOG_ANNOTATION}" ];then
  # Extract operator_source and operator_channel using the provided commands
  operator_name="multicluster-engine"

  # Prioritize the use of the default catalog
  operator_source=$(oc get packagemanifest | grep "${operator_name}.*${DEFAULT_OPERATOR_SOURCE_DISPLAY}" || echo)
  if [[ -n "${operator_source}" ]]; then
    operator_source="${DEFAULT_OPERATOR_SOURCE}" ;
  else
    operator_source=$(oc get packagemanifest ${operator_name} -ojsonpath='{.metadata.labels.catalog}' || echo)
    if [[ -z "${operator_source}" ]]; then
        echo "ERROR: '${operator_name}' packagemanifest not found in any available catalog"
        exit 1
    fi
  fi

  # 1. Check if "source": "!any" is found and substitute with "source": "${operator_source}"
  if [[ "$MCH_CATALOG_ANNOTATION" == *'"source": "!any"'* ]]; then
    MCH_CATALOG_ANNOTATION=${MCH_CATALOG_ANNOTATION//'"source": "!any"'/'"source": "'$operator_source'"'}
  # 2. Check if only "!any" (not within "source") is found and substitute with "${operator_source}"
  elif [[ "$MCH_CATALOG_ANNOTATION" == *'!any'* ]]; then
    MCH_CATALOG_ANNOTATION=${MCH_CATALOG_ANNOTATION//"!any"/"$operator_source"}
  else
    # To get current source value...
    # .. remove everything before "source": and after the value of source
    operator_source=${MCH_CATALOG_ANNOTATION#*\"source\": \"} # Remove the leading part
    operator_source=${operator_source%%\"*} # Remove the trailing part
  fi

  # 2. Check if "channel": "!default" is found and substitute with "channel": "${operator_channel}"
  if [[ "$MCH_CATALOG_ANNOTATION" == *'"channel": "!default"'* ]]; then
    operator_channel=$(oc get packagemanifest \
        -l catalog=${operator_source} \
        -ojsonpath='{.items[?(.metadata.name=="'${operator_name}'")].status.defaultChannel}')
    MCH_CATALOG_ANNOTATION=${MCH_CATALOG_ANNOTATION//'"channel": "!default"'/'"channel": "'$operator_channel'"'}
  fi

  annotations="annotations:
    installer.open-cluster-management.io/mce-subscription-spec: '${MCH_CATALOG_ANNOTATION}'"

  echo "Selecting '${MCH_CATALOG_ANNOTATION}' catalog for the '${operator_name}' packagemanifest"
fi

# The ACM CSV can report Succeeded before the MultiClusterHub API is
# discoverable. The job identity cannot read cluster-scoped CRDs directly, so
# use API discovery (the same mechanism oc apply uses) instead of `oc get crd`.
# This avoids treating an RBAC denial as a missing CRD while still preventing
# the apply from racing OLM's CRD registration.
mch_crd="multiclusterhubs.operator.open-cluster-management.io"
mch_crd_deadline=$((SECONDS + MCH_CRD_WAIT_TIMEOUT_SECONDS))
echo "Waiting for ${mch_crd} to be discoverable"
while ! oc api-resources --api-group=operator.open-cluster-management.io --no-headers 2>/dev/null | awk '$1 == "multiclusterhubs" { found=1 } END { exit !found }'; do
  if (( SECONDS >= mch_crd_deadline )); then
    echo "Timed out waiting for ${mch_crd} to be discoverable" >&2
    echo "Available operator.open-cluster-management.io resources:" >&2
    oc api-resources --api-group=operator.open-cluster-management.io >&2 || true
    show_multiclusterhub_related_objects
    dump_multiclusterhub_pod_logs
    exit 1
  fi
  sleep 5
done
echo "${mch_crd} is discoverable"

echo "Apply multiclusterhub"
# apply MultiClusterHub crd
oc apply -f - <<EOF
apiVersion: operator.open-cluster-management.io/v1
kind: MultiClusterHub
metadata:
  name: multiclusterhub
  namespace: ${MCH_NAMESPACE}
  ${annotations}
spec:
  availabilityConfig: ${MCH_AVAILABILITY_CONFIG}
${image_pull_secret_spec}
EOF

{
  sleep 10 ;
  set -x ;
  oc -n ${MCH_NAMESPACE} wait --for=jsonpath='{.status.phase}'=Running mch/multiclusterhub --timeout 30m ;

} || { \

  set +x ;
  show_multiclusterhub_related_objects ;
  dump_multiclusterhub_pod_logs ;
  echo "Error MCH failed to reach Running status in alloted time." ;
  exit 1 ;
}

set +x ;
acm_version=$(oc -n ${MCH_NAMESPACE} get mch multiclusterhub -o jsonpath='{.status.currentVersion}{"\n"}')
echo "Success! ACM ${acm_version} is Running"
