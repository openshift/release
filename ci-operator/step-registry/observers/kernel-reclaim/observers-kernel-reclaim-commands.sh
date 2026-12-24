#!/bin/bash

set -e
set -u
set -o pipefail

# observers-kernel-reclaim: sample memory-reclaim and etcd fsync signals
# for the whole life of the job, writing a CSV that shows whether
# transient memory pressure is being absorbed by background reclaim
# (tuned) or stalling etcd through direct reclaim (untuned).
#
# Observers start before the cluster exists, so we wait for the shared
# kubeconfig and retry token minting until the monitoring stack is
# rolled out. Queries go to the prometheus-k8s ROUTE with a
# prometheus-k8s service-account token, following the pattern proven by
# the network-mtu-migration step; -k is required because the route's
# certificate is signed by the cluster's own ingress CA. Failures are
# recorded as status rows in the CSV so they can never be silent.

OUT="${ARTIFACT_DIR}/kernel-reclaim-samples.csv"
INTERVAL="${OBSERVER_KERNEL_RECLAIM_INTERVAL:-30}"

function set_proxy () {
    if [ -s "${SHARED_DIR}/proxy-conf.sh" ]; then
        # shellcheck source=/dev/null
        source "${SHARED_DIR}/proxy-conf.sh"
    fi
}

set_proxy

echo "ts,kind,series,value" > "${OUT}"

PARSE_PY="$(mktemp /tmp/parse.XXXXXX.py)"
cat > "${PARSE_PY}" <<'PYEOF'
import json
import sys

try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for r in d.get("data", {}).get("result", []):
    m = r.get("metric", {})
    series = m.get("instance") or m.get("node") or "?"
    try:
        value = r["value"][1]
    except (KeyError, IndexError):
        continue
    print(series + "\t" + str(value))
PYEOF

parse() {
  python3 "${PARSE_PY}"
}

TOKEN=""
PROMHOST=""

mint() {
  # (Re-)acquire a monitoring token and the prometheus route host.
  # Retries are cheap and expected until the cluster and its
  # monitoring stack are up.
  TOKEN=$(oc create token -n openshift-monitoring prometheus-k8s --duration=24h 2>/dev/null) || TOKEN=""
  if [ -n "${TOKEN}" ]; then
    PROMHOST=$(oc get route prometheus-k8s -n openshift-monitoring -o jsonpath='{.spec.host}' 2>/dev/null) || PROMHOST=""
  fi
}

note() {
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ),status,observer,$1" >> "${OUT}"
}

query() {
  # query <promql> -> lines of "series<TAB>value"
  if [ -z "${PROMHOST}" ]; then
    return 1
  fi
  curl -sk --max-time 20 -H "Authorization: Bearer ${TOKEN}" \
    "https://${PROMHOST}/api/v1/query" --data-urlencode "query=$1"
}

record() {
  # record <kind> <promql>
  local ts kind promql http
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kind=$1
  promql=$2
  local tmp
  tmp=$(mktemp)
  http=$(curl -sk --max-time 20 -o "${tmp}" -w '%{http_code}' \
    -H "Authorization: Bearer ${TOKEN}" \
    "https://${PROMHOST}/api/v1/query" --data-urlencode "query=${promql}") || http="000"
  if [ "${http}" != "200" ]; then
    note "query-http-${http:-000}-${kind}"
    rm -f "${tmp}"
    return 0
  fi
  python3 "${PARSE_PY}" < "${tmp}" | while IFS=$'\t' read -r series value; do
    [ -n "${series}" ] || continue
    echo "${ts},${kind},${series},${value}" >> "${OUT}"
  done
  rm -f "${tmp}"
}

# Wait for the cluster kubeconfig to exist (observers start before install).
echo "waiting for kubeconfig: KUBECONFIG=${KUBECONFIG:-unset}"
n=0
while [ ! -f "${KUBECONFIG:-/nonexistent}" ] && [ "${n}" -lt 240 ]; do
  sleep 30
  n=$((n + 1))
done
if [ -f "${KUBECONFIG:-/nonexistent}" ]; then
  echo "kubeconfig available after $((n * 30))s"
else
  echo "WARNING: kubeconfig never appeared; observer will keep retrying"
fi

echo "observer sampling: interval=${INTERVAL}s"
errcount=0
while true; do
  if [ -z "${PROMHOST}" ]; then
    mint
    if [ -n "${PROMHOST}" ]; then
      note "prometheus-connected"
    else
      note "waiting-for-monitoring"
    fi
  fi
  # major faults per second, per node
  record pgmajfault_ps 'sum by (instance) (rate(node_vmstat_pgmajfault{job="node-exporter"}[2m]))'
  # available memory per node
  record memavailable 'node_memory_MemAvailable_bytes{job="node-exporter"}'
  # etcd WAL fsync p99 per member
  record etcd_fsync_p99_ms 'histogram_quantile(0.99, sum by (instance, le) (rate(etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd"}[2m]))) * 1000'
  # etcd WAL fsync average per member
  record etcd_fsync_avg_ms '(sum by (instance) (rate(etcd_disk_wal_fsync_duration_seconds_sum{job="etcd"}[2m])) / sum by (instance) (rate(etcd_disk_wal_fsync_duration_seconds_count{job="etcd"}[2m]))) * 1000'
  # kube-apiserver Go heap (the GOMEMLIMIT arm's headline metric: the heap
  # should plateau at/below the configured limit instead of growing unbounded).
  # In OCP the kube-apiserver scrape target is job="apiserver" with the
  # apiserver="kube-apiserver" label (NOT job="kube-apiserver").
  record kas_heap_bytes 'go_memstats_heap_inuse_bytes{apiserver="kube-apiserver"}'
  # Go runtime soft memory limit (go_gc_gomemlimit_bytes): equals the
  # GOMEMLIMIT value (4GiB) when set and MaxInt64 when unset, so its value
  # across the run proves whether the env var survived operator re-renders.
  # (go_memstats_limit is not exposed by this payload's Go collector.)
  record kas_memlimit_bytes 'go_gc_gomemlimit_bytes{apiserver="kube-apiserver"}'
  # fraction of CPU spent in GC: the cost of bounding the heap
  # (go_gc_cpu_fraction is not exposed by this payload's Go collector)
  record kas_gc_cpu_fraction '(sum by (instance) (rate(go_cpu_classes_gc_total_cpu_seconds_total{apiserver="kube-apiserver"}[2m]))) / (sum by (instance) (rate(go_cpu_classes_total_cpu_seconds_total{apiserver="kube-apiserver"}[2m])))'
  # apiserver working set per pod, for comparison with the heap
  record kas_wset_bytes 'container_memory_working_set_bytes{namespace="openshift-kube-apiserver",pod=~"kube-apiserver-.*",container="kube-apiserver"}'
  sleep "${INTERVAL}"
done
