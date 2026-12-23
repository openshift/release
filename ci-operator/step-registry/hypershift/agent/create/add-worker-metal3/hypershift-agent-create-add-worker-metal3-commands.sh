#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

echo "************ add-worker metal3 command ************"

source "${SHARED_DIR}/packet-conf.sh"

CLUSTER_NAME="$(echo -n $PROW_JOB_ID|sha256sum|cut -c-20)"
HOSTED_CLUSTER_NS=$(oc get hostedcluster -A -o=jsonpath="{.items[?(@.metadata.name=='$CLUSTER_NAME')].metadata.namespace}")
if [[ ! "${HOSTED_CLUSTER_NS}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
  echo "Expected exactly one namespace for HostedCluster ${CLUSTER_NAME}." >&2
  exit 1
fi
if [[ -z ${AGENT_NAMESPACE} ]] ; then
  AGENT_NAMESPACE=${HOSTED_CLUSTER_NS}"-"${CLUSTER_NAME}
fi
resource_jira=${HYPERSHIFT_AGENT_RESOURCE_JIRA:-}
trace_job_id=none
if [[ -n "${resource_jira}" ]]; then
  [[ "${resource_jira}" =~ ^[A-Z]+-[0-9]+$ && "${PROW_JOB_ID}" =~ ^[[:alnum:]._-]+$ ]]
  trace_job_id=${PROW_JOB_ID}
fi

function gather() {
  set +e

  oc get InfraEnv -n ${AGENT_NAMESPACE} ${CLUSTER_NAME} -o yaml > "${ARTIFACT_DIR}/InfraEnv.yaml"
  oc get BareMetalHost -n ${AGENT_NAMESPACE} -o yaml > "${ARTIFACT_DIR}/extra_baremetalhosts.yaml"

  # Dump agent resources and their status
  oc get agent -n ${AGENT_NAMESPACE} -o yaml > "${ARTIFACT_DIR}/agents.yaml"
  oc get agent -n ${AGENT_NAMESPACE} -o wide > "${ARTIFACT_DIR}/agents-wide.txt"

  # Dump events for the agent namespace (BMH, Agent, InfraEnv events)
  oc get events -n ${AGENT_NAMESPACE} --sort-by='.lastTimestamp' > "${ARTIFACT_DIR}/agent-namespace-events.txt"

  # Dump NodePool status
  oc get nodepool -A -o yaml > "${ARTIFACT_DIR}/nodepools.yaml"

  # Dump HostedCluster status
  oc get hostedcluster -A -o yaml > "${ARTIFACT_DIR}/hostedclusters.yaml"

  # Dump Ironic and assisted-service pod status and recent logs
  for ns in multicluster-engine openshift-machine-api; do
    if oc get ns "${ns}" &>/dev/null; then
      oc get pods -n "${ns}" -o wide > "${ARTIFACT_DIR}/${ns}-pods.txt" 2>/dev/null
      for pod in $(oc get pods -n "${ns}" --no-headers -o custom-columns=':metadata.name' 2>/dev/null | grep -E 'ironic|metal3|assisted'); do
        oc logs -n "${ns}" "${pod}" --all-containers --tail=200 > "${ARTIFACT_DIR}/${ns}-${pod}-logs.txt" 2>/dev/null
      done
    fi
  done

  # Dump the network configuration and check VM power state
  ssh "${SSHOPTS[@]}" "root@${IP}" bash -s -- << 'EOF' > /tmp/net-dump.xml
/usr/bin/virsh net-dumpxml ostestbm
EOF
  ssh "${SSHOPTS[@]}" "root@${IP}" 'virsh list --all' > "${ARTIFACT_DIR}/virsh-list.txt" 2>/dev/null

  # Dump extra worker VM details: state, config, QEMU logs, and console output
  ssh "${SSHOPTS[@]}" "root@${IP}" bash -s -- << 'VMEOF' > "${ARTIFACT_DIR}/extraworker-vm-details.txt" 2>&1
for vm in $(virsh list --all --name | grep extraworker); do
  echo "=== VM: ${vm} ==="
  echo "--- state ---"
  virsh domstate "${vm}" --reason 2>&1
  echo "--- dominfo ---"
  virsh dominfo "${vm}" 2>&1
  echo ""
done
VMEOF
  for vm_name in $(ssh "${SSHOPTS[@]}" "root@${IP}" 'virsh list --all --name 2>/dev/null' | grep extraworker); do
    ssh "${SSHOPTS[@]}" "root@${IP}" "virsh dumpxml ${vm_name}" > "${ARTIFACT_DIR}/virsh-dumpxml-${vm_name}.xml" 2>/dev/null
    ssh "${SSHOPTS[@]}" "root@${IP}" "cat /var/log/libvirt/qemu/${vm_name}.log 2>/dev/null | tail -200" > "${ARTIFACT_DIR}/qemu-${vm_name}.log" 2>/dev/null
    ssh "${SSHOPTS[@]}" "root@${IP}" "cat /var/log/libvirt/qemu/${vm_name}-serial0.log 2>/dev/null" > "${ARTIFACT_DIR}/console-${vm_name}.log" 2>/dev/null
  done

  # Get the list of worker IPs and check the systemd status of each worker
  while read -r worker_ip; do
    ssh "${SSHOPTS[@]}" "root@${IP}" bash -sx -- "${worker_ip}" << 'EOF' > "${ARTIFACT_DIR}/worker-${worker_ip}-systemctl-failed.txt"
ip=$1
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null core@${ip} systemctl --failed
EOF
  done < <(grep extraworker /tmp/net-dump.xml | grep "ip='[^']*\." | sed -n "s/.*ip='\([^']*\)'.*/\1/p")

  set -e
}

trap gather EXIT

ssh "${SSHOPTS[@]}" "root@${IP}" bash -s -- "$CLUSTER_NAME" "$AGENT_NAMESPACE" "$EXTRA_BAREMETALHOSTS_FILE" "${resource_jira:-none}" "${trace_job_id}" "$HOSTED_CLUSTER_NS" << 'EOF' |& sed -e 's/.*auths\{0,1\}".*/*** PULL_SECRET ***/g' &
# prepending each printed line with a timestamp
exec > >(awk '{ print strftime("[%Y-%m-%d %H:%M:%S]"), $0 }') 2>&1
set -xeo pipefail
CLUSTER_NAME="${1}"
AGENT_NAMESPACE="${2}"
EXTRA_BAREMETALHOSTS_FILE="${3}"
RESOURCE_JIRA="${4}"
PROW_JOB_ID="${5}"
HOSTED_CLUSTER_NS="${6}"
ownership_labels=''
ownership_annotation=''
ownership_metadata=''
agent_selector=()
agent_wait_selector=(--all=true)
if [[ "${RESOURCE_JIRA}" != none ]]; then
    owner=$(oc get "namespace/${AGENT_NAMESPACE}" -o jsonpath='{.metadata.labels.hypershift\.openshift\.io/e2e-run}')
    if [[ "${owner}" != "${CLUSTER_NAME}" ]]; then
        echo 'The Agent namespace is not owned by this CI run.' >&2
        exit 1
    fi
    ownership_labels=$(printf '    hypershift.openshift.io/e2e-run: "%s"\n    hypershift.openshift.io/e2e-jira: "%s"' "${CLUSTER_NAME}" "${RESOURCE_JIRA}")
    ownership_annotation=$(printf '    hypershift.openshift.io/prow-job-id: "%s"' "${PROW_JOB_ID}")
    ownership_metadata=$(printf '  labels:\n%s\n  annotations:\n%s' "${ownership_labels}" "${ownership_annotation}")
    agent_selector=(--selector="infraenvs.agent-install.openshift.io=${CLUSTER_NAME}")
    agent_wait_selector=("${agent_selector[@]}")
else
    oc get ns "${AGENT_NAMESPACE}" || oc create namespace "${AGENT_NAMESPACE}"
fi

tag_resource() {
    oc -n "${AGENT_NAMESPACE}" label --overwrite "$@" \
        "hypershift.openshift.io/e2e-run=${CLUSTER_NAME}" "hypershift.openshift.io/e2e-jira=${RESOURCE_JIRA}"
    oc -n "${AGENT_NAMESPACE}" annotate --overwrite "$@" "hypershift.openshift.io/prow-job-id=${PROW_JOB_ID}"
}

confirm_ownership_if_present() {
    if [[ "${RESOURCE_JIRA}" == none ]]; then
        return 0
    fi
    local identity
    identity=$(oc -n "${AGENT_NAMESPACE}" get "$1" --ignore-not-found \
        -o jsonpath='{.metadata.name}{"\t"}{.metadata.labels.hypershift\.openshift\.io/e2e-run}')
    if [[ -n "${identity}" && "${identity#*$'\t'}" != "${CLUSTER_NAME}" ]]; then
        echo "Refusing to modify $1: it is not owned by this CI run." >&2
        return 1
    fi
}

confirm_ownership_if_present secret/pull-secret
if ! oc get secret pull-secret -n "${AGENT_NAMESPACE}"; then
    oc extract secret/pull-secret -n openshift-config --to=/tmp --confirm
    secret_args=(secret generic pull-secret --from-file=.dockerconfigjson=/tmp/.dockerconfigjson --type=kubernetes.io/dockerconfigjson -n "${AGENT_NAMESPACE}")
    if [[ "${RESOURCE_JIRA}" == none ]]; then
        oc create "${secret_args[@]}"
    else
        oc create "${secret_args[@]}" --dry-run=client -o json |
            jq --arg run "${CLUSTER_NAME}" --arg jira "${RESOURCE_JIRA}" --arg job "${PROW_JOB_ID}" \
                '.metadata.labels = {"hypershift.openshift.io/e2e-run": $run, "hypershift.openshift.io/e2e-jira": $jira} |
                 .metadata.annotations = {"hypershift.openshift.io/prow-job-id": $job}' | oc create -f -
    fi
fi

SSH_PUB_KEY=$(cat /root/.ssh/id_rsa.pub)
confirm_ownership_if_present "infraenv/${CLUSTER_NAME}"
cat <<END | oc apply -f -
apiVersion: agent-install.openshift.io/v1beta1
kind: InfraEnv
metadata:
  name: ${CLUSTER_NAME}
  namespace: ${AGENT_NAMESPACE}
${ownership_metadata}
spec:
  ignitionConfigOverride: |
    {
      "ignition": {"version": "3.2.0"},
      "systemd": {
        "units": [{
          "name": "NetworkManager-wait-online.service",
          "dropins": [{
            "name": "timeout.conf",
            "contents": "[Service]\nEnvironment=NM_ONLINE_TIMEOUT=600\n"
          }]
        }]
      }
    }
  cpuArchitecture: x86_64
  pullSecretRef:
    name: pull-secret
  sshAuthorizedKey: "${SSH_PUB_KEY}"
END
oc wait --for=condition=ImageCreated infraenv/${CLUSTER_NAME} -n ${AGENT_NAMESPACE} --timeout=5m

# The extra-host inventory and BMC variables contain credentials.
set +x
while IFS= read -r host; do
    host_name=$(echo "$host" | jq -r '.name')
    confirm_ownership_if_present "baremetalhost/${host_name}"
    confirm_ownership_if_present "secret/${host_name}-bmc-secret"
    driver_info_username=$(echo "$host" | jq -r '.driver_info.username' | base64)
    driver_info_password=$(echo "$host" | jq -r '.driver_info.password' | base64)
    driver_info_address=$(echo "$host" | jq -r '.driver_info.address')
    bootMACAddress=$(echo "$host" | jq -r '.ports[0].address')
    cat <<END | oc apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: '${host_name}-bmc-secret'
  namespace: '${AGENT_NAMESPACE}'
${ownership_metadata}
type: Opaque
data:
  username: '${driver_info_username}'
  password: '${driver_info_password}'
---
apiVersion: metal3.io/v1alpha1
kind: BareMetalHost
metadata:
  name: '${host_name}'
  namespace: '${AGENT_NAMESPACE}'
  labels:
    infraenvs.agent-install.openshift.io: '${CLUSTER_NAME}'
${ownership_labels}
  annotations:
    bmac.agent-install.openshift.io/hostname: '${host_name}'
${ownership_annotation}
spec:
  online: true
  bootMACAddress: '${bootMACAddress}'
  bmc:
    address: '${driver_info_address}'
    credentialsName: '${host_name}-bmc-secret'
    disableCertificateVerification: true
END
done < <(jq -c '.[]' ${EXTRA_BAREMETALHOSTS_FILE})
set -x

# Dev-scripts sets CLUSTER_NAME to the management cluster name. Read only the worker count.
num_extra_workers=$(source ~/dev-scripts-additional-config && printf '%s' "${NUM_EXTRA_WORKERS:?}")
if [[ ! "${num_extra_workers}" =~ ^[0-9]+$ ]]; then
    echo "Expected a numeric worker count in dev-scripts-additional-config." >&2
    exit 1
fi
set +e
while true; do
    count=$(oc get agent -n "${AGENT_NAMESPACE}" ${agent_selector[@]+"${agent_selector[@]}"} --no-headers --ignore-not-found | wc -l)
    if [ "${count}" -eq "${num_extra_workers}" ]; then
        echo "agent resources already exist"
        break
    fi
    echo "Waiting on agent resources create"
    sleep 60
done
set -e
if [[ "${RESOURCE_JIRA}" != none ]]; then
    tag_resource agent "${agent_selector[@]}"
fi
oc wait "${agent_wait_selector[@]}" agent -n "${AGENT_NAMESPACE}" --for=condition=RequirementsMet

echo "scale nodepool ${HOSTED_CLUSTER_NS}/${CLUSTER_NAME} replicas => ${num_extra_workers}"
oc scale nodepool "${CLUSTER_NAME}" -n "${HOSTED_CLUSTER_NS}" --replicas "${num_extra_workers}"
echo "wait agent ready"
oc wait "${agent_wait_selector[@]}" agent -n "${AGENT_NAMESPACE}" --for=jsonpath='{.status.debugInfo.state}'=added-to-existing-cluster --timeout=30m
EOF
provision_pid=$!

# Running the previous ssh command in background and waiting for it here
# allows catching the SIGTERM signal immediately, even if the ssh command
# runs indefinitely.
# See https://pubs.opengroup.org/onlinepubs/9699919799/utilities/V3_chap02.html#tag_18_11
wait "${provision_pid}"
