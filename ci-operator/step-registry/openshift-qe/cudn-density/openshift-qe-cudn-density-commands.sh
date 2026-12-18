#!/bin/bash
set -o errexit
set -o nounset
set -o pipefail
set -x
cat /etc/os-release

# For disconnected or otherwise unreachable environments, we want to
# have steps use an HTTP(S) proxy to reach the API server. This proxy
# configuration file should export HTTP_PROXY, HTTPS_PROXY, and NO_PROXY
# environment variables, as well as their lowercase equivalents (note
# that libcurl doesn't recognize the uppercase variables).
if test -f "${SHARED_DIR}/proxy-conf.sh"; then
  # Disable xtrace: proxy-conf.sh may export HTTP_PROXY with embedded credentials.
  set +x
  # shellcheck disable=SC1090
  source "${SHARED_DIR}/proxy-conf.sh"
  set -x
fi

python --version
pushd /tmp
python -m virtualenv ./venv_qe
source ./venv_qe/bin/activate

oc config view
oc projects
oc version

UUID=$(uuidgen)

if [[ "${ENABLE_REMOTE_INDEX:-true}" == "true" ]]; then
    set +x
    ES_SECRETS_PATH=${ES_SECRETS_PATH:-/secret}
    ES_HOST=${ES_HOST:-"search-ocp-qe-perf-scale-test-elk-hcm7wtsqpxy7xogbu72bor4uve.us-east-1.es.amazonaws.com"}
    if [[ -f "${ES_SECRETS_PATH}/host" ]]; then
        ES_HOST=$(cat "${ES_SECRETS_PATH}/host")
    fi
    ES_PASSWORD=$(cat "${ES_SECRETS_PATH}/password")
    ES_USERNAME=$(cat "${ES_SECRETS_PATH}/username")
    export ES_SERVER="https://$ES_USERNAME:$ES_PASSWORD@$ES_HOST"
    set -x
else
    unset ES_SERVER
fi

REPO_URL="https://github.com/cloud-bulldozer/e2e-benchmarking";
LATEST_TAG=$(git ls-remote --tags https://github.com/cloud-bulldozer/e2e-benchmarking.git | awk -F'refs/tags/' '{print $2}' | grep -v '\^{}' | sort -V | tail -n1)
TAG_OPTION="--branch $(if [ "$E2E_VERSION" == "default" ]; then echo "$LATEST_TAG"; else echo "$E2E_VERSION"; fi)";
git clone $REPO_URL $TAG_OPTION --depth 1
pushd e2e-benchmarking/workloads/kube-burner-ocp-wrapper

current_worker_count=$(oc get nodes --no-headers -l node-role.kubernetes.io/worker=,node-role.kubernetes.io/infra!=,node-role.kubernetes.io/workload!= --output jsonpath="{.items[?(@.status.conditions[-1].type=='Ready')].status.conditions[-1].type}" | wc -w | xargs)

# The measurable run
# Use CUDN_ITERATION_MULTIPLIER if set, fall back to ITERATION_MULTIPLIER_ENV, default to 15
# Use awk for fractional multiplier support; result is rounded down to nearest multiple of
# NAMESPACES_PER_CUDN since cudn-density requires iterations to be divisible by namespaces-per-cudn.
# Recommended per-job multipliers:
#   6 nodes:   15    -> 90 iterations
#   24 nodes:  10.42 -> 250 iterations
#   120 nodes: 2.09  -> 250 iterations
#   252 nodes: 1     -> 250 iterations
iteration_multiplier=${CUDN_ITERATION_MULTIPLIER:-${ITERATION_MULTIPLIER_ENV:-15}}
if [[ -n "$OVERRIDE_ITERATIONS" ]]; then
  export ITERATIONS=$OVERRIDE_ITERATIONS
else
  ITERATIONS=$(awk "BEGIN {v=int($iteration_multiplier * $current_worker_count); printf \"%d\", v - (v % $NAMESPACES_PER_CUDN)}")
  export ITERATIONS
fi


export WORKLOAD=cudn-density
EXTRA_FLAGS+="${KB_FLAGS} --local-indexing --layer3=${ENABLE_LAYER_3} --namespaces-per-cudn=${NAMESPACES_PER_CUDN} --gc-metrics=false --pod-ready-threshold=$POD_READY_THRESHOLD --profile-type=${PROFILE_TYPE} --pprof=${PPROF} --job-pause=10m"

export EXTRA_FLAGS UUID

real_cudn_check() {
  exec python - "$@" <<'PY'
from collections import Counter, defaultdict
from datetime import datetime
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from threading import Event
from urllib.parse import urlencode


REAL_NAMESPACES = {name: int(name.removeprefix("cudn-density-")) for name in json.loads(
    (Path(os.environ["SHARED_DIR"]) / "ovn-kwok-real-namespaces.json").read_text())}
ITERATIONS = int(os.environ["ITERATIONS"])
if not REAL_NAMESPACES or any(not 0 <= index < ITERATIONS for index in REAL_NAMESPACES.values()):
    sys.exit("The real namespace list must contain iterations in the benchmark range")
if os.environ["NAMESPACES_PER_CUDN"] != "1":
    sys.exit("Cross-worker Service readiness requires one namespace per CUDN")
TIERS = {"client": 1, "nginx": 2, "sampleapp": 1}
RESULT = Path(os.environ["ARTIFACT_DIR"]) / "real-cudn-validation.json"
WORKERS = "node-role.kubernetes.io/worker,!node-role.kubernetes.io/infra,!node-role.kubernetes.io/workload"


def oc(*args):
    return subprocess.run(["oc", "--request-timeout=15s", *args], check=True,
                          capture_output=True, text=True, timeout=20).stdout


def as_time(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def percentile(latencies, percent):
    # Match kube-burner's calculation for sorted Pod Ready latencies.
    if len(latencies) == 1:
        return latencies[0]
    rank = len(latencies) * (percent / 100)
    lower = int(rank)
    if rank == lower:
        return latencies[lower - 1]
    return (latencies[lower - 1] + latencies[lower]) // 2


def save(runs):
    # The benchmark can finish while a poll is in progress. Leave a complete
    # snapshot that the CI step can validate after kube-burner exits.
    temporary = RESULT.with_suffix(".tmp")
    temporary.write_text(json.dumps(runs, indent=2) + "\n")
    temporary.replace(RESULT)


def elapsed_ms(start, end):
    return max(0, round((as_time(end) - as_time(start)).total_seconds() * 1000))


def ready_pods(pods, workers):
    for pod in pods:
        meta = pod["metadata"]
        labels = meta["labels"]
        run_id = labels.get("kube-burner.io/runid")
        tier = labels.get("app")
        node = pod["spec"].get("nodeName")
        namespace = meta["namespace"]
        if not run_id or tier not in TIERS or not node:
            continue
        status = pod.get("status", {})
        conditions = {c["type"]: c["lastTransitionTime"] for c in status.get("conditions", [])
                      if c["status"] == "True"}
        if "Ready" not in conditions or meta.get("deletionTimestamp"):
            continue
        networks = json.loads(meta.get("annotations", {}).get("k8s.ovn.org/pod-networks", "{}"))
        if not any(n.get("role") == "primary" and n.get("ip_addresses") for n in networks.values()):
            continue
        pool = "real" if namespace in REAL_NAMESPACES else "synthetic"
        if workers.get(node) != pool:
            raise ValueError(f"{namespace}: expected a {pool} worker, found {node}")
        if pool == "synthetic":
            # KWOK supplies Ready after OVN allocates an IP. It has no kubelet
            # or HTTP probe, so retain only placement for these pods.
            yield run_id, meta["uid"], {"namespace": namespace, "tier": tier, "node": node}
            continue
        created = meta["creationTimestamp"]
        record = {
            "namespace": namespace, "pod": meta["name"], "tier": tier, "node": node,
            "created": created, "ready": conditions["Ready"],
            "readyMilliseconds": elapsed_ms(created, conditions["Ready"]),
        }
        if tier == "client":
            # Fail if a workload change would let Ready bypass the Service.
            container = next(c for c in pod["spec"]["containers"] if c["name"] == "client-app")
            command = container.get("readinessProbe", {}).get("exec", {}).get("command", [])
            url = f"http://cudn-svc.{namespace}.svc.cluster.local:8080/"
            probe = " ".join(command)
            if url not in probe or "curl --fail" not in probe:
                raise ValueError(f"{namespace}: expected an HTTP readiness probe through cudn-svc")
            state = next(c["state"] for c in status["containerStatuses"] if c["name"] == "client-app")
            record["started"] = state["running"]["startedAt"]
            record["startMilliseconds"] = elapsed_ms(created, record["started"])
            if "PodReadyToStartContainers" in conditions:
                record["sandboxMilliseconds"] = elapsed_ms(created, conditions["PodReadyToStartContainers"])
        yield run_id, meta["uid"], record


def observe():
    stop = Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    for attempt in range(3):
        try:
            nodes = json.loads(oc("get", "nodes", "-l", WORKERS, "-o", "json"))
            break
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            if attempt == 2 or stop.wait(2):
                raise
    workers = {}
    for node in nodes["items"]:
        meta = node["metadata"]
        workers[meta["name"]] = "synthetic" if "kwok.x-k8s.io/node" in meta["labels"] else "real"
    selector = f"kube-burner.io/uuid={os.environ['UUID']},kube-burner.io/job=cudn-density"
    runs = {}
    resource_version = None
    save(runs)
    # Incremental runs delete their pods between stages. Follow the watch from
    # the last observed version so a pod can be recorded even after cleanup.
    while not stop.is_set():
        try:
            if resource_version is None:
                listing = json.loads(oc("get", "pods", "-A", "-l", selector, "-o", "json"))
                resource_version = listing["metadata"]["resourceVersion"]
                updates = listing["items"]
            else:
                query = urlencode({"labelSelector": selector, "resourceVersion": resource_version,
                                   "watch": "true", "allowWatchBookmarks": "true", "timeoutSeconds": 10})
                updates = []
                for line in oc("get", "--raw", "/api/v1/pods?" + query).splitlines():
                    event = json.loads(line)
                    obj = event["object"]
                    if event["type"] == "ERROR":
                        if obj.get("code") == 410:
                            resource_version = None
                            break
                        raise ValueError(f"Pod watch failed: {obj.get('message', obj)}")
                    resource_version = obj["metadata"]["resourceVersion"]
                    if event["type"] in ("ADDED", "MODIFIED"):
                        updates.append(obj)
        except subprocess.CalledProcessError as error:
            if any(reason in error.stderr for reason in ("(Expired)", "(Gone)")):
                resource_version = None
            print("Could not observe the real CUDN pods. The observer will retry.", flush=True)
            stop.wait(2)
            continue
        except subprocess.TimeoutExpired:
            print("Timed out observing the real CUDN pods. The observer will retry.", flush=True)
            stop.wait(2)
            continue

        changed = False
        for run_id, uid, pod in ready_pods(updates, workers):
            if run_id not in runs:
                runs[run_id] = {"workers": workers, "pods": {}, "syntheticPods": {}}
            pods = runs[run_id]["pods" if workers[pod["node"]] == "real" else "syntheticPods"]
            if uid not in pods:
                pods[uid] = pod
                changed = True
        if changed:
            save(runs)


def placement(run, pool, records, expected):
    by_namespace = defaultdict(list)
    by_worker = {node: [] for node, kind in run["workers"].items() if kind == pool}
    for pod in records:
        by_namespace[pod["namespace"]].append(pod)
        by_worker[pod["node"]].append(pod)
    if set(by_namespace) != expected:
        raise ValueError(f"{pool}: unexpected or missing namespaces {set(by_namespace) ^ expected}")

    spread = Counter()
    for namespace, pods in by_namespace.items():
        counts = Counter(p["tier"] for p in pods)
        if counts != TIERS:
            raise ValueError(f"{namespace}: expected Ready pods {TIERS}, observed {dict(counts)}")
        spread[len({p["node"] for p in pods})] += 1

    workers = {}
    for node, pods in by_worker.items():
        stats = {"pods": len(pods), "cudns": len({p["namespace"] for p in pods})}
        if pool == "real" and pods:
            ready = sorted(p["readyMilliseconds"] for p in pods)
            stats.update(readyP95Milliseconds=percentile(ready, 95), readyP99Milliseconds=percentile(ready, 99),
                         readyMaxMilliseconds=ready[-1])
        workers[node] = stats
    active = sum(bool(pods) for pods in by_worker.values())
    run["placement"][pool] = {
        "activeWorkers": active, "pods": len(records), "workersPerCUDN": dict(spread), "workers": workers,
    }
    print(f"{run['cudns']} CUDNs: {pool} pods={len(records)} active workers={active}/{len(workers)} "
          f"CUDNs by worker count={dict(spread)}", flush=True)
    return by_namespace


def summarize(run, total):
    run["cudns"] = total
    run["placement"] = {}
    expected = {f"cudn-density-{i}" for i in range(total)}
    real = expected.intersection(REAL_NAMESPACES)
    if not real:
        raise ValueError(f"{total} CUDNs: no real namespaces")
    placement(run, "synthetic", run["syntheticPods"].values(), expected - real)
    by_namespace = placement(run, "real", run["pods"].values(), real)

    # Keep the all-pod distribution comparable to kube-burner. Only clients
    # run the HTTP readiness probe, so report them separately.
    clients = []
    for pods in by_namespace.values():
        client = next(p for p in pods if p["tier"] == "client")
        servers = [p for p in pods if p["tier"] == "nginx"]
        # This interval includes endpoint propagation, probe retries and
        # timestamp granularity. It is not an HTTP request duration.
        first_server = min((s["ready"] for s in servers), key=as_time)
        available = max(client["started"], first_server, key=as_time)
        client["afterStartAndServerMilliseconds"] = elapsed_ms(available, client["ready"])
        clients.append(client)

    run["clientWorkers"] = len({c["node"] for c in clients})
    for name, records, field in [
        ("podReady", run["pods"].values(), "readyMilliseconds"),
        ("eastWestClientReady", clients, "readyMilliseconds"),
        ("clientSandbox", clients, "sandboxMilliseconds"),
        ("clientStart", clients, "startMilliseconds"),
        ("clientAfterStartAndServer", clients, "afterStartAndServerMilliseconds"),
    ]:
        latencies = sorted(p[field] for p in records if field in p)
        run[name + "SampleCount"] = len(latencies)
        if latencies:
            p95 = percentile(latencies, 95)
            p99 = percentile(latencies, 99)
            run[name + "P95Milliseconds"] = p95
            run[name + "P99Milliseconds"] = p99
            print(f"{total} CUDNs: {name} n={len(latencies)} p95={p95} ms p99={p99} ms", flush=True)


def verify(summary_file):
    summaries = [job for job in json.loads(Path(summary_file).read_text())
                 if job["jobConfig"]["name"] == "cudn-density" and job["uuid"] == os.environ["UUID"]]
    if not summaries or not all(job["passed"] for job in summaries):
        raise ValueError("Expected a successful CUDN density run")
    completed = [job for job in summaries if not job.get("incrementalLoadUUID")]
    if not completed or completed[-1]["jobConfig"]["jobIterations"] != ITERATIONS:
        raise ValueError("Expected a completed run covering all requested CUDNs")

    summary = completed[-1]
    config = summary["jobConfig"]
    runs = json.loads(RESULT.read_text())
    incremental = config.get("incrementalLoad")
    if incremental:
        stages = {job["incrementalLoadUUID"]: job["jobConfig"]["jobIterations"]
                  for job in summaries if job.get("incrementalLoadUUID")}
        pattern = incremental["pattern"]
        if pattern["type"] != "linear":
            raise ValueError("Real-pod validation requires linear incremental stages")
        expected = list(range(incremental["startIterations"], ITERATIONS, pattern["linear"]["stepSize"]))
        expected.append(ITERATIONS)
        if sorted(stages.values()) != expected:
            raise ValueError(f"Expected incremental stages {expected}, found {sorted(stages.values())}")
        if stages.keys() != runs.keys():
            raise ValueError(f"Missing or unexpected observed stage IDs: {stages.keys() ^ runs.keys()}")
    else:
        if len(summaries) != 1 or len(runs) != 1:
            raise ValueError("Expected one summary and one observed pod run ID for a single batch")
        stages = {next(iter(runs)): ITERATIONS}

    for run_id, total in sorted(stages.items(), key=lambda stage: stage[1]):
        summarize(runs[run_id], total)
    save(runs)

    for run in runs.values():
        for pool, stats in run["placement"].items():
            spread = stats["workersPerCUDN"]
            if any(count != 4 for count in spread):
                raise ValueError(f"{run['cudns']} CUDNs: expected four distinct {pool} workers per CUDN, got {spread}")

    # The summary retains the threshold parsed by kube-burner even when podLatency is disabled.
    ready_limits = [
        threshold["Threshold"]
        for measurement in config["measurements"]
        for threshold in measurement["LatencyThresholds"] or []
        if threshold["ConditionType"] == "Ready" and threshold["Metric"] == "P99"
    ]
    if not ready_limits:
        if summary.get("workloadFlags", {}).get("podReadyThreshold") == "0s":
            return
        raise ValueError("Missing pod Ready P99 threshold in the benchmark summary")
    limit_ms = min(ready_limits) // 1_000_000
    for run in runs.values():
        p99_ms = run["podReadyP99Milliseconds"]
        if p99_ms > limit_ms:
            raise ValueError(f"{run['cudns']} CUDNs: real pod Ready p99 of {p99_ms} ms "
                             f"exceeds the configured limit of {limit_ms} ms")


if sys.argv[1] == "observe":
    observe()
else:
    verify(sys.argv[2])
PY
}

if [[ "${CUDN_VALIDATE_REAL_PODS:-false}" == "true" ]]; then
  (real_cudn_check observe) &
  observer_pid=$!
  trap 'kill -TERM "$observer_pid" 2>/dev/null || true' EXIT
  for _ in {1..70}; do
    if [[ -s "${ARTIFACT_DIR}/real-cudn-validation.json" ]] || ! kill -0 "$observer_pid" 2>/dev/null; then
      break
    fi
    sleep 1
  done
  if [[ ! -s "${ARTIFACT_DIR}/real-cudn-validation.json" ]]; then
    echo "Real CUDN observer did not start" >&2
    exit 1
  fi
fi

set +o errexit
./run.sh
RUN_EXIT_CODE=$?
set -o errexit

observer_exit_code=0
if [[ -n "${observer_pid:-}" ]]; then
  kill -TERM "$observer_pid" 2>/dev/null || true
  wait "$observer_pid" || observer_exit_code=$?
  trap - EXIT
fi

METRICS_FOLDER="collected-metrics-${UUID}"
if [[ -f ${METRICS_FOLDER}/jobSummary.json ]]; then
  cp -r ${METRICS_FOLDER} "${ARTIFACT_DIR}/"
fi

if [[ ${PPROF} == "true" ]]; then
  cp -r pprof-data "${ARTIFACT_DIR}/"
fi

if [[ "$RUN_EXIT_CODE" -eq 0 && "${CUDN_VALIDATE_REAL_PODS:-false}" == "true" ]]; then
  if [[ "$observer_exit_code" -ne 0 ]]; then
    echo "Real CUDN observer exited with status $observer_exit_code" >&2
    exit "$observer_exit_code"
  fi
  (real_cudn_check verify "${METRICS_FOLDER}/jobSummary.json")
fi

exit ${RUN_EXIT_CODE}
