#!/bin/bash

set -e
set -u
set -o pipefail

# kube-apiserver-profile: capture pprof heap and goroutine profiles from
# every kube-apiserver member. Used to attribute kube-apiserver memory
# growth to allocation sites (which watch cache / storage / request path
# is holding the bytes), by comparing profiles captured at different
# phases (pre/post benchmark) and across payload versions.
#
# Each apiserver member is addressed directly through its node IP on the
# secure port. The kube-apiserver serving certificate covers the node IP
# (check-endpoints relies on it), so the admin kubeconfig validates the
# TLS connection; the system:admin identity is authorized for the
# /debug/pprof nonResourceURLs. The heap profile is captured twice:
# with gc=1 (post-GC live memory attribution) and unforced (current
# state including pending garbage).

JUNIT_SUITE="kube-apiserver profile"
JUNIT_TEST="pprof profiles captured from every member"

LABEL="${KUBE_APISERVER_PROFILE_LABEL:-post-benchmark}"

function set_proxy () {
    if [ -s "${SHARED_DIR}/proxy-conf.sh" ]; then
        # shellcheck source=/dev/null
        source "${SHARED_DIR}/proxy-conf.sh"
    fi
}

function create_failed_junit() {
  cat >"${ARTIFACT_DIR}/junit_apiserver_profile.xml" <<EOF
<testsuite name="$1" tests="1" failures="1">
  <testcase name="$2">
    <failure message="">$3
    </failure>
  </testcase>
</testsuite>
EOF
}

function create_passed_junit() {
  cat >"${ARTIFACT_DIR}/junit_apiserver_profile.xml" <<EOF
<testsuite name="$1" tests="1" failures="0">
  <testcase name="$2"/>
</testsuite>
EOF
}

set_proxy

MASTERS=$(oc get nodes -o name -l node-role.kubernetes.io/master)
[ -n "$MASTERS" ] || {
  create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "no master nodes found"
  exit 255
}

OK=0
TOTAL=0
for NODE in $MASTERS; do
  SHORT="${NODE#node/}"
  # kube-apiserver pods are named kube-apiserver-<node>, and the
  # apiserver listens on the node's primary internal IP.
  IP=$(oc get node "$SHORT" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
  TOTAL=$((TOTAL+1))
  echo "Capturing profiles from kube-apiserver on $SHORT ($IP) [$LABEL]"

  OUTDIR="${ARTIFACT_DIR}/apiserver-profile/${LABEL}/${SHORT}"
  mkdir -p "$OUTDIR"

  # Live heap (forced GC first) as human-readable text
  if oc --server="https://${IP}:6443" get --raw '/debug/pprof/heap?debug=1&gc=1' \
      > "${OUTDIR}/heap-live.txt" 2>"${OUTDIR}/heap-live.err"; then
    echo "  heap-live.txt: $(wc -c < "${OUTDIR}/heap-live.txt") bytes"
  else
    echo "  WARNING: live heap profile failed: $(tail -1 "${OUTDIR}/heap-live.err" 2>/dev/null)"
  fi

  # Current heap (no forced GC) as gzip protobuf for offline go tool pprof
  if oc --server="https://${IP}:6443" get --raw '/debug/pprof/heap' \
      > "${OUTDIR}/heap.pb.gz" 2>"${OUTDIR}/heap.err"; then
    echo "  heap.pb.gz: $(wc -c < "${OUTDIR}/heap.pb.gz") bytes"
  else
    echo "  WARNING: binary heap profile failed: $(tail -1 "${OUTDIR}/heap.err" 2>/dev/null)"
  fi

  # Goroutine dump (text) for count and stuck-scan sanity
  if oc --server="https://${IP}:6443" get --raw '/debug/pprof/goroutine?debug=1' \
      > "${OUTDIR}/goroutine.txt" 2>/dev/null; then
    echo "  goroutine.txt: $(grep -c '^goroutine ' "${OUTDIR}/goroutine.txt" 2>/dev/null || echo '?') goroutines"
  else
    echo "  WARNING: goroutine profile failed"
  fi

  # allocs profile over a short window shows the hot allocation paths
  if oc --server="https://${IP}:6443" get --raw '/debug/pprof/allocs?debug=1' \
      > "${OUTDIR}/allocs.txt" 2>/dev/null; then
    echo "  allocs.txt: $(wc -c < "${OUTDIR}/allocs.txt") bytes"
  else
    echo "  WARNING: allocs profile failed"
  fi

  # A member counts as captured if at least the live heap text exists
  # and is non-trivial.
  if [ -s "${OUTDIR}/heap-live.txt" ] && [ "$(wc -c < "${OUTDIR}/heap-live.txt")" -gt 1000 ]; then
    OK=$((OK+1))
  fi
done

if [ "$OK" -eq "$TOTAL" ]; then
  create_passed_junit "$JUNIT_SUITE" "$JUNIT_TEST"
else
  create_failed_junit "$JUNIT_SUITE" "$JUNIT_TEST" "Captured live heap profiles from ${OK}/${TOTAL} kube-apiserver members (label: ${LABEL})"
  exit 255
fi
