#!/bin/bash

set -e
set -u
set -o pipefail

# observers-apiserver-memory: sample the kube-apiserver Go runtime and
# container memory breakdown for the whole life of the job, writing a
# CSV that separates where memory lives: heap in use, heap reserved but
# idle/released, stacks, runtime metadata, and container page cache vs
# RSS. Used to attribute kube-apiserver memory differences between
# payload versions to a mechanism (live data grew vs GC returns less vs
# page cache) rather than a single total.
#
# Observers start before the cluster exists, so we wait for the shared
# kubeconfig and retry token minting until the monitoring stack is
# rolled out. Queries go to the prometheus-k8s ROUTE with a
# prometheus-k8s service-account token; -k is required because the
# route's certificate is signed by the cluster's own ingress CA.
# Failures are recorded as status rows so they can never be silent.

OUT="${ARTIFACT_DIR}/apiserver-memory-samples.csv"
INTERVAL="${OBSERVER_APISERVER_MEMORY_INTERVAL:-30}"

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
    series = m.get("instance") or m.get("node") or m.get("pod") or m.get("job") or "?"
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
  TOKEN=$(oc create token -n openshift-monitoring prometheus-k8s --duration=24h 2>/dev/null) || TOKEN=""
  if [ -n "${TOKEN}" ]; then
    PROMHOST=$(oc get route prometheus-k8s -n openshift-monitoring -o jsonpath='{.spec.host}' 2>/dev/null) || PROMHOST=""
  fi
}

note() {
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ),status,observer,$1" >> "${OUT}"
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
  parse < "${tmp}" | while IFS=$'\t' read -r series value; do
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

  # Go runtime heap: in use, idle, released back to the OS, and total
  record go_heap_inuse 'go_memstats_heap_inuse_bytes{apiserver="kube-apiserver"}'
  record go_heap_idle 'go_memstats_heap_idle_bytes{apiserver="kube-apiserver"}'
  record go_heap_released 'go_memstats_heap_released_bytes{apiserver="kube-apiserver"}'
  record go_heap_alloc 'go_memstats_heap_alloc_bytes{apiserver="kube-apiserver"}'
  record go_heap_objects 'go_memstats_heap_objects{apiserver="kube-apiserver"}'
  # Runtime metadata: stacks, GC structures, span/mcache caches, other
  record go_stack_inuse 'go_memstats_stack_inuse_bytes{apiserver="kube-apiserver"}'
  record go_gc_sys 'go_memstats_gc_sys_bytes{apiserver="kube-apiserver"}'
  record go_mspan_inuse 'go_memstats_mspan_inuse_bytes{apiserver="kube-apiserver"}'
  record go_mcache_inuse 'go_memstats_mcache_inuse_bytes{apiserver="kube-apiserver"}'
  record go_other_sys 'go_memstats_other_sys_bytes{apiserver="kube-apiserver"}'
  # Container-level split from cAdvisor (pod-slice: entire pod incl page
  # cache) and per-container RSS/cache
  record kas_pod_usage 'container_memory_usage_bytes{namespace="openshift-kube-apiserver",pod=~"kube-apiserver-.*",container=""}'
  record kas_container_rss 'container_memory_rss{namespace="openshift-kube-apiserver",pod=~"kube-apiserver-.*",container="kube-apiserver"}'
  record kas_container_cache 'container_memory_cache{namespace="openshift-kube-apiserver",pod=~"kube-apiserver-.*",container="kube-apiserver"}'
  # Object counts driving the caches: stored objects per resource (sum
  # for cardinality safety) and goroutines
  # storage objects: aggregate by scrape job (kube-apiserver, and any
  # aggregated apiserver), robust to per-metric label schemes
  record apiserver_storage_objects 'sum by (job) (apiserver_storage_objects)'
  record go_goroutines 'go_goroutines{apiserver="kube-apiserver"}'

  sleep "${INTERVAL}"
done
