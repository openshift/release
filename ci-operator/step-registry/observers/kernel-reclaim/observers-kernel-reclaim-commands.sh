#!/bin/bash

set -e
set -u
set -o pipefail

# observers-kernel-reclaim: sample memory-reclaim and etcd fsync signals
# for the whole life of the job, writing a CSV that shows whether
# transient memory pressure is being absorbed by background reclaim
# (tuned) or stalling etcd through direct reclaim (untuned).
#
# Observers start before the cluster exists, so we must wait for the
# shared kubeconfig and retry token minting until the monitoring stack
# is rolled out.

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
THANOS=""

mint() {
  # (Re-)acquire a monitoring token and the thanos host. Retries are
  # cheap and expected until the cluster and its monitoring stack are up.
  TOKEN=$(oc create token -n openshift-monitoring prometheus-k8s --duration=24h 2>/dev/null) || TOKEN=""
  if [ -n "${TOKEN}" ]; then
    THANOS=$(oc get route thanos-querier -n openshift-monitoring -o jsonpath='{.spec.host}' 2>/dev/null) || THANOS=""
  fi
}

query() {
  # query <promql>  -> lines of "series<TAB>value"
  if [ -z "${THANOS}" ]; then
    return 1
  fi
  curl -s --max-time 20 -H "Authorization: Bearer ${TOKEN}" \
    "https://${THANOS}/api/v1/query" --data-urlencode "query=$1" | parse
}

record() {
  # record <kind> <promql>
  local ts kind promql
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kind=$1
  promql=$2
  query "${promql}" | while IFS=$'\t' read -r series value; do
    [ -n "${series}" ] || continue
    echo "${ts},${kind},${series},${value}" >> "${OUT}"
  done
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
while true; do
  if [ -z "${THANOS}" ]; then
    mint
    if [ -n "${THANOS}" ]; then
      echo "$(date -u +%Y-%m-%dT%H:%M:%SZ),status,observer,thanos-connected" >> "${OUT}"
    else
      echo "$(date -u +%Y-%m-%dT%H:%M:%SZ),status,observer,waiting-for-monitoring" >> "${OUT}"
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
  sleep "${INTERVAL}"
done
