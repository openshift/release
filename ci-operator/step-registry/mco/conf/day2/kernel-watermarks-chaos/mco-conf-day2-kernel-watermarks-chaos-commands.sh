#!/bin/bash

set -e
set -u
set -o pipefail

PATTERN="${CHAOS_BALLOON_PATTERN:-ramp:60:2GiB hold:60 free:60 ramp:600:2GiB hold:60 free:120}"
LOOPS="${CHAOS_BALLOON_LOOPS:-0}"
MAX_BYTES="${CHAOS_BALLOON_MAX_BYTES:-2GiB}"
TARGET_NODES="${CHAOS_BALLOON_TARGET_NODES:-}"

function set_proxy () {
    if [ -s "${SHARED_DIR}/proxy-conf.sh" ]; then
        echo "Setting the proxy ${SHARED_DIR}/proxy-conf.sh"
        # shellcheck source=/dev/null
        source "${SHARED_DIR}/proxy-conf.sh"
    else
        echo "No proxy settings"
    fi
}

set_proxy

# Select the masters to run the balloon on. Default: every master, so the
# whole control plane is stressed simultaneously. Set CHAOS_BALLOON_TARGET_NODES
# to a comma-separated list of node names to stress a subset.
if [ -z "${TARGET_NODES}" ]; then
  TARGET_NODES=$(oc get nodes -l node-role.kubernetes.io/master -o jsonpath='{.items[*].metadata.name}')
fi

for node in ${TARGET_NODES//,/ }; do
  echo "Labeling ${node} for memory balloon targeting"
  oc label node "${node}" memory-balloon=target --overwrite
done

TMP="$(mktemp -d)"
cat > "${TMP}/balloon.py" <<'PYEOF'
#!/usr/bin/env python3
"""balloon.py -- simulate transient control-plane memory balloons.

Consumes anonymous memory on a configurable schedule so node-level reclaim
behavior (and its effect on etcd WAL fsync) can be exercised on demand.

Phases are driven by BALLOON_PATTERN, a whitespace-separated list of:

  ramp:<seconds>:<size>   grow RSS linearly to <size> over <seconds>,
                          touching every page as it grows
  hold:<seconds>          keep the current size, re-touching pages so they
                          stay resident
  free:<seconds>          release everything, then settle for <seconds>
  jitter:<seconds>        random sawtooth to random fractions of
                          BALLOON_MAX_BYTES

Sizes accept GiB/MiB/KiB suffixes. BALLOON_LOOPS=0 repeats forever.
"""

import os
import random
import sys
import time

PAGE = 4096
CHUNK = 4 * 1024 * 1024  # 4MiB chunks: glibc mmaps these, so freeing
                         # returns the pages to the OS immediately

DEFAULT_PATTERN = os.environ.get("BALLOON_PATTERN", "ramp:60:2GiB hold:60 free:60 ramp:600:2GiB hold:60 free:120")
LOOPS = int(os.environ.get("BALLOON_LOOPS", "0"))
MAX_BYTES_ENV = os.environ.get("BALLOON_MAX_BYTES", "2GiB")


def parse_size(s):
    s = s.strip()
    for suf, mult in (("gib", 1024 ** 3), ("mib", 1024 ** 2), ("kib", 1024),
                      ("g", 1024 ** 3), ("m", 1024 ** 2), ("k", 1024)):
        if s.lower().endswith(suf):
            return int(float(s[: -len(suf)]) * mult)
    return int(float(s))


def rss_mib():
    try:
        with open("/proc/self/status") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1]) / 1024.0
    except OSError:
        pass
    return -1.0


def log(msg):
    t = time.strftime("%H:%M:%S")
    sys.stdout.write(f"[{t}] rss={rss_mib():7.1f}MiB  {msg}\n")
    sys.stdout.flush()


class Balloon:
    def __init__(self):
        self.chunks = []

    def current(self):
        return sum(len(c) for c in self.chunks)

    @staticmethod
    def _touch(buf):
        for i in range(0, len(buf), PAGE):
            buf[i] = 1

    def _allocate(self, upto):
        cur = self.current()
        while cur < upto:
            take = min(CHUNK, upto - cur)
            b = bytearray(take)
            self._touch(b)
            self.chunks.append(b)
            cur += take

    def ramp(self, target, duration):
        cur = self.current()
        if target <= cur:
            return
        log(f"ramp: {cur / 2**20:.0f}MiB -> {target / 2**20:.0f}MiB over {duration}s")
        ticks = max(1, int(duration))
        t0 = time.time()
        for t in range(1, ticks + 1):
            want = cur + (target - cur) * t // ticks
            self._allocate(want)
            sleep_to = t0 + duration * t / ticks
            delay = sleep_to - time.time()
            if delay > 0:
                time.sleep(delay)
        log(f"ramp: reached {self.current() / 2**20:.0f}MiB")

    def hold(self, seconds):
        log(f"hold: {seconds}s at {self.current() / 2**20:.0f}MiB")
        t_end = time.time() + seconds
        while time.time() < t_end:
            if self.chunks:
                self._touch(random.choice(self.chunks))
            time.sleep(2)

    def free(self, seconds):
        n = len(self.chunks)
        self.chunks = []
        log(f"free: released {n} chunks")
        if seconds:
            time.sleep(seconds)
            log(f"free: settled {seconds}s")

    def jitter(self, seconds, max_bytes):
        log(f"jitter: {seconds}s of random sawtooth up to {max_bytes / 2**20:.0f}MiB")
        t_end = time.time() + seconds
        while time.time() < t_end:
            target = random.randint(1, 8) * max_bytes // 8
            self.ramp(target, random.randint(5, 30))
            self.hold(random.randint(5, 20))
            self.free(random.randint(2, 10))


def run_pattern(balloon, pattern, max_bytes):
    for phase in pattern.split():
        kind, *rest = phase.split(":")
        if kind == "ramp":
            secs, size = int(rest[0]), parse_size(rest[1])
            balloon.ramp(size, secs)
        elif kind == "hold":
            balloon.hold(int(rest[0]))
        elif kind == "free":
            balloon.free(int(rest[0]))
        elif kind == "jitter":
            balloon.jitter(int(rest[0]), max_bytes)
        else:
            raise SystemExit(f"unknown phase: {phase}")


def main():
    max_bytes = parse_size(MAX_BYTES_ENV)
    log(f"balloon starting; pattern='{DEFAULT_PATTERN}' loops={LOOPS} max={max_bytes / 2**20:.0f}MiB")
    balloon = Balloon()
    i = 0
    while True:
        run_pattern(balloon, DEFAULT_PATTERN, max_bytes)
        i += 1
        if LOOPS and i >= LOOPS:
            log("done")
            return


if __name__ == "__main__":
    main()
PYEOF

oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: memory-balloon
EOF

oc create configmap memory-balloon-script \
  --from-file=balloon.py="${TMP}/balloon.py" \
  -n memory-balloon --dry-run=client -o yaml | oc apply -f -

oc apply -f - <<EOF
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: memory-balloon
  namespace: memory-balloon
  labels:
    app: memory-balloon
spec:
  selector:
    matchLabels:
      app: memory-balloon
  template:
    metadata:
      labels:
        app: memory-balloon
    spec:
      nodeSelector:
        memory-balloon: target
      tolerations:
      - key: node-role.kubernetes.io/master
        operator: Exists
        effect: NoSchedule
      containers:
      - name: balloon
        image: registry.access.redhat.com/ubi9/ubi:latest
        command: ["python3", "/opt/balloon/balloon.py"]
        env:
        - name: BALLOON_PATTERN
          value: "${PATTERN}"
        - name: BALLOON_LOOPS
          value: "${LOOPS}"
        - name: BALLOON_MAX_BYTES
          value: "${MAX_BYTES}"
        volumeMounts:
        - name: script
          mountPath: /opt/balloon
          readOnly: true
      volumes:
      - name: script
        configMap:
          name: memory-balloon-script
EOF

echo "Waiting for the memory balloon pods to run..."
oc -n memory-balloon rollout status ds/memory-balloon --timeout=180s

POD=$(oc -n memory-balloon get pods -l app=memory-balloon -o jsonpath='{.items[0].metadata.name}')
sleep 10
echo "Memory balloon is active on $(oc -n memory-balloon get pods -l app=memory-balloon --no-headers | wc -l) master(s); sample pod: ${POD}"
echo "Pattern: ${PATTERN}"
echo "Loops: ${LOOPS}"
oc -n memory-balloon logs "${POD}" | tail -5 || true
