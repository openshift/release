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

# When using an external LB (UMLB), the kubeconfig API server URL resolves to
# an external DNS hostname that is not in the API server certificate SANs.
# Use --insecure-skip-tls-verify on oc commands in this step only; do not
# mutate the shared kubeconfig used by later steps.
if [ -f "${SHARED_DIR}/external_lb" ]; then
  echo "$(date -u --rfc-3339=seconds) - External LB detected. Checking cert SANs..."
  lb_ip=$(head -1 "${SHARED_DIR}/vips.txt" 2>/dev/null || echo "unknown")
  api_server_name="api.${CLUSTER_NAME:-unknown}.${BASE_DOMAIN:-vmc-ci.devcluster.openshift.com}"
  echo "  LB IP: ${lb_ip}"
  echo "  Expected API servername: ${api_server_name}"
  timeout 10 bash -c "echo | openssl s_client -connect ${lb_ip}:6443 -servername ${api_server_name} 2>/dev/null" \
    | openssl x509 -noout -text 2>/dev/null \
    | grep -A1 "Subject Alternative Name" || echo "  Could not extract cert SANs"
  echo "$(date -u --rfc-3339=seconds) - Using --insecure-skip-tls-verify for this step"
  oc() {
    command oc --insecure-skip-tls-verify "$@"
  }
fi

oc get nodes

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
#    Both key styles are published while Infrastructure transitions from
#    vcenterplaceholder to the real leased vCenter.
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

# 2. Cloud provider config: replace all placeholders with the leased vSphere values.
#    The vSphere CSI driver operator reads openshift-config/cloud-provider-config
#    and resolves the vCenter hostname from it. CCCMO rebuilds its own derived
#    config but does NOT update this source ConfigMap, so we must patch it ourselves.
CLOUD_CONFIG="cloud-provider-config.yaml"
oc get cm cloud-provider-config -o yaml -n openshift-config > "${CLOUD_CONFIG}"
sed -i -e "s/vcenterplaceholder/${VSPHERE_VCENTER}/g" \
       -e "s/datacenterplaceholder/${bn_vsphere_datacenter}/g" \
       -e "s/clusterplaceholder\/\/Resources/${bn_vsphere_cluster}\/Resources/g" \
       -e "s/clusterplaceholder/${bn_vsphere_cluster}/g" \
       -e "s/defaultdatastoreplaceholder/${bn_vsphere_datastore}/g" \
       -e "s/networkplaceholder/${bn_vsphere_network}/g" \
       -e "s/folderplaceholder/${bn_vsphere_folder}/g" "${CLOUD_CONFIG}"
echo "Applying changes on cloud-provider-config"
oc apply -f "${CLOUD_CONFIG}"

if [[ "${ocp_major}" -lt 5 ]]; then
  # Legacy path: OCP 4.x accepts a vCenter name change in a single update and
  # needs the kube-controller-manager bumped to re-read the cloud config.
  oc patch kubecontrollermanager cluster -p='{"spec": {"forceRedeploymentReason": "recovery-'"$( date --rfc-3339=ns )"'"}}' --type=merge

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
  # OCP 5.x: CRD CEL rules on Infrastructure forbid adding and removing a vCenter
  # in the same update ("Cannot add and remove vCenters at the same time") and
  # require every failureDomain.server to exist in vcenters. Update in two phases:
  #   Phase 1: append the real vCenter (keeping vcenterplaceholder) and update
  #            failureDomains to reference the real vCenter and topology.
  #   Phase 2: remove vcenterplaceholder from vcenters.
  # Retry each patch in case the vsphere-failure-domain-in-use-by-cpms VAP is
  # transiently syncing its ControlPlaneMachineSet paramKind informer.
  echo "OCP ${version}: updating Infrastructure in two phases"
  patch_infra_with_retry() {
    local label="$1"
    local payload="$2"
    local attempt
    for attempt in $(seq 1 12); do
      if oc patch infrastructure cluster --type=merge -p "${payload}" 2>/tmp/infra-patch.err; then
        return 0
      fi
      echo "  ${label} attempt ${attempt}/12 failed: $(cat /tmp/infra-patch.err)"
      sleep 10s
    done
    echo "ERROR: ${label} failed after 12 attempts"
    return 1
  }

  infra_json=$(oc get infrastructure cluster -o json)
  updated_fds=$(printf '%s' "${infra_json}" | jq -c '.spec.platformSpec.vsphere.failureDomains' \
    | sed -e "s/vcenterplaceholder/${VSPHERE_VCENTER}/g" \
          -e "s/datacenterplaceholder/${bn_vsphere_datacenter}/g" \
          -e "s/clusterplaceholder\/\/Resources/${bn_vsphere_cluster}\/Resources/g" \
          -e "s/clusterplaceholder/${bn_vsphere_cluster}/g" \
          -e "s/defaultdatastoreplaceholder/${bn_vsphere_datastore}/g" \
          -e "s/networkplaceholder/${bn_vsphere_network}/g" \
          -e "s/folderplaceholder/${bn_vsphere_folder}/g")

  phase1_vcenters=$(printf '%s' "${infra_json}" | jq -c \
    --arg vc "${VSPHERE_VCENTER}" \
    --arg dc "${bn_vsphere_datacenter}" \
    '.spec.platformSpec.vsphere.vcenters | if any(.[]; .server == $vc) then . else . + [{server: $vc, datacenters: [$dc]}] end')

  phase1_payload=$(jq -nc \
    --argjson vcenters "${phase1_vcenters}" \
    --argjson fds "${updated_fds}" \
    '{spec: {platformSpec: {vsphere: {vcenters: $vcenters, failureDomains: $fds}}}}')
  patch_infra_with_retry "Infrastructure phase 1 (add vCenter + update failureDomains)" "${phase1_payload}"

  # Wait for MCO to mirror Phase 1 into ControllerConfig/machine-config-controller
  # before removing vcenterplaceholder; ControllerConfig embeds Infrastructure and
  # enforces the same "Cannot add and remove vCenters at the same time" CEL rule.
  echo "Waiting up to 5m for ControllerConfig/machine-config-controller to sync ${VSPHERE_VCENTER}"
  cc_synced=false
  cc_deadline=$(( $(date +%s) + 300 ))
  while (( $(date +%s) < cc_deadline )); do
    cc_servers=$(oc get controllerconfig machine-config-controller \
      -o jsonpath='{.spec.infra.spec.platformSpec.vsphere.vcenters[*].server}' 2>/dev/null || true)
    if [[ " ${cc_servers} " == *" ${VSPHERE_VCENTER} "* ]]; then
      cc_synced=true
      echo "ControllerConfig synced vCenters: ${cc_servers}"
      break
    fi
    sleep 5s
  done
  if [ "${cc_synced}" != true ]; then
    echo "ERROR: ControllerConfig/machine-config-controller did not sync ${VSPHERE_VCENTER} within 5m (saw: ${cc_servers:-<empty>})"
    exit 1
  fi

  phase2_payload=$(jq -nc \
    --arg vc "${VSPHERE_VCENTER}" \
    --arg dc "${bn_vsphere_datacenter}" \
    '{spec: {platformSpec: {vsphere: {vcenters: [{server: $vc, datacenters: [$dc]}]}}}}')
  patch_infra_with_retry "Infrastructure phase 2 (remove vcenterplaceholder)" "${phase2_payload}"

  echo "Infrastructure vCenters after update: $(oc get infrastructure cluster -o jsonpath='{.spec.platformSpec.vsphere.vcenters}')"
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
  # the registry PVC cannot bind until the vSphere CSI driver is enabled and
  # creates a StorageClass. Require both storage CO health and a StorageClass so
  # a transient Degraded=False before CSI reconciles does not pass the gate.
  echo "Waiting up to 15m for the storage operator and a StorageClass"
  converged=false
  deadline=$(( $(date +%s) + 900 ))
  while (( $(date +%s) < deadline )); do
    # Two waits: oc wait only honours the last --for flag, and Available=False
    # with Degraded=False must not pass this gate.
    if oc wait clusteroperator storage \
         --for='condition=Available=True' --timeout=10s >/dev/null 2>&1 \
       && oc wait clusteroperator storage \
         --for='condition=Degraded=False' --timeout=10s >/dev/null 2>&1 \
       && [[ -n "$(oc get storageclass -o name 2>/dev/null)" ]]; then
      converged=true
      break
    fi
    echo "  storage not converged: $(date --rfc-3339=seconds)"
    oc get clusteroperators.config.openshift.io storage cloud-controller-manager \
      -o custom-columns='NAME:.metadata.name,AVAILABLE:.status.conditions[?(@.type=="Available")].status,DEGRADED:.status.conditions[?(@.type=="Degraded")].status' || true
    oc get storageclass || true
    sleep 10s
  done
  if [ "${converged}" != true ]; then
    echo "ERROR: storage did not converge within 15m"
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
