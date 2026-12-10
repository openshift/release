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
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from threading import Event
from time import monotonic


REAL_NAMESPACES = {name: int(name.removeprefix("cudn-density-")) for name in json.loads(
    (Path(os.environ["SHARED_DIR"]) / "ovn-kwok-real-namespaces.json").read_text())}
ITERATIONS = int(os.environ["ITERATIONS"])
if not REAL_NAMESPACES or any(not 0 <= index < ITERATIONS for index in REAL_NAMESPACES.values()):
    sys.exit("The real namespace list must contain iterations in the benchmark range")
TIERS = {"client": 1, "nginx": 2, "sampleapp": 1}
RESULT = Path(os.environ["ARTIFACT_DIR"]) / "real-cudn-validation.json"
WORKERS = "node-role.kubernetes.io/worker,!node-role.kubernetes.io/infra,!node-role.kubernetes.io/workload,!kwok.x-k8s.io/node"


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


def save(phases):
    # The benchmark can finish while a poll is in progress. Leave a complete
    # snapshot that the CI step can validate after kube-burner exits.
    temporary = RESULT.with_suffix(".tmp")
    temporary.write_text(json.dumps(phases, indent=2) + "\n")
    temporary.replace(RESULT)


def ready_pods(workers):
    selector = f"kube-burner.io/uuid={os.environ['UUID']},!ci.openshift.io/kwok-cudn-pod"
    for pod in json.loads(oc("get", "pods", "-A", "-l", selector, "-o", "json"))["items"]:
        meta = pod["metadata"]
        labels = meta.get("labels", {})
        stage = labels.get("kube-burner.io/runid")
        tier = labels.get("app")
        node = pod["spec"].get("nodeName")
        if not stage or meta["namespace"] not in REAL_NAMESPACES or tier not in TIERS or node not in workers:
            continue
        status = pod.get("status", {})
        ready = next((c["lastTransitionTime"] for c in status.get("conditions", [])
                      if c["type"] == "Ready" and c["status"] == "True"), None)
        if ready and not meta.get("deletionTimestamp"):
            networks = json.loads(meta.get("annotations", {}).get("k8s.ovn.org/pod-networks", "{}"))
            # The kubelet reports the infrastructure IP in status.podIP.
            primary_ips = next((network.get("ip_addresses", []) for network in networks.values()
                                if network.get("role") == "primary"), [])
            if not primary_ips:
                continue
            created = meta["creationTimestamp"]
            yield stage, meta["uid"], {
                "namespace": meta["namespace"], "pod": meta["name"], "tier": tier, "node": node,
                "ip": primary_ips[0].split("/", 1)[0], "created": created, "ready": ready,
                "readyMilliseconds": max(0, int((as_time(ready) - as_time(created)).total_seconds() * 1000)),
            }


def cross_worker_pair(canaries, last_attempt, stage):
    ordered = sorted(canaries, key=lambda ns: last_attempt.get((stage, ns), 0))
    for ns in ordered:
        client = next((p for p in canaries[ns] if p["tier"] == "client"), None)
        if client:
            server = next((p for p in canaries[ns] if p["tier"] == "nginx" and p["node"] != client["node"]), None)
            if server:
                return client, server
    return None


def probe(client, server):
    check = {
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "namespace": client["namespace"],
        "client": client["pod"], "sourceNode": client["node"],
        "server": server["pod"], "destinationNode": server["node"],
    }
    host = f"[{server['ip']}]" if ":" in server["ip"] else server["ip"]
    try:
        code = oc("-n", client["namespace"], "exec", client["pod"], "--",
                  "curl", "--fail", "--silent", "--show-error", "--connect-timeout", "4",
                  "--max-time", "8", "--output", "/dev/null", "--write-out", "%{http_code}",
                  f"http://{host}:8080/").strip()
        check["passed"] = code.startswith("2")
        check["httpStatus"] = code
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        check["passed"] = False
        check["error"] = (error.stderr or "").strip() if isinstance(error.stderr, str) else str(error)
    print(f"Cross-worker HTTP probe: {check}", flush=True)
    return check


def observe():
    stop = Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    workers = {n["metadata"]["name"] for n in json.loads(oc("get", "nodes", "-l", WORKERS, "-o", "json"))["items"]}
    if len(workers) < 2:
        raise ValueError("cross-worker HTTP validation needs at least two real workload workers")
    phases = {}
    save(phases)
    last_probe = {}
    last_attempt = {}
    while not stop.is_set():
        current = defaultdict(lambda: defaultdict(list))
        try:
            for stage, uid, pod in ready_pods(workers):
                phase = phases.setdefault(stage, {"pods": {}, "crossWorkerHTTP": []})
                phase["pods"].setdefault(uid, pod)
                current[stage][pod["namespace"]].append(pod)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            print("Could not list the real CUDN pods. The observer will retry.", flush=True)
        for stage, canaries in current.items():
            now = monotonic()
            if stop.is_set() or now - last_probe.get(stage, -30) < 30:
                continue
            pair = cross_worker_pair(canaries, last_attempt, stage)
            if pair:
                last_probe[stage] = now
                last_attempt[(stage, pair[0]["namespace"])] = now
                phases[stage]["crossWorkerHTTP"].append(probe(*pair))
        if phases:
            save(phases)
        stop.wait(5)


def verify(summary_file):
    summaries = [job for job in json.loads(Path(summary_file).read_text())
                 if job["jobConfig"]["name"] == "cudn-density"]
    phases = json.loads(RESULT.read_text())
    expected = {job["incrementalLoadUUID"]: job["jobConfig"]["jobIterations"]
                for job in summaries if job.get("incrementalLoadUUID")}
    if not expected:
        completed = any(job.get("passed") and not job["jobConfig"].get("incrementalLoad")
                        and job["jobConfig"]["jobIterations"] == ITERATIONS for job in summaries)
        if not completed or len(phases) != 1:
            raise ValueError("Expected one observed CUDN run covering all requested iterations")
        expected = {next(iter(phases)): ITERATIONS}
    if max(expected.values()) != ITERATIONS:
        raise ValueError("kube-burner summary does not cover the requested incremental workload")
    failures = []
    for stage, total in expected.items():
        phase = phases.get(stage, {"pods": {}, "crossWorkerHTTP": []})
        cudns = total // int(os.environ["NAMESPACES_PER_CUDN"])
        phase["cudns"] = cudns
        expected_namespaces = [name for name, index in REAL_NAMESPACES.items() if index < total]
        pods = phase["pods"].values()
        counts = Counter((p["namespace"], p["tier"]) for p in pods)
        missing = {f"{ns}/{tier}": required - counts[(ns, tier)] for ns in expected_namespaces
                   for tier, required in TIERS.items() if counts[(ns, tier)] < required}
        if missing:
            failures.append(f"{cudns} CUDNs: missing Ready observations {missing}")
        if not any(check["passed"] for check in phase["crossWorkerHTTP"]):
            failures.append(f"{cudns} CUDNs: no successful HTTP probe between real workers")
        latencies = sorted(p["readyMilliseconds"] for p in pods)
        phase["podReadySampleCount"] = len(latencies)
        if latencies:
            phase["podReadyP95Milliseconds"] = percentile(latencies, 95)
            phase["podReadyP99Milliseconds"] = percentile(latencies, 99)
            print(f"{cudns} CUDNs: {len(latencies)} real pods, Pod Ready p95 "
                  f"{phase['podReadyP95Milliseconds']} ms, p99 {phase['podReadyP99Milliseconds']} ms", flush=True)
        phases[stage] = phase
    save(phases)
    if failures:
        sys.exit("\n".join(failures))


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
  for attempt in {1..25}; do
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
