#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Provisions a nested vCenter environment by creating a NestedEnvironment CR on
# the build farm and waiting for it to become Ready. The persistent controller
# (github.com/jcpowermac/nested-provisioner) does the provisioning; this step
# only creates the object and rewrites install-config.yaml, replacing the
# Ansible provisioner (openshift-eng/nested-ova-ansible).
#
# Runs on upi-installer: oc, jq and yq-go. The CRD, the controller and the
# hosting-vCenter credential Secret must already exist in the
# vsphere-infra-helpers namespace (applied by GitOps, not by this step).

if [[ "${CLUSTER_PROFILE_NAME:-}" != "vsphere-elastic" ]]; then
  echo "using legacy sibling of this step"
  exit 0
fi

if [[ -z "${LEASED_RESOURCE:-}" ]]; then
  echo "Failed to acquire lease"
  exit 1
fi

# The same kubeconfig the lease steps use: in-cluster SA credentials for the
# build farm.
export KUBECONFIG="${SA_KUBECONFIG:-/var/run/vault/vsphere-ibmcloud-ci/vsphere-capacity-manager-kubeconfig}"

# vcenter_username/vcenter_password authenticate the NESTED vCenter the
# controller creates (guestinfo.cis.vmdir.password) and are written into
# install-config.yaml. They double as the hosting vCenter credentials, which is
# what the operator's credential Secret in the cluster holds a copy of.
# shellcheck source=/dev/null
source "/var/run/vault/vsphere-ibmcloud-ci/nested-secrets.sh"

export HOME="${HOME:-/tmp/home}"
export XDG_RUNTIME_DIR="${HOME}/run"
mkdir -p "${XDG_RUNTIME_DIR}"

NS="vsphere-infra-helpers"
CLUSTER_NAME="${NAMESPACE}-${UNIQUE_HASH}"

# The lease is the whole truth about placement.
lease_server=$(jq -r '.status.server' "${SHARED_DIR}/LEASE_single.json")
lease_datacenter=$(jq -r '.status.topology.datacenter' "${SHARED_DIR}/LEASE_single.json")
lease_cluster=$(jq -r '.status.topology.computeCluster' "${SHARED_DIR}/LEASE_single.json")
lease_datastore=$(jq -r '.status.topology.datastore' "${SHARED_DIR}/LEASE_single.json")
lease_network=$(jq -r '.status.topology.networks[0]' "${SHARED_DIR}/LEASE_single.json")
lease_vcpus=$(jq -r '.spec.vcpus' "${SHARED_DIR}/LEASE_single.json")
lease_memory_gib=$(jq -r '.spec.memory' "${SHARED_DIR}/LEASE_single.json")
if [[ -z "${lease_server}" || "${lease_server}" == "null" || -z "${lease_network}" || "${lease_network}" == "null" ]]; then
  echo "LEASE_single.json is missing status.server or status.topology.networks[0]"
  exit 1
fi

# One network name, used in both places that must agree: the operator names its
# nested portgroups after spec.failureDomains[].networks, and the installer's
# failure domains must reference a network that exists in the nested vCenter.
# The leased network arrives as a path; its basename is the name.
lease_network_name=$(basename "${lease_network}")

# The nested inventory (failure domains, their datacenters, clusters and
# networks) was fixed by the earlier ipi-conf-vsphere-nested-{zones,host-groups}
# step into nested-ansible-platform.yaml; the operator creates that inventory
# inside the nested vCenter it deploys.
PLATFORM="${SHARED_DIR}/nested-ansible-platform.yaml"
mapfile -t zones < <(yq-go r "${PLATFORM}" 'platform.vsphere.failureDomains[*].name')
if [[ ${#zones[@]} -eq 0 ]]; then
  echo "no failure domains in ${PLATFORM}; did ipi-conf-vsphere-nested-zones (or -host-groups) run first?"
  exit 1
fi

# The shared datastore every failure domain installs against: the export the
# Ansible mounted (group_vars/all.yml vc_nfs_shares), with its current server.
NFS_SERVER="${NFS_SERVER:-fsf-dal1003h-fz.adn.networklayer.com}"
NFS_PATH="${NFS_PATH:-/DSW02SEV2284482_22/data01}"
NFS_TYPE="${NFS_TYPE:-nfs41}"

# The lease's capacity is divided over the hosts, as the Ansible did.
HOSTS="${HOSTS:-1}"
if (( HOSTS < ${#zones[@]} )); then
  echo "HOSTS=${HOSTS} cannot cover ${#zones[@]} failure domains; every failure domain needs at least one host"
  exit 1
fi
host_cpus=$(( lease_vcpus / HOSTS ))
host_memory_mib=$(( lease_memory_gib * 1024 / HOSTS ))
if [[ "${host_cpus}" -lt 1 || "${host_memory_mib}" -lt 2048 ]]; then
  echo "lease capacity (${lease_vcpus} vCPUs, ${lease_memory_gib} GiB) is too small for ${HOSTS} host(s)"
  exit 1
fi
DISKGB="${DISKGB:-1024}"

# Media, from the Ansible's group_vars/all.yml vc_assets. The OVA host is the
# one the Ansible downloaded from (httpova).
case "${VCENTER_VERSION:-8}" in
  7)
    ESXI_OVA="Nested_ESXi7.0u3q_Appliance_Template_v1.ova"
    VCENTER_OVA="VMware-vCenter-Server-Appliance-7.0.3.01400-21477706_OVF10.ova"
    ESXI_VERSION="7.0u3q"
    VCENTER_VERSION_STRING="7.0.3"
    ;;
  8)
    ESXI_OVA="Nested_ESXi8.0u2c_Appliance_Template_v1.ova"
    VCENTER_OVA="VMware-vCenter-Server-Appliance-8.0.2.00100-22617221_OVF10.ova"
    ESXI_VERSION="8.0u2c"
    VCENTER_VERSION_STRING="8.0.2"
    ;;
  *)
    echo "unsupported VCENTER_VERSION '${VCENTER_VERSION}', valid options are 7 or 8"
    exit 1
    ;;
esac
OVA_HOST="10.93.245.232:8080"

# Hosts are spread round-robin over the failure domains; a host's name is
# <CLUSTER_NAME>-<index>, which is also the VM name teardown deletes by.
hosts_block=""
for i in $(seq 1 "${HOSTS}"); do
  zone="${zones[$(( (i - 1) % ${#zones[@]} ))]}"
  hosts_block="${hosts_block}    - name: ${CLUSTER_NAME}-${i}
      failureDomain: ${zone}
"
done

fd_block=""
for i in "${!zones[@]}"; do
  fd_dc=$(yq-go r "${PLATFORM}" "platform.vsphere.failureDomains[${i}].topology.datacenter")
  # computeCluster is an inventory path (/dc/host/cluster); the CR takes the name.
  fd_cluster=$(basename "$(yq-go r "${PLATFORM}" "platform.vsphere.failureDomains[${i}].topology.computeCluster")")
  fd_block="${fd_block}  - name: ${zones[${i}]}
    datacenter: ${fd_dc}
    cluster: ${fd_cluster}
    networks:
      - ${lease_network_name}
"
done

# oc apply, not create: a retried step run must adopt the object its earlier
# run created instead of failing on it.
cat <<EOF | oc apply -f -
apiVersion: nested.openshift.io/v1alpha1
kind: NestedEnvironment
metadata:
  name: ${CLUSTER_NAME}
  namespace: ${NS}
  labels:
    nested.openshift.io/owner: ${CLUSTER_NAME}
    nested.openshift.io/job-namespace: ${NAMESPACE}
    boskos-lease-group: ${LEASED_RESOURCE}
spec:
  deploymentTarget:
    server: ${lease_server}
    datacenter: ${lease_datacenter}
    computeCluster: ${lease_cluster}
    datastore: ${lease_datastore}
    networks:
      - ${lease_network_name}
  credentialsSecret:
    name: ${NESTED_ENV_CREDENTIALS_SECRET:-nested-vcenter}
  lease:
    name: ${LEASED_RESOURCE}
  media:
    esxi:
      ovfURL: http://${OVA_HOST}/${ESXI_OVA}
      version: "${ESXI_VERSION}"
    vcenter:
      ovfURL: http://${OVA_HOST}/${VCENTER_OVA}
      version: "${VCENTER_VERSION_STRING}"
  sizing:
    cpus: ${host_cpus}
    memoryMiB: ${host_memory_mib}
    diskGiB: ${DISKGB}
  datastoreSharing: Shared
  sharedDatastore:
    nfs:
      server: ${NFS_SERVER}
      path: ${NFS_PATH}
      type: "${NFS_TYPE}"
      access: ReadWrite
  hosts:
${hosts_block}  failureDomains:
${fd_block}
EOF

# Wait for Ready, giving the controller its own budget plus a margin, and keep
# the object and the events as artifacts when it fails.
if ! oc wait --for=condition=Ready "nestedenv/${CLUSTER_NAME}" -n "${NS}" \
  --timeout="$(( $(oc get nestedenv "${CLUSTER_NAME}" -n "${NS}" -o jsonpath='{.spec.timeoutSeconds}') + 600 ))s"; then
  oc get nestedenv "${CLUSTER_NAME}" -n "${NS}" -o yaml > "${ARTIFACT_DIR}/nestedenv.yaml" || true
  oc get events -n "${NS}" --sort-by=.lastTimestamp > "${ARTIFACT_DIR}/events.txt" || true
  echo "NestedEnvironment ${CLUSTER_NAME} did not become Ready; see nestedenv.yaml and events.txt in the artifacts"
  exit 1
fi
oc get nestedenv "${CLUSTER_NAME}" -n "${NS}" -o yaml > "${ARTIFACT_DIR}/nestedenv.yaml"

CR_JSON=$(oc get nestedenv "${CLUSTER_NAME}" -n "${NS}" -o json)
nested_vcenter_ip=$(jq -r '.status.vcenter.address' <<< "${CR_JSON}")

# The CA bundle the installer must trust for the nested vCenter, served by the
# appliance and published by the controller in status.
jq -r '.status.vcenter.caCert' <<< "${CR_JSON}" > "${SHARED_DIR}/additional_ca_cert.pem"

# The installer dials the nested vCenter by a PTR record of its IP; the same
# shape the Ansible produced.
ip_ptr() {
  local IFS='.'
  read -r a b c d <<< "$1"
  echo "${d}-${c}-${b}-${a}.in-addr.arpa"
}
ptr_record=$(ip_ptr "${nested_vcenter_ip}")

# Replace the outer platform wholesale: this cluster installs against the
# nested inventory, so nothing of the outer vCenter's platform survives.
CONFIG="${SHARED_DIR}/install-config.yaml"
yq-go d -i "${CONFIG}" 'platform'
cat "${PLATFORM}" >> "${CONFIG}"

mapfile -t vcenters < <(yq-go r "${CONFIG}" 'platform.vsphere.vcenters[*].server')
for i in "${!vcenters[@]}"; do
  yq-go w -i "${CONFIG}" "platform.vsphere.vcenters[${i}].server" "${ptr_record}"
  yq-go w -i "${CONFIG}" "platform.vsphere.vcenters[${i}].user" "administrator@vsphere.local"
  yq-go w -i "${CONFIG}" "platform.vsphere.vcenters[${i}].password" "${vcenter_password}"
done

mapfile -t failure_domains < <(yq-go r "${CONFIG}" 'platform.vsphere.failureDomains[*].server')
for i in "${!failure_domains[@]}"; do
  yq-go w -i "${CONFIG}" "platform.vsphere.failureDomains[${i}].server" "${ptr_record}"
  # The same network name the CR gave the nested portgroups: the operator
  # names them from spec.failureDomains[].networks.
  yq-go w -i "${CONFIG}" "platform.vsphere.failureDomains[${i}].topology.networks[0]" "${lease_network_name}"
done

# Datastores: shared leaves the platform file's datastore (dsnested, the NFS
# share the Ansible mounted and the operator does not create yet); dedicated
# points each failure domain at the VMFS datastore of its first host, which the
# operator does create.
shared_datastore="${USING_NESTED_SHARED_DATASTORE:-true}"
if [[ "${shared_datastore,,}" != "true" ]]; then
  host_ip() {
    jq -r --arg name "$1" '.status.objects[] | select(.kind == "VirtualMachine" and .name == $name) | .address' <<< "${CR_JSON}"
  }
  for i in "${!failure_domains[@]}"; do
    fd_dc=$(yq-go r "${CONFIG}" "platform.vsphere.failureDomains[${i}].topology.datacenter")
    # Round-robin placement makes host <zone>+1 the first host of that zone.
    ip=$(host_ip "${CLUSTER_NAME}-$(( i + 1 ))")
    if [[ -z "${ip}" || "${ip}" == "null" ]]; then
      echo "no address reported for host ${CLUSTER_NAME}-$(( i + 1 )); cannot derive the datastore path for failure domain ${zones[${i}]}"
      exit 1
    fi
    yq-go w -i "${CONFIG}" "platform.vsphere.failureDomains[${i}].topology.datastore" "/${fd_dc}/datastore/Datastore-${ip}"
  done
fi

# The shared case points every failure domain at the mounted NFS datastore:
# the operator names it after the export path's last component.
if [[ "${shared_datastore,,}" == "true" ]]; then
  for i in "${!failure_domains[@]}"; do
    fd_dc=$(yq-go r "${CONFIG}" "platform.vsphere.failureDomains[${i}].topology.datacenter")
    yq-go w -i "${CONFIG}" "platform.vsphere.failureDomains[${i}].topology.datastore" \
      "/${fd_dc}/datastore/$(basename "${NFS_PATH}")"
  done
fi

mapfile -t vips < "${SHARED_DIR}/vips.txt"
yq-go w -i "${CONFIG}" 'platform.vsphere.apiVIP' "${vips[0]}"
if [[ "${#vips[@]}" -eq 1 ]]; then
  yq-go w -i "${CONFIG}" 'platform.vsphere.ingressVIP' "${vips[0]}"
else
  yq-go w -i "${CONFIG}" 'platform.vsphere.ingressVIP' "${vips[1]}"
fi

echo "provisioned NestedEnvironment ${CLUSTER_NAME}: nested vCenter ${nested_vcenter_ip} (${ptr_record})"
