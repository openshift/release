#!/bin/bash

set -e
set -u
set -o pipefail

# kube-apiserver-profile-post: capture pprof heap and goroutine profiles
# from every kube-apiserver member, labeled post-benchmark. Used to
# attribute kube-apiserver memory growth to allocation sites by
# comparing profiles captured at different phases and across payload
# versions.
#
# Each capture runs ON the master node itself through `oc debug`
# (hostNetwork on the target node): step pods cannot reach
# <node-ip>:6443 directly (blocked; observed as i/o timeout in
# rehearsal 2135790485082476544), but from the node the connection is
# localhost-class. The admin kubeconfig is delivered to the node
# base64-encoded on the debug command line (never piped via stdin) and
# the node's own /usr/bin/oc fetches the profiles from the local
# apiserver, which also makes each profile attributable to a specific
# member (the kube-apiserver serving certificate covers the node IP).
#
# The heap profile is captured twice: with gc=1 (post-GC live memory
# attribution) as readable text, and unforced as a gzip protobuf for
# offline "go tool pprof".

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
  IP=$(oc get node "$SHORT" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
  TOTAL=$((TOTAL+1))
  echo "Capturing profiles from kube-apiserver on $SHORT ($IP) [$LABEL]"

  OUTDIR="${ARTIFACT_DIR}/apiserver-profile/${LABEL}/${SHORT}"
  mkdir -p "$OUTDIR"

  # Runs on the node: decode the kubeconfig, then use the host's oc to
  # fetch each profile from the local apiserver.
  # Inner script: decode the admin kubeconfig and the apiserver address,
  # then use the host's oc to fetch each profile from the local apiserver.
  # The script itself travels base64-encoded on the command line so no
  # quoting or variable-expansion surprises are possible (the outer shell
  # never sees the inner script's text).
  cat > /tmp/memprofile-inner.sh <<'INNER'
set -e
echo "$KC_B64" | base64 -d > /tmp/memprofile-kubeconfig 2>/dev/null
export KUBECONFIG=/tmp/memprofile-kubeconfig
OC="/usr/bin/oc --insecure-skip-tls-verify --server=https://$NODE_IP:6443"
# Capture the unforced protobuf FIRST: the gc=1 fetch forces a GC and a
# later unforced capture would then just re-read the same post-GC state
# (observed: byte-identical totals in rehearsal), erasing the
# live-vs-garbage distinction between the two.
for ep in "heap.pb.gz:/debug/pprof/heap" "heap-live.txt:/debug/pprof/heap?debug=1&gc=1" "goroutine.txt:/debug/pprof/goroutine?debug=1" "allocs.txt:/debug/pprof/allocs?debug=1"; do
  out="${ep%%:*}"; path="${ep#*:}"
  if $OC get --raw "$path" > "/tmp/memprofile-$out" 2>"/tmp/memprofile-$out.err"; then
    echo "CAPTURED $out $(wc -c < /tmp/memprofile-$out)"
  else
    echo "FAILED $out: $(tail -1 /tmp/memprofile-$out.err 2>/dev/null)"
  fi
done
rm -f /tmp/memprofile-kubeconfig
INNER
  INNER_B64=$(base64 -w0 /tmp/memprofile-inner.sh)

  KC_B64=$(base64 -w0 "${KUBECONFIG}")

  oc -n default debug -q "$NODE" -- chroot /host env KC_B64="$KC_B64" NODE_IP="$IP" \
    sh -c "echo $INNER_B64 | base64 -d | sh" \
    > "${OUTDIR}/capture.log" 2>&1 || true
  rm -f /tmp/memprofile-inner.sh
  cat "${OUTDIR}/capture.log"

  # Pull the artifacts off the node.
  for f in heap-live.txt heap.pb.gz goroutine.txt allocs.txt; do
    if oc -n default debug -q "$NODE" -- chroot /host cat "/tmp/memprofile-$f" \
        > "${OUTDIR}/$f" 2>/dev/null && [ -s "${OUTDIR}/$f" ]; then
      echo "  $f: $(wc -c < "${OUTDIR}/$f") bytes"
    else
      echo "  WARNING: $f missing or empty"
      rm -f "${OUTDIR}/$f"
    fi
  done
  # Clean up the node-side temp files.
  oc -n default debug -q "$NODE" -- chroot /host sh -c \
    'rm -f /tmp/memprofile-*' >/dev/null 2>&1 || true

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
