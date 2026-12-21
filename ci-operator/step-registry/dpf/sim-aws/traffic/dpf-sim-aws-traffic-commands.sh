#!/bin/bash
set -euo pipefail

# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-ssh-user.sh"
# shellcheck disable=SC1091
source "${SHARED_DIR}/dpf-sim-hypervisors.env"
export KUBECONFIG="${SHARED_DIR}/kubeconfig"
k=(oc --request-timeout=25s)
# Kubernetes command expansion collapses $$ before Bash sees the script.
ns="dpf-traffic-$(date -u +%m%d%H%M%S)-${BASHPID}"
image=registry.access.redhat.com/ubi9/python-312@sha256:2555bda33c1cc13eeaa909bb4433909dd28d4ea6b9011775ac93a1c4784c0c4c
ssh_key=$(dpf_sim_ssh_key)
created=false
cleanup() {
  local rc=$?
  if [[ $created == true ]]; then
    if ((rc)); then
      "${k[@]}" -n "$ns" get pods,services,endpointslices -o wide || true
      "${k[@]}" -n "$ns" get events --sort-by=.lastTimestamp | tail -25 || true
    fi
    "${k[@]}" delete namespace "$ns" --wait=false || true
  fi
  rm -f -- "$ssh_key"
}
trap cleanup EXIT

# Keep the hosted kubeconfig on the Arm hypervisor, where the installer wrote it.
hosted() {
  local remote
  printf -v remote '%q ' oc --kubeconfig /root/dpf-installer-run/dpf-installer/generated/dpf-hosted.kubeconfig \
    --request-timeout=25s -n dpf-operator-system "$@"
  ssh -n -i "$ssh_key" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "root@$ARM_PUBLIC_IP" "$remote"
}

dpu=$("${k[@]}" get --raw /apis/provisioning.dpu.nvidia.com/v1alpha1/namespaces/dpf-operator-system/dpus | jq -ec '
  [.items[] | select(.status.phase=="Ready")] | select(length==1) | .[0]')
worker=$(jq -er '.spec.dpuNodeName | select(length>0)' <<< "$dpu")
dpu_node=$(jq -er '.metadata.name | select(length>0)' <<< "$dpu")
nodes=$("${k[@]}" get nodes -o json)
peers=$(jq -c --arg worker "$worker" '
  [.items[] | select(.metadata.name != $worker
    and (.metadata.labels | has("k8s.ovn.org/dpu-host") | not)
    and .spec.unschedulable != true
    and all(.spec.taints[]?; .effect != "NoSchedule" and .effect != "NoExecute")
    and any(.status.conditions[]; .type=="Ready" and .status=="True"))]' <<< "$nodes")
peer=$(jq -r '[.[] | select(.metadata.labels["node-role.kubernetes.io/worker"] != null
  and .metadata.labels["node-role.kubernetes.io/master"] == null
  and .metadata.labels["node-role.kubernetes.io/control-plane"] == null) | .metadata.name] | first // empty' <<< "$peers")
if [[ -z $peer ]]; then
  # In the SNO topology, the schedulable control-plane node is the peer;
  # the simulated DPU worker must still be a distinct node.
  infra=$("${k[@]}" get infrastructure cluster -o json)
  jq -e '.status.controlPlaneTopology == "SingleReplica" and .status.platformStatus.type == "External"' <<< "$infra" >/dev/null
  peer=$(jq -er '[.[] | select(.metadata.labels | has("node-role.kubernetes.io/control-plane") or has("node-role.kubernetes.io/master"))
    | .metadata.name] | select(length==1) | .[0]' <<< "$peers")
fi
echo "Checking simulator worker $worker against peer node $peer"
"${k[@]}" create namespace "$ns"
created=true

pod() {
  local name=$1 node=$2
  # Scheduling through nodeSelector lets the injector request the DPU VF.
  jq -n --arg name "$name" --arg node "$node" --arg image "$image" --arg ns "$ns" '{
    apiVersion:"v1",kind:"Pod",metadata:{name:$name,namespace:$ns,labels:{"dpf-traffic":$name}},
    spec:{nodeSelector:({"kubernetes.io/hostname":$node} + (if $name=="dpu-worker" then {"k8s.ovn.org/dpu-host":""} else {} end)),
      restartPolicy:"Never",automountServiceAccountToken:false,
      containers:[{name:"http",image:$image,command:["python3","-u","-c"],args:[
        "from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer\nimport socket\nclass Handler(BaseHTTPRequestHandler):\n def do_GET(self):\n  data=socket.gethostname().encode(); self.send_response(200); self.send_header(\"Content-Length\",str(len(data))); self.end_headers(); self.wfile.write(data)\nThreadingHTTPServer((\"0.0.0.0\",8080),Handler).serve_forever()"],
        ports:[{containerPort:8080}],readinessProbe:{exec:{command:["python3","-c","import urllib.request; urllib.request.urlopen(\"http://127.0.0.1:8080/\",timeout=2).close()"]},timeoutSeconds:3},
        securityContext:{allowPrivilegeEscalation:false,capabilities:{drop:["ALL"]},runAsNonRoot:true,seccompProfile:{type:"RuntimeDefault"}}}]}
  }' | "${k[@]}" apply -f -
}
pod dpu-worker "$worker"
pod peer-worker "$peer"
"${k[@]}" -n "$ns" expose pod peer-worker --name=peer-http --port=8080 --target-port=8080
oc -n "$ns" wait --for=condition=Ready --timeout=5m pods/dpu-worker pods/peer-worker

w=$("${k[@]}" -n "$ns" get pod dpu-worker -o json)
p=$("${k[@]}" -n "$ns" get pod peer-worker -o json)
worker_ip=$(jq -er --arg node "$worker" 'select(.spec.nodeName==$node) | .status.podIP | select(length>0)' <<< "$w")
peer_ip=$(jq -er --arg node "$peer" 'select(.spec.nodeName==$node) | .status.podIP | select(length>0)' <<< "$p")
rep=$(jq -er '
  .metadata.annotations["k8s.ovn.org/dpu.connection-details"] | fromjson | .default
  | select((.pfId|tostring|test("^[0-9]+$")) and (.vfId|tostring|test("^[0-9]+$"))) | "rep\(.pfId)-\(.vfId)"' <<< "$w")
ovn_pod=$(hosted get pods --field-selector "spec.nodeName=$dpu_node" -o json | jq -er '
  [.items[] | select(.metadata.deletionTimestamp == null and any(.status.containerStatuses[]?; .name == "doca-ovnkube-controller" and .ready)) | .metadata.name]
  | select(length==1) | .[0]')
counters() {
  # The representor path is evaluated inside the hosted OVN container.
  # shellcheck disable=SC2016
  hosted exec "$ovn_pod" -c doca-ovnkube-controller -- sh -ec '
    read -r rx < "/sys/class/net/$1/statistics/rx_packets"
    read -r tx < "/sys/class/net/$1/statistics/tx_packets"
    printf "%s %s\n" "$rx" "$tx"
  ' sh "$rep"
}
probe() {
  local pod=$1 target=$2 expect=$3
  oc --request-timeout=85s -n "$ns" exec "$pod" -- python3 -c '
import socket, sys, urllib.request
host, want = sys.argv[1:]
resolution = socket.gethostbyname(host)
client = urllib.request.build_opener(urllib.request.ProxyHandler({}))
for _ in range(12):
    with client.open(f"http://{host}:8080/", timeout=5) as response:
        got = response.read().decode()
        if got != want:
            raise SystemExit(f"unexpected HTTP peer {got!r}, wanted {want!r}")
print(f"12/12 HTTP responses from {want} via {host} ({resolution})")
' "$target" "$expect"
}
before=$(counters)
read -r rx_before tx_before <<< "$before"
probe dpu-worker "$peer_ip" peer-worker
probe peer-worker "$worker_ip" dpu-worker
probe dpu-worker "peer-http.$ns.svc.cluster.local" peer-worker
after=$(counters)
read -r rx_after tx_after <<< "$after"
[[ $rx_before =~ ^[0-9]+$ && $tx_before =~ ^[0-9]+$ && $rx_after =~ ^[0-9]+$ && $tx_after =~ ^[0-9]+$ ]]
printf '%s on %s: RX %s -> %s; TX %s -> %s\n' "$rep" "$dpu_node" "$rx_before" "$rx_after" "$tx_before" "$tx_after"
((rx_after > rx_before && tx_after > tx_before))
echo 'PASS: bidirectional cross-node HTTP, Service DNS/HTTP, and DPU VF representor RX/TX'
