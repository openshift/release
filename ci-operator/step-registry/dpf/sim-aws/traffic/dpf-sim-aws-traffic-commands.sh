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

count=${DPF_SIM_HOST_COUNT:-1}
[[ $count == 1 || $count == 2 ]]
dpus=$("${k[@]}" get --raw /apis/provisioning.dpu.nvidia.com/v1alpha1/namespaces/dpf-operator-system/dpus | jq -ec --argjson n "$count" '
  .items | select(length==$n and ([.[].spec.dpuNodeName]|unique|length)==$n and
    all(.[]; .status.phase=="Ready" and (.spec.dpuNodeName|length)>0)) | sort_by(.metadata.name)')
worker=$(jq -er '.[0].spec.dpuNodeName' <<< "$dpus")
dpu_node=$(jq -er '.[0].metadata.name' <<< "$dpus")
if [[ $count == 2 ]]; then
  peer=$(jq -er '.[1].spec.dpuNodeName' <<< "$dpus")
  peer_dpu_node=$(jq -er '.[1].metadata.name' <<< "$dpus")
  echo "Checking two DPU workers: $worker and $peer"
else
  peer=$("${k[@]}" get nodes -o json | jq -er --arg worker "$worker" '
  [.items[] | select(.metadata.name != $worker and .metadata.labels["node-role.kubernetes.io/worker"] != null
    and .metadata.labels["node-role.kubernetes.io/master"] == null and (.metadata.labels | has("k8s.ovn.org/dpu-host") | not)
    and .spec.unschedulable != true and any(.status.conditions[]; .type=="Ready" and .status=="True")) | .metadata.name] | first')
  echo "Checking simulator worker $worker against ordinary worker $peer"
fi
"${k[@]}" create namespace "$ns"
created=true

pod() {
  local name=$1 node=$2
  # Scheduling through nodeSelector lets the injector request the DPU VF.
  jq -n --arg name "$name" --arg node "$node" --arg image "$image" --arg ns "$ns" --argjson count "$count" '{
    apiVersion:"v1",kind:"Pod",metadata:{name:$name,namespace:$ns,labels:{"dpf-traffic":$name}},
    spec:{nodeSelector:({"kubernetes.io/hostname":$node} + (if $name=="dpu-worker" or $count==2 then {"k8s.ovn.org/dpu-host":""} else {} end)),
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
representor() {
  jq -er '
  .metadata.annotations["k8s.ovn.org/dpu.connection-details"] | fromjson | .default
  | select((.pfId|tostring|test("^[0-9]+$")) and (.vfId|tostring|test("^[0-9]+$"))) | "rep\(.pfId)-\(.vfId)"' <<< "$1"
}
ovn_for() {
  hosted get pods --field-selector "spec.nodeName=$1" -o json | jq -er '
  [.items[] | select(.metadata.deletionTimestamp == null and any(.status.containerStatuses[]?; .name == "doca-ovnkube-controller" and .ready)) | .metadata.name]
  | select(length==1) | .[0]'
}
rep=$(representor "$w")
ovn_pod=$(ovn_for "$dpu_node")
counters() {
  # The representor path is evaluated inside the hosted OVN container.
  # shellcheck disable=SC2016
  hosted exec "$1" -c doca-ovnkube-controller -- sh -ec '
    read -r rx < "/sys/class/net/$1/statistics/rx_packets"
    read -r tx < "/sys/class/net/$1/statistics/tx_packets"
    printf "%s %s\n" "$rx" "$tx"
  ' sh "$2"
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
before=$(counters "$ovn_pod" "$rep")
if [[ $count == 2 ]]; then
  peer_rep=$(representor "$p")
  peer_ovn_pod=$(ovn_for "$peer_dpu_node")
  peer_before=$(counters "$peer_ovn_pod" "$peer_rep")
fi
probe dpu-worker "$peer_ip" peer-worker
probe peer-worker "$worker_ip" dpu-worker
probe dpu-worker "peer-http.$ns.svc.cluster.local" peer-worker
assert_rising() {
  local rx_before tx_before rx_after tx_after
  read -r rx_before tx_before <<< "$3"
  read -r rx_after tx_after <<< "$4"
  [[ $rx_before =~ ^[0-9]+$ && $tx_before =~ ^[0-9]+$ && $rx_after =~ ^[0-9]+$ && $tx_after =~ ^[0-9]+$ ]]
  printf '%s on %s: RX %s -> %s; TX %s -> %s\n' "$2" "$1" "$rx_before" "$rx_after" "$tx_before" "$tx_after"
  ((rx_after > rx_before && tx_after > tx_before))
}
after=$(counters "$ovn_pod" "$rep")
assert_rising "$dpu_node" "$rep" "$before" "$after"
if [[ $count == 2 ]]; then
  peer_after=$(counters "$peer_ovn_pod" "$peer_rep")
  assert_rising "$peer_dpu_node" "$peer_rep" "$peer_before" "$peer_after"
fi
echo 'PASS: bidirectional cross-node HTTP, Service DNS/HTTP, and DPU VF representor RX/TX'
