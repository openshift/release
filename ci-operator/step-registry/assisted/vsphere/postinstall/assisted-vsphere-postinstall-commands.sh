#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ vsphere assisted test-infra post-install ************"
source "${SHARED_DIR}"/platform-conf.sh

# Debug
export KUBECONFIG=${SHARED_DIR}/kubeconfig

/usr/local/bin/fix_uid.sh
ssh -F "${SHARED_DIR}/ssh_config" "root@ci_machine" "find \${KUBECONFIG} -type f -exec cat {} \;" > "${KUBECONFIG}"
oc get nodes

# Backup
echo "Getting vsphere-creds and cloud-provider-config"
oc get secret vsphere-creds -o yaml -n kube-system > vsphere-creds.yaml
oc get cm cloud-provider-config -o yaml -n openshift-config > cloud-provider-config.yaml


version=$(oc version | grep -oE 'Server Version: ([0-9]+\.[0-9]+)' | sed 's/Server Version: //')
ocp_major="${version%%.*}"

# Since paths are being created below get the basename of each vCenter object if provided full path
bn_vsphere_datacenter=$(basename "${VSPHERE_DATACENTER}")
bn_vsphere_cluster=$(basename "${VSPHERE_CLUSTER}")
bn_vsphere_datastore=$(basename "${VSPHERE_DATASTORE}")
bn_vsphere_network=$(basename "${VSPHERE_NETWORK}")
bn_vsphere_folder=$(basename "${VSPHERE_FOLDER}")

echo "vCenter=${VSPHERE_VCENTER} datacenter=${bn_vsphere_datacenter} cluster=${VSPHERE_CLUSTER} datastore=${bn_vsphere_datastore} network=${bn_vsphere_network} folder=${VSPHERE_FOLDER}"

# The assisted installer boots the cluster from placeholders; replace them with
# the real values the job leased. Everything below keeps Infrastructure, the
# cloud provider config and the vSphere credentials consistent with each other:
# the vSphere CSI driver operator derives its credential key name from
# Infrastructure and resolves the host name from openshift-config/cloud-provider-config,
# so a mismatch in either place leaves storage Degraded and the registry PVC unbound.

# 1. Credentials: the CCO copies this root secret into downstream secrets
#    (vmware-vsphere-cloud-credentials in openshift-cluster-csi-drivers, ...).
#    The key name is derived from the vCenter server listed in the Infrastructure
#    resource, which the assisted installer seeds with the placeholder value, so
#    both key styles are published: the real vCenter and the placeholder alias
#    that Infrastructure still refers to.
echo "Replacing vsphere-creds with real credentials"
cat <<EOF | oc replace -f -
apiVersion: v1
kind: Secret
metadata:
  annotations:
    cloudcredential.openshift.io/mode: passthrough
  name: vsphere-creds
  namespace: kube-system
type: Opaque
stringData:
  "${VSPHERE_VCENTER}.username": "${VSPHERE_USERNAME}"
  "${VSPHERE_VCENTER}.password": "${VSPHERE_PASSWORD}"
  "vcenterplaceholder.username": "${VSPHERE_USERNAME}"
  "vcenterplaceholder.password": "${VSPHERE_PASSWORD}"
EOF

if [[ "${ocp_major}" -lt 5 ]]; then
  # Legacy path: OCP 4.x accepts a vCenter name change in a single update and
  # needs the kube-controller-manager bumped to re-read the cloud config.
  oc patch kubecontrollermanager cluster -p='{"spec": {"forceRedeploymentReason": "recovery-'"$( date --rfc-3339=ns )"'"}}' --type=merge

  CLOUD_CONFIG="cloud-provider-config.yaml"

  oc get cm cloud-provider-config -o yaml -n openshift-config > ${CLOUD_CONFIG}

  cat ${CLOUD_CONFIG}

  sed -i -e "s/vcenterplaceholder/${VSPHERE_VCENTER}/g" \
         -e "s/datacenterplaceholder/${bn_vsphere_datacenter}/g" \
         -e "s/clusterplaceholder\/\/Resources/${bn_vsphere_cluster}\/Resources/g" \
         -e "s/clusterplaceholder/${bn_vsphere_cluster}/g" \
         -e "s/defaultdatastoreplaceholder/${bn_vsphere_datastore}/g" \
         -e "s/networkplaceholder/${bn_vsphere_network}/g" \
         -e "s/folderplaceholder/${bn_vsphere_folder}/g" ${CLOUD_CONFIG}

  cat ${CLOUD_CONFIG}
  echo "Applying changes on cloud-provider-config"
  oc apply -f ${CLOUD_CONFIG}

  oc get infrastructures.config.openshift.io cluster -o yaml > infrastructures.config.openshift.io.yaml
  sed -i -e "s/vcenterplaceholder/${VSPHERE_VCENTER}/g" \
         -e "s/datacenterplaceholder/${bn_vsphere_datacenter}/g" \
         -e "s/clusterplaceholder\/\/Resources/${bn_vsphere_cluster}\/Resources/g" \
         -e "s/clusterplaceholder/${bn_vsphere_cluster}/g" \
         -e "s/defaultdatastoreplaceholder/${bn_vsphere_datastore}/g" \
         -e "s/networkplaceholder/${bn_vsphere_network}/g" \
         -e "s/folderplaceholder/${bn_vsphere_folder}/g" infrastructures.config.openshift.io.yaml
  oc apply -f infrastructures.config.openshift.io.yaml --overwrite=true
else
  # OCP 5.x: leave the Infrastructure resource alone.
  #
  # Renaming a vCenter there is not expressible as a supported update: replacing
  # the entry is rejected as an add+remove ("Cannot add and remove vCenters at
  # the same time"), an empty list is rejected by MinItems, add-only/remove-only
  # phases leave two vCenters behind if the second phase fails, and every one of
  # those updates is additionally gated by the
  # vsphere-failure-domain-in-use-by-{cpms,machine,machineset} admission policies,
  # which fail closed when their paramKind (ControlPlaneMachineSet) is not yet
  # served by the cluster - which is the case minutes after an assisted install.
  #
  # The vSphere CSI driver operator only needs the placeholder entry to resolve to
  # the real vCenter. It derives the credential key from the Infrastructure server
  # name (unchanged: vcenterplaceholder) and looks the host name up in
  # openshift-config/cloud-provider-config, so publishing the real host name under
  # that key is enough for storage to come up without touching Infrastructure.
  echo "OCP ${version}: keeping Infrastructure as installed; aligning cloud-provider-config"
  echo "Infrastructure vCenter (unchanged): $(oc get infrastructure cluster -o jsonpath='{.spec.platformSpec.vsphere.vcenters[0].server}')"

  # The vSphere CSI driver operator reads openshift-config/cloud-provider-config
  # directly and resolves the vCenter host name from it. CCCMO only derives its
  # own copy (openshift-cloud-controller-manager/cloud-conf) from Infrastructure
  # and never rewrites this ConfigMap, so it has to be corrected here as well.
  # Only the values change - the vcenter key keeps the name Infrastructure uses.
  echo "Remediating cloud-provider-config from the leased vSphere values"
  CLOUD_CONFIG="cloud-provider-config.yaml"
  oc get cm cloud-provider-config -o yaml -n openshift-config > ${CLOUD_CONFIG}
  if grep -q "vcenterplaceholder" ${CLOUD_CONFIG}; then
    sed -i -e "s/server: vcenterplaceholder/server: ${VSPHERE_VCENTER}/g" \
           -e "s/- datacenterplaceholder/- ${bn_vsphere_datacenter}/g" ${CLOUD_CONFIG}
    echo "Applying remediated cloud-provider-config"
    oc apply -f ${CLOUD_CONFIG}
  else
    echo "cloud-provider-config already carries real vCenter values, leaving it alone"
  fi
  echo "cloud-provider-config vCenter map:"
  oc get cm cloud-provider-config -o jsonpath='{.data.config}' -n openshift-config | sed -n '/vcenter:/,$p'
fi

# Taint the nodes with the uninitialized taint so the cloud provider re-initialises
# them. The cluster-autoscaler-operator rejects node updates while its infra config
# cache is resynchronising after the credential/config writes above, so retry
# instead of failing the step on a transient
# "ManagedNode infra config cache not synchronized".
nodes=$(oc get nodes -o wide | awk '{print $1}' | tail -n +2)
for NODE in $nodes; do
  tainted=false
  for attempt in $(seq 1 12); do
    if oc adm taint node "$NODE" node.cloudprovider.kubernetes.io/uninitialized=true:NoSchedule 2>/tmp/taint.err; then
      tainted=true
      break
    fi
    echo "  taint ${NODE} attempt ${attempt}/12 failed: $(cat /tmp/taint.err)"
    sleep 10s
  done
  if [ "${tainted}" != true ]; then
    echo "ERROR: could not taint ${NODE} after 12 attempts"
    exit 1
  fi
done

oc patch clusterversion version --type json -p '[{"op": "remove", "path": "/spec/channel"}]' \
  || echo "WARNING: could not remove /spec/channel (already absent?)"

report_vsphere_operator_state() {
  echo "----- clusteroperator state -----"
  oc get clusteroperators.config.openshift.io storage cloud-controller-manager image-registry \
    -o custom-columns='NAME:.metadata.name,AVAILABLE:.status.conditions[?(@.type=="Available")].status,DEGRADED:.status.conditions[?(@.type=="Degraded")].status,MESSAGE:.status.conditions[?(@.type=="Degraded")].message' || true
  echo "----- infrastructure vcenter -----"
  oc get infrastructure cluster -o jsonpath='{.spec.platformSpec.vsphere.vcenters}' || true
  echo
  echo "----- csi credential keys -----"
  oc get secret vmware-vsphere-cloud-credentials -n openshift-cluster-csi-drivers \
    -o go-template='{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}' 2>/dev/null || true
  echo "----- vsphere csi driver operand -----"
  oc get clustercsidrivers.operator.openshift.io -o custom-columns='NAME:.metadata.name,PHASE:.status.phase' 2>/dev/null || true
}

if [[ "${ocp_major}" -ge 5 ]]; then
  # storage is the operator that has to come back for this workflow to proceed:
  # the registry PVC cannot bind until the vSphere CSI driver is enabled, and the
  # driver stays disabled while it cannot resolve the vCenter from the values
  # corrected above. Wait for it explicitly and bounded, so a persistent problem
  # fails here with the reason instead of surfacing as an unrelated timeout later.
  echo "Waiting up to 15m for the storage operator to clear Degraded"
  converged=false
  for i in $(seq 1 90); do
    if oc wait clusteroperator storage \
        --for='condition=Available=True' --for='condition=Degraded=False' \
        --timeout=20s >/dev/null 2>&1; then
      converged=true
      break
    fi
    if (( i % 6 == 0 )); then
      echo "  storage not converged (${i}/90):"
      oc get clusteroperators.config.openshift.io storage cloud-controller-manager \
        -o custom-columns='NAME:.metadata.name,AVAILABLE:.status.conditions[?(@.type=="Available")].status,DEGRADED:.status.conditions[?(@.type=="Degraded")].status' || true
    fi
    sleep 10s
  done
  if [ "${converged}" != true ]; then
    echo "ERROR: storage did not converge after 15m"
    report_vsphere_operator_state
    exit 1
  fi
  echo "$(date --rfc-3339=seconds) storage converged"

  # Reported, not enforced: an assisted cluster can run with the external cloud
  # controller manager unhappy about the placeholder vCenter while storage and the
  # registry are healthy, and failing here would hide that distinction.
  oc get clusteroperators.config.openshift.io cloud-controller-manager \
    -o custom-columns='NAME:.metadata.name,AVAILABLE:.status.conditions[?(@.type=="Available")].status,DEGRADED:.status.conditions[?(@.type=="Degraded")].status,MESSAGE:.status.conditions[?(@.type=="Degraded")].message' || true
else
  until \
    oc wait --all=true clusteroperator --for='condition=Available=True' >/dev/null && \
    oc wait --all=true clusteroperator --for='condition=Progressing=False' >/dev/null && \
    oc wait --all=true clusteroperator --for='condition=Degraded=False' >/dev/null;  do
      echo "$(date --rfc-3339=seconds) Clusteroperators not yet ready"
      sleep 1s
  done
fi
