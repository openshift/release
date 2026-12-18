#!/bin/bash
set -euo pipefail

python3 - <<'PY'
from collections import Counter
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import signal
import subprocess
from time import monotonic, sleep
import urllib.request
import uuid

NAME = "ovn-kwok-scale"
OWNER_LABEL = "ci.openshift.io/ovn-kwok-scale"
IP_ANNOTATION = "ci.openshift.io/kwok-encap-ip"
POD_LABEL = "ci.openshift.io/kwok-cudn-pod"
NODE_LABEL = "kwok.x-k8s.io/node"
WORKERS = "node-role.kubernetes.io/worker,!node-role.kubernetes.io/infra,!node-role.kubernetes.io/workload,!" + NODE_LABEL
OVN = "k8s.ovn.org/"
STAGE_CRD = "stages.kwok.x-k8s.io"
SYNTHETIC_NETWORK = ipaddress.ip_network("198.18.0.0/15")
KWOK_IMAGE = "registry.k8s.io/kwok/kwok@sha256:6d25aa8fbdfe78845423160bf125b5513f9522e2770981f0945c2a250c2b26f0"
ASSETS = "https://github.com/kubernetes-sigs/kwok/releases/download/v0.8.0/"
ADMISSION = "admissionregistration.k8s.io/v1"
RBAC = "rbac.authorization.k8s.io/v1"
LEASE_NS = "kube-node-lease"
created = []
nodes_created = []


def oc(*args, data=None):
    result = subprocess.run(["oc", "--request-timeout=25s", *args], input=data, text=True,
                            capture_output=True, timeout=40)
    if result.returncode:
        raise RuntimeError(f"{' '.join(args)}: {result.stderr.strip()}")
    return result.stdout


def get(kind, *args):
    return json.loads(oc("get", kind, *args, "-o", "json"))


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def wait(label, check, timeout=180):
    deadline = monotonic() + timeout
    message = None
    while True:
        try:
            result = check()
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            if monotonic() >= deadline:
                raise RuntimeError(f"{label}: {error}") from error
            if str(error) != message:
                print(f"Waiting for {label}: {error}", flush=True)
                message = str(error)
            sleep(4)
        else:
            print(label, flush=True)
            return result


def ready(obj):
    return any(c["type"] == "Ready" and c["status"] == "True"
               for c in obj.get("status", {}).get("conditions", []))


def resource(kind, version, name=NAME, namespace=None, **fields):
    meta = {"name": name, "labels": {OWNER_LABEL: "true"}}
    if namespace:
        meta["namespace"] = namespace
    return {"kind": kind, "apiVersion": version, "metadata": meta, **fields}


def create(obj, args=(), tracked=True):
    name = oc("create", "-f", "-", "-o", "name", *args, data=json.dumps(obj)).strip()
    if tracked:
        namespace = obj["metadata"].get("namespace")
        created.append(("-n", namespace, name) if namespace else (name,))


def fetch(file, digest):
    with urllib.request.urlopen(ASSETS + file, timeout=40) as response:
        data = response.read()
    require(hashlib.sha256(data).hexdigest() == digest, f"{file} checksum mismatch")
    return re.split(r"(?m)^---\s*$", data.decode())


def install_stages(worker):
    docs = fetch("kwok.yaml", "a4c16e6431e382dcb5c1903139344b7a68652f16a6460337fe17a678a426f405")
    crd = next(doc for doc in docs if f"  name: {STAGE_CRD}\n" in doc)
    crd = crd.replace(f"  name: {STAGE_CRD}\n", f"  name: {STAGE_CRD}\n  labels:\n    {OWNER_LABEL}: 'true'\n")
    oc("create", "-f", "-", data=crd)
    created.append((f"crd/{STAGE_CRD}",))
    oc("wait", f"crd/{STAGE_CRD}", "--for=condition=Established", "--timeout=25s")
    docs = fetch("stage-fast.yaml", "2f28d95564ec43056c0873f7a25ac7d2a5bba4c8496c72f8b3ee73fd4f54ee24")
    stages = [doc.replace("{{ with NodeIP }}",
                          '{{ with index .metadata.annotations "' + IP_ANNOTATION + '" }}')
              for doc in docs if re.search(r"(?m)^    kind: Node$", doc)]
    require(len(stages) == 2, "unexpected KWOK node stages")
    for field in ("allocatable", "capacity"):
        stock = (f"      {field}:\n      {{{{ with .status.{field} }}}}\n      {{{{ YAML . 1 }}}}\n"
                 "      {{ else }}\n        cpu: 1k\n        memory: 1Ti\n        pods: 1M\n")
        value = json.dumps(worker["status"][field])
        replacement = f"      {field}: {value}\n"
        require(stock in stages[1], f"unexpected KWOK stage field {field}")
        stages[1] = stages[1].replace(stock + "      {{ end }}\n", replacement)
    oc("create", "-f", "-", data="\n---\n".join(stages))

    # Keep the stock readiness conditions but advertise the addresses allocated by OVN.
    pod_ready = next(doc for doc in docs if re.search(r"(?m)^  name: pod-ready$", doc))
    original = next(line for line in pod_ready.splitlines() if ":= PodIPsWith " in line)
    pod_ready = pod_ready.replace(original, """      {{ $podIPs := list }}
      {{ range (index .metadata.annotations "k8s.ovn.org/pod-networks" | fromJson) }}
      {{ if eq .role "primary" }}
      {{ range .ip_addresses }}
      {{ $podIPs = append $podIPs (first (splitList "/" .)) }}
      {{ end }}
      {{ end }}
      {{ end }}""")
    selector = f"    matchLabels:\n      {POD_LABEL}: fake\n"
    # OVN allocates the primary IP while the pod is Pending. Publishing Ready
    # after that allocation also gives Services the correct endpoint addresses.
    prerequisite = """    - key: '.metadata.annotations["k8s.ovn.org/pod-networks"] | fromjson? | .[]? | select(.role == "primary") | .ip_addresses[0] // empty'
      operator: Exists
"""
    pod_ready = pod_ready.replace("    matchExpressions:\n", selector + "    matchExpressions:\n" + prerequisite)
    pod_delete = next(doc for doc in docs if re.search(r"(?m)^  name: pod-delete$", doc))
    pod_delete = pod_delete.replace("    matchExpressions:\n", selector + "    matchExpressions:\n")
    oc("create", "-f", "-", data="\n---\n".join([pod_ready, pod_delete]))


def rule(group, resources, verbs, **fields):
    return {"apiGroups": [group], "resources": resources, "verbs": verbs, **fields}


def install_kwok(names, worker):
    sa = {"kind": "ServiceAccount", "name": NAME, "namespace": NAME}
    create(resource("ClusterRole", RBAC, rules=[
        rule("", ["nodes", "pods"], ["get", "list", "watch"]),
        rule("", ["nodes/status"], ["patch", "update"], resourceNames=names),
        rule("", ["pods/status"], ["patch", "update"]),
        rule("", ["pods"], ["delete"]),
        rule("kwok.x-k8s.io", ["stages"], ["get", "list", "watch"]),
    ]))
    create(resource("ClusterRoleBinding", RBAC, subjects=[sa],
                    roleRef={"apiGroup": RBAC.split("/")[0], "kind": "ClusterRole", "name": NAME}))
    create(resource("ServiceAccount", "v1", namespace=NAME))
    create(resource("Role", RBAC, namespace=LEASE_NS, rules=[
        rule("coordination.k8s.io", ["leases"], ["create", "get", "list", "patch", "update", "watch"]),
    ]))
    create(resource("RoleBinding", RBAC, namespace=LEASE_NS, subjects=[sa],
                    roleRef={"apiGroup": RBAC.split("/")[0], "kind": "Role", "name": NAME}))
    create(resource("Pod", "v1", "kwok", NAME, spec={
        "serviceAccountName": NAME, "nodeName": worker, "terminationGracePeriodSeconds": 1,
        "containers": [{"name": "kwok", "image": KWOK_IMAGE, "args": [
            "--manage-nodes-with-annotation-selector=" + NODE_LABEL + "=fake",
            "--enable-crds=Stage", "--node-lease-duration-seconds=40",
        ]}],
    }))

    def running():
        require(ready(get("pod/kwok", "-n", NAME)), "KWOK is not Ready")

    wait("KWOK controller running", running)


def install_placement(real_namespaces):
    # Each namespace has its own CUDN. Spreading all four pods keeps the
    # number of networks per worker close to the full 120-worker benchmark.
    # The selector defaults to the pod's namespace. All tiers have nodeAffinity.
    spread_patch = """
      [JSONPatch{op:"add", path:"/spec/affinity/podAntiAffinity",
        value:Object.spec.affinity.podAntiAffinity{
          requiredDuringSchedulingIgnoredDuringExecution:[
            Object.spec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution{
              topologyKey:"kubernetes.io/hostname",
              labelSelector:Object.spec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution.labelSelector{
                matchLabels:{"kube-burner.io/job":"cudn-density"}
              }
            }
          ]
        }}]
    """
    fake_patch = """
      [JSONPatch{op:"add", path:"/metadata/labels/ci.openshift.io~1kwok-cudn-pod", value:"fake"}]
      + (has(object.spec.nodeSelector) && size(object.spec.nodeSelector) > 0
        ? [JSONPatch{op:"add", path:"/spec/nodeSelector/kwok.x-k8s.io~1node", value:"fake"}]
        : [JSONPatch{op:"add", path:"/spec/nodeSelector", value:{"kwok.x-k8s.io/node":"fake"}}])
      + (has(object.spec.tolerations) && size(object.spec.tolerations) > 0
        ? [JSONPatch{op:"add", path:"/spec/tolerations/-",
          value:{"key":"kwok.x-k8s.io/node","operator":"Equal","value":"fake","effect":"NoSchedule"}}]
        : [JSONPatch{op:"add", path:"/spec/tolerations",
          value:[{"key":"kwok.x-k8s.io/node","operator":"Equal","value":"fake","effect":"NoSchedule"}]}])
    """
    patch = f"({spread_patch}) + (object.metadata.namespace in {json.dumps(real_namespaces)} ? [] : ({fake_patch}))"
    create(resource("MutatingAdmissionPolicy", ADMISSION, spec={
        "failurePolicy": "Fail",
        "reinvocationPolicy": "Never",
        "matchConstraints": {
            "resourceRules": [{"apiGroups": [""], "apiVersions": ["v1"], "operations": ["CREATE"],
                               "resources": ["pods"], "scope": "Namespaced"}],
            "namespaceSelector": {"matchExpressions": [
                {"key": OVN + "primary-user-defined-network", "operator": "Exists"},
                {"key": "kube-burner.io/job", "operator": "In", "values": ["cudn-density"]},
            ]},
        },
        "matchConditions": [
            {"name": "benchmark-namespace",
             "expression": "object.metadata.namespace.matches('^cudn-density-[0-9]+$')"},
            {"name": "benchmark-pod",
             "expression": "has(object.metadata.labels) && 'name' in object.metadata.labels && "
                           "object.metadata.labels['name'].matches('^cudn-density-(app|client|server)-')"},
        ],
        "mutations": [{"patchType": "JSONPatch", "jsonPatch": {"expression": patch}}],
    }))
    create(resource("MutatingAdmissionPolicyBinding", ADMISSION, spec={"policyName": NAME}))


def fake_node(index, layer2_topology):
    address = str(SYNTHETIC_NETWORK.network_address + index)
    name = f"{NAME}-{index:03d}"
    node = resource("Node", "v1", name, spec={
        # A synthetic provider ID keeps cloud lifecycle controllers from removing the node as an orphan.
        "providerID": f"kwok://{name}",
        "taints": [{"key": NODE_LABEL, "value": "fake", "effect": "NoSchedule"}],
    })
    meta = node["metadata"]
    meta["labels"].update({
        NODE_LABEL: "fake", "kubernetes.io/hostname": meta["name"], "kubernetes.io/os": "kwok",
        "node-role.kubernetes.io/worker": "", "node.kubernetes.io/exclude-from-external-load-balancers": "",
    })
    meta["annotations"] = {
        NODE_LABEL: "fake", IP_ANNOTATION: address, OVN + "node-encap-ips": json.dumps([address]),
        OVN + "node-chassis-id": str(uuid.uuid4()),
    }
    if layer2_topology:
        meta["annotations"][OVN + "layer2-topology-version"] = layer2_topology
    return node


def check_nodes(names):
    nodes = get("nodes", "-l", f"{OWNER_LABEL}=true")["items"]
    with_ovn = {n["metadata"]["name"] for n in nodes
                if ready(n) and all(OVN + annotation in n["metadata"].get("annotations", {})
                                    for annotation in ("node-id", "node-subnets", "node-transit-switch-port-ifaddr"))}
    require(with_ovn == set(names), f"{len(with_ovn)}/{len(names)} nodes have Ready and OVN allocations")
    pods = get("pods", "-n", "openshift-ovn-kubernetes", "-l", "app=ovnkube-node")["items"]
    require(not any(p["spec"].get("nodeName") in with_ovn for p in pods),
            "ovnkube-node scheduled onto a synthetic worker")


def batches(items, size=20):
    for start in range(0, len(items), size):
        yield items[start:start + size]


def delete_owned_nodes(targets=None):
    # A batch create can leave some objects behind after a name collision.
    nodes = get("nodes", "-l", f"{OWNER_LABEL}=true")["items"]
    names = [node["metadata"]["name"] for node in nodes]
    owned = [name for name in names if targets is None or name in targets]
    for batch in batches(owned):
        oc("delete", "node", *batch, "--ignore-not-found", "--wait=false")
        oc("delete", "-n", LEASE_NS, "lease", *batch, "--ignore-not-found", "--wait=false")


def cleanup():
    require(get(f"namespace/{NAME}")["metadata"]["labels"].get(OWNER_LABEL) == "true",
            f"namespace/{NAME} is not owned by this step")
    oc("delete", f"mutatingadmissionpolicybinding/{NAME}", "--ignore-not-found", "--wait=false")
    delete_owned_nodes()
    oc("delete", f"mutatingadmissionpolicy/{NAME}", f"clusterrolebinding/{NAME}", f"clusterrole/{NAME}",
       f"crd/{STAGE_CRD}", f"namespace/{NAME}", "--ignore-not-found", "--wait=false")
    oc("delete", "-n", LEASE_NS, f"rolebinding/{NAME}", f"role/{NAME}", "--ignore-not-found", "--wait=false")


def setup():
    target = int(os.environ.get("OVN_KWOK_WORKERS", "120"))
    iterations = int(os.environ.get("OVERRIDE_ITERATIONS") or "0")
    require(iterations > 0, "OVERRIDE_ITERATIONS must be positive")
    for key in ("namespace", "clusterrole", "clusterrolebinding", "mutatingadmissionpolicy",
                "mutatingadmissionpolicybinding"):
        require(not oc("get", f"{key}/{NAME}", "--ignore-not-found", "-o", "name"),
                f"{key}/{NAME} already exists")
    require(not oc("get", f"crd/{STAGE_CRD}", "--ignore-not-found", "-o", "name"), "KWOK CRD already exists")
    require(not get("nodes", "-l", f"{OWNER_LABEL}=true")["items"], "test nodes already present")
    workers = get("nodes", "-l", WORKERS)["items"]
    real_workers = len(workers)
    expected_workers = int(os.environ["COMPUTE_NODE_REPLICAS"])
    require(real_workers == expected_workers and real_workers >= 4 and all(map(ready, workers)),
            f"expected {expected_workers} Ready real workers (minimum 4), found {real_workers} workers")
    synthetic = target - real_workers
    require(synthetic > 0, "OVN_KWOK_WORKERS must exceed the real workload worker count")
    # Match average pod density across the two worker pools, rounded to a whole namespace.
    proportional_count = max(1, (iterations * real_workers + target // 2) // target)
    real_count = int(os.environ.get("OVN_KWOK_REAL_NAMESPACES") or proportional_count)
    require(0 < real_count <= iterations, "OVN_KWOK_REAL_NAMESPACES must be positive and fit within OVERRIDE_ITERATIONS")
    if real_count < iterations:
        require(synthetic >= 4, "Each synthetic CUDN needs four distinct KWOK workers")
    # Each benchmark namespace starts two servers, one app and one client.
    pods = get("pods", "-A", "--field-selector", "status.phase!=Succeeded,status.phase!=Failed")["items"]
    used_slots = Counter(pod["spec"].get("nodeName") for pod in pods)
    free_by_worker = {}
    for worker in workers:
        name = worker["metadata"]["name"]
        free_by_worker[name] = int(worker["status"]["allocatable"]["pods"]) - used_slots[name]
    free_slots = sum(free_by_worker.values())
    real_pods = 4 * real_count
    controller_worker = max(free_by_worker, key=free_by_worker.get)
    free_by_worker[controller_worker] -= 1
    # A worker can host at most one pod from each namespace.
    require(sum(min(slots, real_count) for slots in free_by_worker.values()) >= real_pods,
            f"Cannot spread {real_pods} real workload pods across {real_workers} workers")
    # Spread the real namespaces across the full creation order.
    real_namespaces = [f"cudn-density-{index * iterations // real_count}" for index in range(real_count)]
    config = get("network.config.openshift.io/cluster")
    require(config["spec"]["networkType"] == "OVNKubernetes", "expected OVN-Kubernetes")
    cidrs = config["status"]["clusterNetwork"]
    networks = [(ipaddress.ip_network(n["cidr"]), n["hostPrefix"]) for n in cidrs]
    ipv4_capacity = sum(2 ** (host_prefix - cidr.prefixlen) for cidr, host_prefix in networks if cidr.version == 4)
    all_nodes = get("nodes")["items"]
    require(synthetic < SYNTHETIC_NETWORK.num_addresses - 1 and synthetic + len(all_nodes) <= ipv4_capacity,
            f"target must fit the configured IPv4 node subnet capacity ({ipv4_capacity})")
    reserved = [cidr for cidr, _ in networks]
    reserved.extend(ipaddress.ip_network(n) for n in config["status"]["serviceNetwork"])
    require(not any(SYNTHETIC_NETWORK.overlaps(cidr) for cidr in reserved), "synthetic encap range overlaps")
    for node in all_nodes:
        require(not any(a["type"] == "InternalIP" and ipaddress.ip_address(a["address"]) in SYNTHETIC_NETWORK
                        for a in node["status"].get("addresses", [])), "synthetic encap range overlaps a node IP")
    versions = {n["metadata"]["annotations"].get(OVN + "layer2-topology-version", "") for n in workers}
    require(len(versions) == 1, "real workers disagree on Layer 2 topology version")
    layer2 = versions.pop()
    nodes = [fake_node(i, layer2) for i in range(1, synthetic + 1)]
    names = [node["metadata"]["name"] for node in nodes]
    create(nodes[0], ("--dry-run=server",), tracked=False)
    create(resource("Namespace", "v1"))
    install_stages(workers[0])
    install_kwok(names, controller_worker)
    for batch in batches(nodes):
        nodes_created.extend(node["metadata"]["name"] for node in batch)
        oc("create", "-f", "-", data=json.dumps({"apiVersion": "v1", "kind": "List", "items": batch}))
    wait("Synthetic workers are Ready and have OVN allocations", lambda: check_nodes(names), timeout=600)
    install_placement(real_namespaces)
    shared_dir = os.environ.get("SHARED_DIR")
    if shared_dir:
        (Path(shared_dir) / "ovn-kwok-real-namespaces.json").write_text(json.dumps(real_namespaces) + "\n")
    details = {"realWorkers": real_workers, "syntheticWorkers": synthetic, "totalWorkers": target,
               "realNamespaces": real_count, "totalNamespaces": iterations, "realWorkloadPods": real_pods,
               "availableRealPodSlots": free_slots}
    (Path(os.environ["ARTIFACT_DIR"]) / "ovn-kwok-scale.json").write_text(json.dumps(details, indent=2) + "\n")
    print(details, flush=True)


def terminate(signum, _):
    raise SystemExit(128 + signum)


signal.signal(signal.SIGTERM, terminate)
if os.environ.get("OVN_KWOK_ACTION") == "cleanup":
    cleanup()
else:
    try:
        setup()
    except BaseException:
        try:
            if nodes_created:
                delete_owned_nodes(set(nodes_created))
        finally:
            for args in reversed(created):
                try:
                    oc("delete", *args, "--ignore-not-found", "--wait=false")
                except (RuntimeError, subprocess.TimeoutExpired) as error:
                    print(error, flush=True)
        raise
PY
