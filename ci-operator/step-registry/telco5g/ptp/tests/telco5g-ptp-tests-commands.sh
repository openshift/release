#!/bin/bash


# Keep a per-phase log in the job artifacts; ci-operator uploads it to Prow.
if [[ -n "${ARTIFACT_DIR:-}" ]]; then
  exec > >(tee -a "${ARTIFACT_DIR}/tests.log") 2>&1
fi
if [[ "${RUN_ON_HYPERVISOR:-false}" != "true" ]]; then
  set -o nounset
  set -o errexit
  set -o pipefail

  if [ -x "$HOME/fix_uid.sh" ]; then
    "$HOME/fix_uid.sh"
  fi

  # Emit a machine-readable step marker for log scrapers. The timestamp is UTC.
  step_marker() {
    local timestamp was_tracing=false
    [[ $- == *x* ]] && was_tracing=true
    { set +x; } 2>/dev/null
    timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '[STEP] %s - %s\n' "${timestamp}" "$*"
    if ${was_tracing}; then set -x; fi
  }

  step_marker "Configure hypervisor access"

  # When the launcher runs on the hypervisor itself (local phase commands),
  # run the same commands locally instead of over SSH.
  if [[ "${HYPERVISOR_LOCAL:-false}" == "true" ]]; then
    hv_ssh() { bash -c "$*"; }
  else
    CLUSTER_HV_IP="$(cat "$SHARED_DIR/hv-ip" 2>/dev/null || echo 10.6.34.246)"
    BASTION_IP="$(cat /var/run/bastion-ip/bastionip)"
    BASTION_USER="$(cat /var/run/bastion-user/bastionuser)"
    SSH_PKEY="${HOME}/key"
    cp /var/run/ci-key/cikey "$SSH_PKEY"
    chmod 600 "$SSH_PKEY"
    COMMON_SSH_ARGS="-o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o ServerAliveInterval=30"
    hv_ssh() {
      ssh -i "${SSH_PKEY}" ${COMMON_SSH_ARGS} -C -o BatchMode=yes \
        -o "ProxyCommand=ssh -i ${SSH_PKEY} ${COMMON_SSH_ARGS} -o BatchMode=yes -W %h:%p -q ${BASTION_USER}@${BASTION_IP}" \
        "kni@${CLUSTER_HV_IP}" "$@"
    }
  fi

  # Session lock shared by the PTP phases. The owning pod refreshes a heartbeat
  # while its phase runs; a lock whose container is gone or whose heartbeat
  # stopped is reclaimed, so a cancelled job does not block the next one.
  SESSION_LOCK="\$HOME/ptp-session.lock"
  SESSION_HEARTBEAT="\$HOME/ptp-session.beat"
  SESSION_STALE_SECONDS="${SESSION_STALE_SECONDS:-180}"
  SESSION_WAIT_SECONDS="${SESSION_WAIT_SECONDS:-600}"
  JOB_ID="${BUILD_ID:-${PROW_JOB_ID:-local-$(date +%s)-$$}}"
  PHASE=tests
  CONTAINER=telco5g-ptp-tests

  session_field() {
    hv_ssh "sed -n 's/^$1=//p' ${SESSION_LOCK} 2>/dev/null" || true
  }

  session_lock_write() {
    hv_ssh "printf 'job=%s\nphase=%s\ncontainer=%s\nstarted=%s\n' '${JOB_ID}' '${PHASE}' '${CONTAINER}' '$(date +%s)' > ${SESSION_LOCK} && date +%s > ${SESSION_HEARTBEAT}"
  }

  session_lock_acquire() {
    local owner container phase beat age deadline
    deadline=$((SECONDS + SESSION_WAIT_SECONDS))
    while hv_ssh "test -f ${SESSION_LOCK}"; do
      owner="$(session_field job)"
      container="$(session_field container)"
      phase="$(session_field phase)"
      if [[ "${owner}" == "${JOB_ID}" ]]; then
        echo "INFO: session lock already owned by this job (${JOB_ID})"
        session_lock_write
        return 0
      fi
      if [[ -n "${container}" ]] && ! hv_ssh "podman container exists ${container} >/dev/null 2>&1"; then
        echo "INFO: reclaiming the session lock: phase '${phase}' container ${container} no longer exists"
      else
        beat="$(hv_ssh "cat ${SESSION_HEARTBEAT} 2>/dev/null" || true)"
        age=999999
        if [[ "${beat}" =~ ^[0-9]+$ ]]; then age=$(( $(date +%s) - beat )); fi
        if (( age > SESSION_STALE_SECONDS )); then
          echo "INFO: reclaiming the session lock: job ${owner} phase '${phase}' has no heartbeat for ${age}s"
        elif (( SECONDS > deadline )); then
          echo "ERROR: job ${owner} is running phase '${phase}' on the hypervisor (heartbeat ${age}s ago)"
          return 1
        else
          echo "Waiting for job ${owner} (phase ${phase}, heartbeat ${age}s ago) to finish..."
          sleep 20
          continue
        fi
      fi
      # Reclaim: stop what the previous owner left behind so it stops using the
      # cluster before this phase starts.
      if [[ -n "${container}" && "${container}" != "${CONTAINER}" ]]; then
        hv_ssh "podman rm -f ${container} >/dev/null 2>&1 || true"
      fi
      session_lock_write
      return 0
    done
    session_lock_write
  }

  session_heartbeat_start() {
    (
      while true; do
        hv_ssh "date +%s > ${SESSION_HEARTBEAT}" >/dev/null 2>&1 || true
        sleep 20
      done
    ) &
    SESSION_HEARTBEAT_PID=$!
  }

  session_heartbeat_stop() {
    if [[ -n "${SESSION_HEARTBEAT_PID:-}" ]]; then
      kill "${SESSION_HEARTBEAT_PID}" 2>/dev/null || true
      wait "${SESSION_HEARTBEAT_PID}" 2>/dev/null || true
    fi
  }

  session_lock_release() {
    session_heartbeat_stop
    if [[ "$(session_field job)" == "${JOB_ID}" ]]; then
      hv_ssh "rm -f ${SESSION_LOCK} ${SESSION_HEARTBEAT}" >/dev/null 2>&1 || true
    fi
  }
  # Optional log relay for web clients. It is started only for the tests
  # container and stopped when the phase exits.
  relay_start() {
    local bind="${PTP_LOG_RELAY_BIND:-0.0.0.0}"
    local port="${PTP_LOG_RELAY_PORT:-8080}"
    local token="${PTP_LOG_RELAY_TOKEN:-}"
    local relay_args
    relay_args="$(printf '%q ' --bind "${bind}" --port "${port}")"
    if [[ -n "${token}" ]]; then
      relay_args+="$(printf '%q ' --token "${token}")"
    fi
    relay_stop
    if ! hv_ssh "cat > ~/runner/telco5g-ptp-log-relay.py" < /tmp/telco5g-ptp-log-relay.py; then
      echo "[WARNING] unable to copy the PTP log relay to the hypervisor"
      return 0
    fi
    if ! hv_ssh "command -v python3 >/dev/null 2>&1"; then
      echo "[WARNING] python3 is not available on the hypervisor; the PTP log relay is disabled"
      return 0
    fi
    if ! hv_ssh "nohup python3 -u ~/runner/telco5g-ptp-log-relay.py ${relay_args}< /dev/null > ~/runner/log-relay.log 2>&1 & echo \$! > ~/runner/log-relay.pid"; then
      echo "[WARNING] unable to start the PTP log relay (see ~/runner/log-relay.log)"
      return 0
    fi
    if ! hv_ssh "for i in \$(seq 1 10); do curl -fsS --max-time 2 http://127.0.0.1:${port}/v1/health >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1"; then
      echo "[WARNING] the PTP log relay did not become ready; its log follows"
      hv_ssh "cat ~/runner/log-relay.log 2>/dev/null || true"
      relay_stop
      return 0
    fi
    echo "[INFO] PTP log relay available at http://${CLUSTER_HV_IP:-10.6.34.246}:${port}/v1/logs/tests (allow ${port}/tcp in the hypervisor firewall)"
  }

  relay_stop() {
    hv_ssh "if [ -f ~/runner/log-relay.pid ]; then kill \$(cat ~/runner/log-relay.pid) 2>/dev/null || true; rm -f ~/runner/log-relay.pid; fi; pkill -f '[t]elco5g-ptp-log-relay' 2>/dev/null || true" >/dev/null 2>&1 || true
  }

  cat > /tmp/telco5g-ptp-log-relay.py <<'RELAY'
#!/usr/bin/env python3
"""Temporary HTTP relay that streams logs of the PTP phase containers.

It is started by the tests step before the test container and stopped when the
test finishes, so it is only reachable while the test is running. It never
exposes the podman API: it only runs `podman logs --follow` for an allowlisted
set of containers.
"""

import argparse
import hmac
import json
import os
import re
import signal
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn
from urllib.parse import parse_qs, urlparse

PHASES = {
    "cluster-setup": "telco5g-ptp-cluster-setup",
    "tests": "telco5g-ptp-tests",
    "gather": "telco5g-ptp-gather",
}
class ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True


PODMAN = os.environ.get("PODMAN_BIN", "podman")
TOKEN = ""
CHILDREN = set()
CHILDREN_LOCK = threading.Lock()


def podman_inspect(name):
    try:
        result = subprocess.run(
            [
                PODMAN,
                "container",
                "inspect",
                "--format",
                "{{.State.Running}}|{{.State.StartedAt}}|{{.State.ExitCode}}",
                name,
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            universal_newlines=True,
            timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return {"exists": False, "running": False, "started": "", "exitCode": None}
    if result.returncode != 0:
        return {"exists": False, "running": False, "started": "", "exitCode": None}
    fields = result.stdout.strip().split("|")
    exit_code = fields[2] if len(fields) > 2 else ""
    return {
        "exists": True,
        "running": bool(fields and fields[0] == "true"),
        "started": fields[1] if len(fields) > 1 else "",
        "exitCode": int(exit_code) if exit_code.lstrip("-").isdigit() else None,
    }


def stop_children(*_args):
    with CHILDREN_LOCK:
        for child in list(CHILDREN):
            child.terminate()
    sys.exit(0)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    server_version = "ptp-log-relay"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    def _cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, OPTIONS")
        self.send_header(
            "Access-Control-Allow-Headers", "Authorization, Last-Event-ID"
        )
        self.send_header("Cache-Control", "no-store")

    def _json(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self._cors()
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self, query):
        if not TOKEN:
            return True
        header = self.headers.get("Authorization", "")
        if header.startswith("Bearer ") and hmac.compare_digest(
            header[len("Bearer ") :], TOKEN
        ):
            return True
        return hmac.compare_digest(query.get("token", [""])[0], TOKEN)

    def do_OPTIONS(self):
        self.send_response(204)
        self._cors()
        self.end_headers()

    def do_GET(self):
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)
        if not self._authorized(query):
            self._json(401, {"error": "unauthorized"})
            return
        if parsed.path == "/v1/health":
            self._json(200, {"ok": True})
        elif parsed.path == "/v1/containers":
            self._json(
                200,
                {
                    "containers": [
                        dict(name=name, phase=phase, **podman_inspect(name))
                        for phase, name in PHASES.items()
                    ]
                },
            )
        elif parsed.path.startswith("/v1/logs/"):
            self._stream_logs(parsed.path[len("/v1/logs/") :], query)
        else:
            self._json(404, {"error": "not found"})

    def _stream_logs(self, phase, query):
        name = PHASES.get(phase)
        if not name:
            self._json(404, {"error": "unknown phase"})
            return
        state = podman_inspect(name)
        if not state["exists"] or not state["running"]:
            self._json(409, {"error": "container is not running", "phase": phase})
            return
        try:
            tail = int(query.get("tail", ["0"])[0])
            if tail < 0:
                raise ValueError
        except ValueError:
            self._json(400, {"error": "invalid tail"})
            return
        since = query.get("since", [""])[0]
        if since and not re.fullmatch(r"[0-9T:.+\-Z]{4,40}|\d+[smhd]", since):
            self._json(400, {"error": "invalid since"})
            return

        command = [PODMAN, "logs", "--follow", "--tail", str(tail)]
        if since:
            command.extend(["--since", since])
        command.append(name)
        child = subprocess.Popen(
            command,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            universal_newlines=True,
            bufsize=1,
        )
        with CHILDREN_LOCK:
            CHILDREN.add(child)

        sse = "text/event-stream" in self.headers.get("Accept", "")
        self.send_response(200)
        if sse:
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("X-Accel-Buffering", "no")
        else:
            self.send_header("Content-Type", "text/plain; charset=utf-8")
        self._cors()
        self.end_headers()

        try:
            for line in child.stdout:
                if sse:
                    self.wfile.write(
                        ("data: " + line.rstrip("\n") + "\n\n").encode()
                    )
                else:
                    self.wfile.write(line.encode())
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
            with CHILDREN_LOCK:
                CHILDREN.discard(child)

        if sse:
            try:
                self.wfile.write(
                    ('event: end\ndata: {"exitCode": %s}\n\n' % child.returncode).encode()
                )
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass


def main():
    global TOKEN
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--bind", default=os.environ.get("PTP_LOG_RELAY_BIND", "0.0.0.0")
    )
    parser.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("PTP_LOG_RELAY_PORT", "8080")),
    )
    parser.add_argument("--token", default=os.environ.get("PTP_LOG_RELAY_TOKEN", ""))
    args = parser.parse_args()
    TOKEN = args.token
    if not TOKEN:
        print(
            "WARNING: no relay token configured; log streams are unauthenticated",
            file=sys.stderr,
        )
    signal.signal(signal.SIGTERM, stop_children)
    signal.signal(signal.SIGINT, stop_children)
    server = ThreadingHTTPServer((args.bind, args.port), Handler)
    print("listening on %s:%d" % (args.bind, args.port), file=sys.stderr)
    server.serve_forever()


if __name__ == "__main__":
    main()
RELAY

  trap 'relay_stop || true; session_lock_release || true' EXIT
  step_marker "Acquire the PTP session lock"
  session_lock_acquire || exit 1
  session_heartbeat_start

  step_marker "Prepare the hypervisor runner directory"

  # Start from a clean runner directory, copy the test script and the CI environment,
  # then run the test shell there in the background. The seed step can leave
  # files owned outside the kni UID mapping, so a plain rm -rf as kni is not enough.
  if ! hv_ssh "podman unshare rm -rf ~/runner 2>/dev/null"; then
    hv_ssh "sudo -n rm -rf ~/runner" \
      || { echo "ERROR: unable to clean up ~/runner on the hypervisor"; exit 1; }
  fi
  hv_ssh "mkdir -p ~/runner/shared ~/runner/artifacts ~/runner/output"
  # v18 scans the GNSS stream for GNRMC instead of only the first line, so
  # IfPTPCaps.GnssDevice is populated even when UBX binary records come first.
  export L2_DISCOVERY_IMAGE="${L2_DISCOVERY_IMAGE:-quay.io/redhat-cne/l2discovery:v18}"
  # Keep the Ginkgo suite timeout below the step timeout so a hung suite fails
  # with a stack trace instead of being killed by ci-operator.
  export GINKGO_TIMEOUT="${GINKGO_TIMEOUT:-2h30m}"
  {
    for var in T5CI_VERSION T5CI_JOB_TYPE T5CI_DEPLOY_UPSTREAM E2E_TESTS_CONFIG L2_DISCOVERY_IMAGE PTP_OPERATOR_IMAGE LINUXPTP_DAEMON_IMAGE KUBE_RBAC_PROXY_IMAGE SIDECAR_EVENT_IMAGE ENABLE_EVENT_AUTH CONSUMER_IMG EVENT_CONSUMER_REPO EVENT_CONSUMER_BRANCH TEST_REPO TEST_BRANCH PTP_REPO PTP_UNDER_TEST_BRANCH DAEMON_REPO DAEMON_BRANCH CEP_REPO CEP_BRANCH SKIP_INTERFACES COLLECT_POD_LOGS PTP_LOG_LEVEL PTP_TEST_MODES PTP_TEST_KIND GINKGO_TIMEOUT NAMESPACE JOB_NAME JOB_SPEC BUILD_ID PROW_JOB_ID; do
      if [[ -n "${!var:-}" ]]; then
        printf 'export %s=%q\n' "$var" "${!var}"
      fi
    done
  } > "$SHARED_DIR/ci.env"
  cat > "$SHARED_DIR/telco5g-ptp-tests-commands.sh" <<'TEST_SCRIPT'
#!/bin/bash
set -x
set -o nounset
set -o errexit
set -o pipefail

# Load the CI environment copied by the launcher (the test runs on the hypervisor).
if [[ -f "$SHARED_DIR/ci.env" ]]; then
  source "$SHARED_DIR/ci.env"
fi

# The CI container runs with a random UID that has no passwd entry. ssh needs
# one to resolve the local user, otherwise it exits with "No user exists for uid".
if [ -x "$HOME/fix_uid.sh" ]; then
  "$HOME/fix_uid.sh"
fi

# Emit a machine-readable step marker for log scrapers. The timestamp is UTC.
step_marker() {
  local timestamp was_tracing=false
  [[ $- == *x* ]] && was_tracing=true
  { set +x; } 2>/dev/null
  timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '[STEP] %s - %s\n' "${timestamp}" "$*"
  if ${was_tracing}; then set -x; fi
}

step_marker "Load the PTP test configuration"

# ===========================================================================
# CONFIGURATION
# Override any of these environment variables to customize the CI run.
# All have sensible defaults — no changes needed for standard nightly CI.
# ===========================================================================

# --- OCP version under test ---
# In CI this is set by the job definition. For local/manual runs, set it
# to the release you are testing against (e.g. "4.22", "5.0").
export T5CI_VERSION="${T5CI_VERSION:-5.0}"

# --- cloud-event-proxy (CEP) build/deploy method (version-dependent) ---
# 5.1+ : CEPv2 is built from linuxptp-daemon/Dockerfile.cep (the standalone
#        cloud-event-proxy repo is gone) and deployed via SIDECAR_EVENT_IMAGE.
# <5.1 : CEPv1 is built from the standalone cloud-event-proxy repo and deployed
#        via the SIDECAR_EVENT_IMAGE env var.
USE_CEPV2=false
if [[ "$(printf '%s\n%s\n' "5.1" "$T5CI_VERSION" | sort -V | head -1)" == "5.1" ]]; then
  USE_CEPV2=true
fi
export USE_CEPV2

# --- Source repos and branches ---
# Test code: repo and branch for the conformance test suite
export TEST_REPO="${TEST_REPO:-https://github.com/k8snetworkplumbingwg/ptp-operator.git}"
export TEST_BRANCH="${TEST_BRANCH:-main}"

# Product under test: repo and branch for the operator being deployed
if [[ "${T5CI_DEPLOY_UPSTREAM:-false}" == "true" ]]; then
  export PTP_REPO="${PTP_REPO:-https://github.com/k8snetworkplumbingwg/ptp-operator.git}"
  export PTP_UNDER_TEST_BRANCH="${PTP_UNDER_TEST_BRANCH:-main}"
  export DAEMON_REPO="${DAEMON_REPO:-https://github.com/k8snetworkplumbingwg/linuxptp-daemon.git}"
  export CEP_REPO="${CEP_REPO:-https://github.com/redhat-cne/cloud-event-proxy.git}"
else
  export PTP_REPO="${PTP_REPO:-https://github.com/openshift/ptp-operator.git}"
  export PTP_UNDER_TEST_BRANCH="${PTP_UNDER_TEST_BRANCH:-release-${T5CI_VERSION}}"
fi
export DAEMON_BRANCH="${DAEMON_BRANCH:-${PTP_UNDER_TEST_BRANCH}}"
export CEP_BRANCH="${CEP_BRANCH:-${PTP_UNDER_TEST_BRANCH}}"

# --- Secured event auth ---
# Normalise ENABLE_EVENT_AUTH to true/false.
export ENABLE_EVENT_AUTH="${ENABLE_EVENT_AUTH:-false}"
case "${ENABLE_EVENT_AUTH}" in
  true|TRUE|True|1|yes|YES) ENABLE_EVENT_AUTH=true ;;
  *) ENABLE_EVENT_AUTH=false ;;
esac
export EVENT_CONSUMER_REPO="${EVENT_CONSUMER_REPO:-https://github.com/redhat-cne/event-consumer.git}"
export EVENT_CONSUMER_BRANCH="${EVENT_CONSUMER_BRANCH:-main}"

# Record whether CONSUMER_IMG was explicitly provided by the job, before
# version-dependent defaults are applied.  This lets the secured-event
# code path override defaults without clobbering an explicit override.
CONSUMER_IMG_EXPLICIT="${CONSUMER_IMG:-}"

# --- Test settings ---
export PTP_LOG_LEVEL="${PTP_LOG_LEVEL:-debug}"
export SKIP_INTERFACES="${SKIP_INTERFACES:-eno12399,eno12409,eno8303,eno8303np0,eno8403,eno8403np1,eno8503np2,eno8603np3,ens3f0,ens3f1,ens5f0,ens5f1,ens5f2,ens5f3,ens6f0,ens6f1,ens7f3}"
export COLLECT_POD_LOGS="${COLLECT_POD_LOGS:-true}"

# --- Event API, consumer image, and test modes (version-dependent) ---
# Event API and feature flags by release:
#   Release  | EVENT_API_VERSION | ENABLE_V1_REGRESSION | Consumer image
#   ---------+-------------------+----------------------+--------------------------
#   4.12-4.15| 1.0               | false                | cloud-event-consumer:release-4.18
#   4.16-4.17| 2.0               | true                 | cloud-event-consumer:release-4.18
#   4.18     | 2.0               | false                | cloud-event-consumer:release-4.18
#   4.19+    | 2.0               | false                | cloud-event-consumer:latest
if [[ "$T5CI_VERSION" =~ 4.1[2-5]+ ]]; then
  export EVENT_API_VERSION="1.0"
else
  export EVENT_API_VERSION="2.0"
fi

if [[ "$T5CI_VERSION" =~ 4.1[6-7]+ ]]; then
  export ENABLE_V1_REGRESSION="true"
else
  export ENABLE_V1_REGRESSION="false"
fi

# Test modes by release:
#   Release  | oc | bc | dualnicbc | dualnicbcha | dualfollower | tbc | tgm | tgmoc | tgmbc
#   ---------+----+----+-----------+-------------+--------------+-----+-----+-------+------
#   4.12     | Y  | Y  |           |             |              |     |     |       |
#   4.13-4.15| Y  | Y  | Y         |             |              |     |     |       |
#   4.16-4.18| Y  | Y  | Y         | Y           |              |     |     |       |
#   4.19     | Y  | Y  | Y         | Y           | Y            |     | Y   |       |
#   4.20+    |    |    | Y         | Y           | Y            | Y   | Y   | Y     | Y
if [[ "$T5CI_VERSION" == 4.12 ]]; then
  export CONSUMER_IMG="${CONSUMER_IMG:-quay.io/redhat-cne/cloud-event-consumer:release-4.18}"
  TEST_MODES=("bc" "oc")
elif [[ "$T5CI_VERSION" =~ 4.1[3-5] ]]; then
  export CONSUMER_IMG="${CONSUMER_IMG:-quay.io/redhat-cne/cloud-event-consumer:release-4.18}"
  TEST_MODES=("dualnicbc" "bc" "oc")
elif [[ "$T5CI_VERSION" =~ 4.1[6-8] ]]; then
  export CONSUMER_IMG="${CONSUMER_IMG:-quay.io/redhat-cne/cloud-event-consumer:release-4.18}"
  TEST_MODES=("dualnicbc" "dualnicbcha" "bc" "oc")
elif [[ "$T5CI_VERSION" == 4.19 ]]; then
  export CONSUMER_IMG="${CONSUMER_IMG:-quay.io/redhat-cne/cloud-event-consumer:latest}"
  TEST_MODES=("tgm" "dualfollower" "dualnicbc" "dualnicbcha" "bc" "oc")
else
  # 4.20+: tbc and tgmbc cover the bc and oc scenarios.
  export CONSUMER_IMG="${CONSUMER_IMG:-quay.io/redhat-cne/cloud-event-consumer:latest}"
  TEST_MODES=("tgm" "tgmoc" "tgmbc" "tbc" "dualfollower" "dualnicbc" "dualnicbcha")
fi

# Allow a caller (local run or a targeted debug job) to restrict the modes.
if [[ -n "${PTP_TEST_MODES:-}" ]]; then
  IFS=',' read -r -a TEST_MODES <<<"${PTP_TEST_MODES}"
fi

# ===========================================================================

# ---------------------------------------------------------------------------
# Build scripts that run inside the podman builder containers.
# The operator, daemon, and sidecar are built concurrently in separate
# containers of the same privileged builder pod.
# ---------------------------------------------------------------------------
build_preamble() {
  cat <<'PREAMBLE'
set -xe
yum install jq git wget podman-docker -y
yum group install "development-tools" -y
wget https://go.dev/dl/go1.20.4.linux-amd64.tar.gz
rm -rf /usr/local/go && tar -C /usr/local -xzf go1.20.4.linux-amd64.tar.gz
export PATH=$PATH:/usr/local/go/bin
go version

# set +x here to hide pass from log
set +xe

echo "podman login with serviceaccount"
pass=$( jq '.["image-registry.openshift-image-registry.svc:5000"].auth' /var/run/secrets/openshift.io/push/.dockercfg )
pass=`echo ${pass:1:-1} | base64 -d`
podman login -u serviceaccount -p ${pass:8} image-registry.openshift-image-registry.svc:5000 --tls-verify=false
if ! podman login --get-login image-registry.openshift-image-registry.svc:5000 &> /dev/null; then
  pass=$( jq '.["image-registry.openshift-image-registry.svc:5000"].password' /var/run/secrets/openshift.io/push/.dockercfg )
  podman login -u serviceaccount -p ${pass:1:-1} image-registry.openshift-image-registry.svc:5000 --tls-verify=false
fi
set -x

export T5CI_VERSION="T5CI_VERSION_VAL"
export USE_UPSTREAM="USE_UPSTREAM_VAL"
export USE_CEPV2="USE_CEPV2_VAL"
export DAEMON_BRANCH="DAEMON_BRANCH_VAL"
export CEP_BRANCH="CEP_BRANCH_VAL"
PREAMBLE
}

build_operator_script() {
  build_preamble
  cat <<'OPERATOR'
export IMG=PTP_IMAGE
echo "Cloning ptp-operator branch OPERATOR_VERSION"
git clone --single-branch --branch OPERATOR_VERSION PTP_REPO_URL ptp-operator
cd ptp-operator
sed -i "s/\(CGO_ENABLED=\${CGO_ENABLED}\) \(GOOS=\${GOOS}\)/\1 CC=\"gcc -fuse-ld=gold\" \2/" hack/build.sh
if [[ "$T5CI_VERSION" =~ 4.1[2-8]+ || "${USE_UPSTREAM:-false}" == "true" ]]; then
  if [ -f Dockerfile ]; then sed -i "/ENV GO111MODULE=off/ a\ENV GOMAXPROCS=20" Dockerfile; fi
  make docker-build
else
  if [ -f "build/Containerfile.ocp" ]; then DOCKERFILE="build/Containerfile.ocp"; elif [ -f "Dockerfile.ocp" ]; then DOCKERFILE="Dockerfile.ocp"; else DOCKERFILE="Dockerfile.ci"; fi
  sed -i "/ENV GO111MODULE=off/ a\ENV GOMAXPROCS=20" "$DOCKERFILE"
  podman build -t "${IMG}" -f "$DOCKERFILE" .
fi
podman push "${IMG}" --tls-verify=false
OPERATOR
}

build_daemon_script() {
  build_preamble
  cat <<'DAEMON'
export DAEMON_IMG="DAEMON_IMAGE"
if [[ "${USE_UPSTREAM:-false}" == "false" ]]; then
  echo "Downstream run: skipping upstream linuxptp-daemon build"
  exit 0
fi
echo "Running on branch ${DAEMON_BRANCH:-main} of linuxptp-daemon"
git clone --single-branch --branch "${DAEMON_BRANCH:-main}" DAEMON_REPO_URL linuxptp-daemon
cd linuxptp-daemon
IMAGE_TAG_BASE="${DAEMON_IMG%:*}" VERSION="${DAEMON_IMG##*:}" make image
podman push "${DAEMON_IMG}" --tls-verify=false
DAEMON
}

build_sidecar_script() {
  build_preamble
  cat <<'SIDECAR'
export SIDECAR_IMG="SIDECAR_IMAGE"
if [[ "${USE_UPSTREAM:-false}" == "false" ]]; then
  echo "Downstream run: skipping upstream sidecar build"
  exit 0
fi
if [[ "${USE_CEPV2:-false}" == "true" ]]; then
  echo "Building cloud-event-proxy (CEPv2) from linuxptp-daemon/Dockerfile.cep on branch ${DAEMON_BRANCH:-main}"
  git clone --single-branch --branch "${DAEMON_BRANCH:-main}" DAEMON_REPO_URL linuxptp-daemon
  cd linuxptp-daemon
  podman build -t "${SIDECAR_IMG}" -f Dockerfile.cep .
  podman push "${SIDECAR_IMG}" --tls-verify=false
else
  echo "Running on branch ${CEP_BRANCH:-main} of cloud-event-proxy"
  git clone --single-branch --branch "${CEP_BRANCH:-main}" CEP_REPO_URL cloud-event-proxy
  cd cloud-event-proxy
  IMG=${SIDECAR_IMG} make podman-build
  podman push "${SIDECAR_IMG}" --tls-verify=false
fi
SIDECAR
}

build_consumer_script() {
  cat <<'CONSUMER_BUILD'
set -xe
yum install -y jq git podman-docker

# set +x to hide credentials from log
set +xe

echo "podman login with serviceaccount"
pass=$( jq '.["image-registry.openshift-image-registry.svc:5000"].auth' /var/run/secrets/openshift.io/push/.dockercfg )
pass=`echo ${pass:1:-1} | base64 -d`
podman login -u serviceaccount -p ${pass:8} image-registry.openshift-image-registry.svc:5000 --tls-verify=false
if ! podman login --get-login image-registry.openshift-image-registry.svc:5000 &> /dev/null; then
  pass=$( jq '.["image-registry.openshift-image-registry.svc:5000"].password' /var/run/secrets/openshift.io/push/.dockercfg )
  podman login -u serviceaccount -p ${pass:1:-1} image-registry.openshift-image-registry.svc:5000 --tls-verify=false
fi
set -x

export CONSUMER_IMG_TAG="CONSUMER_IMAGE_TAG"

echo "Building event-consumer from EVENT_CONSUMER_REPO_URL branch EVENT_CONSUMER_BRANCH_VAL"
git clone --single-branch --branch EVENT_CONSUMER_BRANCH_VAL EVENT_CONSUMER_REPO_URL event-consumer
cd event-consumer
podman build -t "${CONSUMER_IMG_TAG}" .
podman push "${CONSUMER_IMG_TAG}" --tls-verify=false
CONSUMER_BUILD
}

# ---------------------------------------------------------------------------
# Build the event-consumer image for secured events.
# Uses the same mechanism as the main builder pod (privileged podman-in-podman).
# Called only when ENABLE_EVENT_AUTH=true and no explicit CONSUMER_IMG was
# provided by the job.
# ---------------------------------------------------------------------------
build_consumer_image() {
  if [[ "${ENABLE_EVENT_AUTH}" != "true" ]] || [[ -n "${CONSUMER_IMG_EXPLICIT}" ]]; then
    return 0
  fi

  step_marker "Build the event-consumer image for secured events"

  retry_with_timeout 400 5 oc -n openshift-ptp get sa builder

  # Wait for builder-dockercfg secret
  local dockercgf=""
  for i in $(seq 1 80); do
    dockercgf=$(oc --request-timeout=10s -n openshift-ptp get secret \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' \
      | grep '^builder-dockercfg-' | head -1 || true)
    if [[ -n "${dockercgf}" ]]; then
      break
    fi
    echo "Waiting for builder-dockercfg secret (attempt ${i}/80)..."
    sleep 5
  done
  if [[ -z "${dockercgf}" ]]; then
    echo "[ERROR] builder-dockercfg secret not found after 400s"
    exit 1
  fi

  local consumer_script
  consumer_script=$(build_consumer_script | sed 's/^/          /')

  local poddefinition
  poddefinition=$(cat <<EOF
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: privileged-rights
  namespace: openshift-ptp
rules:
- apiGroups:
  - security.openshift.io
  resourceNames:
  - privileged
  resources:
  - securitycontextconstraints
  verbs:
  - use
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: privileged-rights
  namespace: openshift-ptp
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: privileged-rights
subjects:
- kind: ServiceAccount
  name: builder
  namespace: openshift-ptp
---
apiVersion: v1
kind: Pod
metadata:
  name: consumer-builder
  namespace: openshift-ptp
spec:
  restartPolicy: Never
  serviceAccountName: builder
  containers:
    - name: consumer
      image: quay.io/podman/stable:v4.9.4
      command: ["/bin/bash", "-c"]
      args:
        - |
${consumer_script}
      securityContext:
        privileged: true
      resources:
        requests: {cpu: "2", memory: 4Gi}
        limits: {cpu: "4", memory: 8Gi}
      volumeMounts:
        - mountPath: /var/run/secrets/openshift.io/push
          name: dockercfg
          readOnly: true
        - name: secret-volume
          mountPath: /root/.docker
  volumes:
    - name: secret-volume
      secret:
        secretName: pull-secret
        items:
        - key: .dockerconfigjson
          path: config.json
    - name: dockercfg
      secret:
        secretName: ${dockercgf}
        defaultMode: 384
EOF
  )

  # Apply the same token substitutions used by the main builder pod
  poddefinition=$(sed "s#CONSUMER_IMAGE_TAG#${CONSUMER_IMG_TAG}#" <<<"$poddefinition")
  poddefinition=$(sed "s#EVENT_CONSUMER_REPO_URL#${EVENT_CONSUMER_REPO}#" <<<"$poddefinition")
  poddefinition=$(sed "s#EVENT_CONSUMER_BRANCH_VAL#${EVENT_CONSUMER_BRANCH}#" <<<"$poddefinition")

  echo "$poddefinition"

  # Remove any leftover consumer-builder pod from a previous run on the same
  # cluster — pods are immutable, so oc apply would fail on a Succeeded/Failed pod.
  oc delete pod/consumer-builder -n openshift-ptp --ignore-not-found 2>/dev/null || true

  echo "$poddefinition" | oc apply -f -

  # Wait for consumer builder pod to complete
  local wait_timeout=600
  oc wait --for=jsonpath='{.status.phase}'=Succeeded pod/consumer-builder -n openshift-ptp --timeout="${wait_timeout}s" >/dev/null 2>&1 &
  local success_pid=$!
  oc wait --for=jsonpath='{.status.phase}'=Failed pod/consumer-builder -n openshift-ptp --timeout="${wait_timeout}s" >/dev/null 2>&1 &
  local failed_pid=$!
  wait -n "${success_pid}" "${failed_pid}" || true
  kill "${success_pid}" "${failed_pid}" 2>/dev/null || true
  wait "${success_pid}" "${failed_pid}" 2>/dev/null || true
  local run_status
  run_status=$(oc -n openshift-ptp get pod consumer-builder -o jsonpath='{.status.phase}' 2>/dev/null || echo Unknown)

  echo "[INFO] --- consumer builder pod logs ---"
  oc -n openshift-ptp logs consumer-builder -c consumer || true
  echo "[INFO] --- end consumer builder pod logs ---"

  if [[ "${run_status}" == "Succeeded" ]]; then
    echo "[INFO] event-consumer build succeeded"
  else
    echo "[ERROR] event-consumer build failed (status: ${run_status})"
    exit 1
  fi

  # The conformance suite creates the consumer pod in a different namespace
  # (ptp-event-framework-test by default). Grant that namespace permission
  # to pull the image we just pushed to the openshift-ptp image stream.
  # The group binding works even before the target namespace exists.
  local consumer_ns="${CONSUMER_NAMESPACE:-ptp-event-framework-test}"
  oc policy add-role-to-group system:image-puller \
    "system:serviceaccounts:${consumer_ns}" -n openshift-ptp
  echo "[INFO] Granted image-puller to ${consumer_ns} serviceaccounts in openshift-ptp"
}

# ---------------------------------------------------------------------------
# Assemble the RBAC + Pod YAML for the builder pod.
# ---------------------------------------------------------------------------
build_pod_definition() {
  local dockercfg_secret=$1
  local operator_script daemon_script sidecar_script
  operator_script=$(build_operator_script | sed 's/^/          /')
  daemon_script=$(build_daemon_script | sed 's/^/          /')
  sidecar_script=$(build_sidecar_script | sed 's/^/          /')

  cat <<EOF
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: privileged-rights
  namespace: openshift-ptp
rules:
- apiGroups:
  - security.openshift.io
  resourceNames:
  - privileged
  resources:
  - securitycontextconstraints
  verbs:
  - use
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: privileged-rights
  namespace: openshift-ptp
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: privileged-rights
subjects:
- kind: ServiceAccount
  name: builder
  namespace: openshift-ptp
---
apiVersion: v1
kind: Pod
metadata:
  name: podman
  namespace: openshift-ptp
spec:
  restartPolicy: Never
  serviceAccountName: builder
  containers:
    - name: operator
      image: quay.io/podman/stable:v4.9.4
      command: ["/bin/bash", "-c"]
      args:
        - |
${operator_script}
      securityContext:
        privileged: true
      resources:
        requests: {cpu: "2", memory: 4Gi}
        limits: {cpu: "4", memory: 8Gi}
      volumeMounts:
        - mountPath: /var/run/secrets/openshift.io/push
          name: dockercfg
          readOnly: true
        - name: secret-volume
          mountPath: /root/.docker
    - name: daemon
      image: quay.io/podman/stable:v4.9.4
      command: ["/bin/bash", "-c"]
      args:
        - |
${daemon_script}
      securityContext:
        privileged: true
      resources:
        requests: {cpu: "2", memory: 4Gi}
        limits: {cpu: "4", memory: 8Gi}
      volumeMounts:
        - mountPath: /var/run/secrets/openshift.io/push
          name: dockercfg
          readOnly: true
        - name: secret-volume
          mountPath: /root/.docker
    - name: sidecar
      image: quay.io/podman/stable:v4.9.4
      command: ["/bin/bash", "-c"]
      args:
        - |
${sidecar_script}
      securityContext:
        privileged: true
      resources:
        requests: {cpu: "2", memory: 4Gi}
        limits: {cpu: "4", memory: 8Gi}
      volumeMounts:
        - mountPath: /var/run/secrets/openshift.io/push
          name: dockercfg
          readOnly: true
        - name: secret-volume
          mountPath: /root/.docker
  volumes:
    - name: secret-volume
      secret:
        secretName: pull-secret
        items:
        - key: .dockerconfigjson
          path: config.json
    - name: dockercfg
      secret:
        secretName: ${dockercfg_secret}
        defaultMode: 384
EOF
}

# ---------------------------------------------------------------------------
# Build PTP images: create namespace, RBAC, builder pod, wait for completion.
# ---------------------------------------------------------------------------
# Recreate the openshift-ptp namespace with privileged PSA labels and copy the
# cluster pull-secret into it. Required for both the in-cluster builder pod and
# for `make deploy` when the operator image is pulled from an external registry.
prepare_ptp_namespace() {
  oc delete namespace openshift-ptp || true
  oc create namespace openshift-ptp -o yaml | oc label -f - \
    pod-security.kubernetes.io/enforce=privileged \
    pod-security.kubernetes.io/audit=privileged \
    pod-security.kubernetes.io/warn=privileged || true
  oc get secret pull-secret --namespace=openshift-config -oyaml \
    | grep -v '^\s*namespace:\s' | oc apply --namespace=openshift-ptp -f -
  echo "$KUBECONFIG"
}

build_images() {
  prepare_ptp_namespace

  retry_with_timeout 400 5 oc -n openshift-ptp get sa builder

  # Wait for builder-dockercfg secret
  local dockercgf=""
  for i in $(seq 1 80); do
    dockercgf=$(oc --request-timeout=10s -n openshift-ptp get secret \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' \
      | grep '^builder-dockercfg-' | head -1 || true)
    if [[ -n "${dockercgf}" ]]; then
      break
    fi
    echo "Waiting for builder-dockercfg secret (attempt ${i}/80)..."
    sleep 5
  done
  if [[ -z "${dockercgf}" ]]; then
    echo "[ERROR] builder-dockercfg secret not found after 400s"
    exit 1
  fi

  # Generate pod definition with all tokens substituted
  local jobdefinition
  jobdefinition=$(build_pod_definition "${dockercgf}")
  jobdefinition=$(sed "s#OPERATOR_VERSION#${PTP_UNDER_TEST_BRANCH}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#PTP_REPO_URL#${PTP_REPO}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#DAEMON_REPO_URL#${DAEMON_REPO:-}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#DAEMON_BRANCH_VAL#${DAEMON_BRANCH:-main}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#CEP_REPO_URL#${CEP_REPO:-}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#CEP_BRANCH_VAL#${CEP_BRANCH:-main}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#PTP_IMAGE#${IMG}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#DAEMON_IMAGE#${DAEMON_IMG}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#SIDECAR_IMAGE#${SIDECAR_IMG}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#T5CI_VERSION_VAL#${T5CI_VERSION}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#USE_UPSTREAM_VAL#${T5CI_DEPLOY_UPSTREAM:-false}#" <<<"$jobdefinition")
  jobdefinition=$(sed "s#USE_CEPV2_VAL#${USE_CEPV2:-false}#" <<<"$jobdefinition")

  echo "$jobdefinition"
  echo "$jobdefinition" | oc apply -f -

  # Wait for builder pod to complete, failing fast on Succeeded or Failed.
  local wait_timeout=1200
  oc wait --for=jsonpath='{.status.phase}'=Succeeded pod/podman -n openshift-ptp --timeout="${wait_timeout}s" >/dev/null 2>&1 &
  local success_pid=$!
  oc wait --for=jsonpath='{.status.phase}'=Failed pod/podman -n openshift-ptp --timeout="${wait_timeout}s" >/dev/null 2>&1 &
  local failed_pid=$!
  wait -n "${success_pid}" "${failed_pid}" || true
  kill "${success_pid}" "${failed_pid}" 2>/dev/null || true
  wait "${success_pid}" "${failed_pid}" 2>/dev/null || true
  run_status=$(oc -n openshift-ptp get pod podman -o jsonpath='{.status.phase}' 2>/dev/null || echo Unknown)

  echo "[INFO] --- builder pod logs ---"
  for c in operator daemon sidecar; do
    echo "[INFO] --- builder container: ${c} ---"
    oc -n openshift-ptp logs podman -c "${c}" || true
  done
  echo "[INFO] --- end builder pod logs ---"

  if [[ "${run_status}" == "Succeeded" ]]; then
    echo "[INFO] index build succeeded"
  else
    echo "[ERROR] index build failed (status: ${run_status})"
    exit 1
  fi
}

# Define the function to retry a command with a timeout
retry_with_timeout() {
  local timeout=$1
  local interval=$2
  local command="${*:3}"
  echo command="$command"
  local start_time
  start_time=$(date +%s)
  local end_time=$((start_time + timeout))
  while true; do
    # Run the command
    ${command} && return 0

    # Check if the timeout has expired
    local current_time
    current_time=$(date +%s)
    if [ "${current_time}" -gt "${end_time}" ]; then
      return 1
    fi

    # Sleep for the specified interval before retrying
    sleep "${interval}"
  done
}

# print RTC logs
print_time() {
  # Get the list of nodes in the cluster
  NODES=$(oc get nodes -l node-role.kubernetes.io/worker -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')

  # Loop through each node
  for node in $NODES; do
    echo "Processing node: $node"
    oc debug node/"$node" -- chroot /host sh -c "date;sudo hwclock"
  done
}

set_events_output_file() {
  sed -i -E 's@(event_output_file:\s*)(.*)@event_output_file: '"${ARTIFACT_DIR}"'/event_log_'"${PTP_TEST_MODE}"'.csv@g' "${SHARED_DIR}"/test-config.yaml
}

# ---------------------------------------------------------------------------
# Parse E2E test config overrides
# ---------------------------------------------------------------------------
echo "************ telco5g cnf-tests commands ************"
step_marker "Parse E2E test config overrides"

if [[ -n "${E2E_TESTS_CONFIG:-}" ]]; then
  readarray -t config <<<"${E2E_TESTS_CONFIG}"
  for var in "${config[@]}"; do
    if [[ -n "${var}" ]]; then
      if [[ "${var}" == *"CNF_E2E_TESTS"* ]]; then
        CNF_E2E_TESTS="$(echo "${var}" | cut -d'=' -f2)"
      elif [[ "${var}" == *"CNF_ORIGIN_TESTS"* ]]; then
        CNF_ORIGIN_TESTS="$(echo "${var}" | cut -d'=' -f2)"
      fi
    fi
  done
fi

export CNF_E2E_TESTS
export CNF_ORIGIN_TESTS
export IMG_VERSION="release-${T5CI_VERSION}"

# ---------------------------------------------------------------------------
# Pre-flight checks
# ---------------------------------------------------------------------------
# The tests run directly on the hypervisor, which has access to the cluster API.
export KUBECONFIG=$SHARED_DIR/kubeconfig

# The setup step generates the NTP MachineConfigs in SHARED_DIR. Apply them
# from the hypervisor with its local kubeconfig; no CI-pod API port-forward.
if [[ -f "$SHARED_DIR/disable_ntp.yml" ]]; then
  step_marker "Apply the NTP MachineConfigs"
  ntp_apply_out="$(oc apply -f "$SHARED_DIR/disable_ntp.yml")"
  echo "${ntp_apply_out}"
  # The pool keeps reporting Updated=True until its controller notices the new
  # MachineConfigs, so waiting right after the apply returns on the pre-apply
  # state. When the apply changed something, wait for the rollout to start
  # before waiting for it to finish.
  if grep -qE ' (configured|created)$' <<<"${ntp_apply_out}"; then
    oc wait mcp worker --for=condition=Updating=True --timeout=600s \
      || echo "[WARNING] the worker MCP did not report Updating within 10m"
  fi
  oc wait mcp worker --for=condition=Updated=True --timeout=2700s
  oc wait mcp worker --for=condition=Updating=False --timeout=600s
fi

step_marker "Pre-flight checks"
echo "************ Checking node readiness ************"
oc get nodes -owide
NOT_READY_NODES=$(oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -v "True$" || true)
if [[ -n "${NOT_READY_NODES}" ]]; then
  echo "[ERROR] The following nodes are not Ready:"
  echo "${NOT_READY_NODES}"
  echo "[ERROR] All nodes must be Ready before starting PTP tests. Aborting."
  exit 1
fi
TOTAL_NODES=$(oc get nodes --no-headers | wc -l)
if [[ "${TOTAL_NODES}" -eq 0 ]]; then
  echo "[ERROR] No nodes found in the cluster. Aborting."
  exit 1
fi
echo "[INFO] All ${TOTAL_NODES} nodes are Ready."
echo "***************************************************"

# ---------------------------------------------------------------------------
# Build and deploy PTP operator
# ---------------------------------------------------------------------------
step_marker "Build and deploy PTP operator"
echo "[INFO] T5CI_VERSION=${T5CI_VERSION} PTP_REPO=${PTP_REPO} PTP_UNDER_TEST_BRANCH=${PTP_UNDER_TEST_BRANCH}"
echo "[INFO] DEPLOY_UPSTREAM=${T5CI_DEPLOY_UPSTREAM:-false} EVENT_API=${EVENT_API_VERSION} ENABLE_EVENT_AUTH=${ENABLE_EVENT_AUTH} TEST_MODES=${TEST_MODES[*]}"

if [[ "$T5CI_VERSION" =~ 4.1[2-5]+ ]]; then
  source "$HOME"/golang-1.20
else
  source "$HOME"/golang-1.22.4
fi
# The product branch may require a newer Go toolchain (e.g. controller-gen
# v0.18 needs Go 1.24) than the one in the runner image. Let Go fetch it.
export GOTOOLCHAIN=auto
# The image's golang profile points GOPATH at /go, which is root-owned
# inside the container; use the writable HOME copy instead.
export GOPATH="$HOME/go"
export GOCACHE="$HOME/.cache/go-build"
export GOMODCACHE="$GOPATH/pkg/mod"

temp_dir=$(mktemp -d -t cnf-XXXXX)
cd "$temp_dir" || exit 1

# deploy ptp
echo "deploying ptp-operator on branch ${PTP_UNDER_TEST_BRANCH}"

# build ptp operator and create catalog

export REGISTRY="image-registry.openshift-image-registry.svc:5000"
export IMG="${REGISTRY}/openshift-ptp/ptp-operator:${T5CI_VERSION}"
export DAEMON_IMG="${REGISTRY}/openshift-ptp/linuxptp-daemon:${T5CI_VERSION}"
export SIDECAR_IMG="${REGISTRY}/openshift-ptp/cloud-event-proxy:${T5CI_VERSION}"
export CONSUMER_IMG_TAG="${REGISTRY}/openshift-ptp/cloud-event-consumer:${T5CI_VERSION}"
# Downstream runs can point the operator at an externally built image (e.g. the
# promoted payload image in the ocp namespace) via PTP_OPERATOR_IMAGE. In that
# case there is nothing to build in the lab (the daemon/sidecar builds already
# no-op downstream), so skip the builder pod and only prepare the namespace.
if [[ "${T5CI_DEPLOY_UPSTREAM:-false}" == "false" && -n "${PTP_OPERATOR_IMAGE:-}" ]]; then
  export IMG="${PTP_OPERATOR_IMAGE}"
  step_marker "Use prebuilt ptp-operator image ${IMG} (skipping in-cluster build)"
  prepare_ptp_namespace
else
  step_marker "Build the PTP images via the builder pod"
  build_images
fi
echo "[INFO] --- Build complete ---"

step_marker "Download the latest oc client"
mkdir -p ~/bin
wget https://openshift-mirror-list.ci-systems.workers.dev/pub/openshift-v4/clients/ocp/latest/openshift-client-linux.tar.gz
tar -zxvf openshift-client-linux.tar.gz -C ~/bin
export PATH=$HOME/bin:$PATH

oc version --client

step_marker "Deploy the PTP operator"
echo "Cloning ptp-operator from ${PTP_REPO} branch ${PTP_UNDER_TEST_BRANCH}"
git clone "${PTP_REPO}" -b "${PTP_UNDER_TEST_BRANCH}" ptp-operator-under-test

cd ptp-operator-under-test

# Verify that the operator under test supports ENABLE_EVENT_AUTH when requested.
# This check runs before the consumer image build so an unsupported branch
# (e.g. release-5.1) fails fast without wasting time on the builder pod.
if [[ "${ENABLE_EVENT_AUTH}" == "true" ]]; then
  if ! grep -q 'name: ENABLE_EVENT_AUTH' config/manager/env.yaml 2>/dev/null; then
    echo "[ERROR] ENABLE_EVENT_AUTH=true was requested but the operator at"
    echo "[ERROR]   ${PTP_REPO} branch ${PTP_UNDER_TEST_BRANCH}"
    echo "[ERROR] does not support it (config/manager/env.yaml has no ENABLE_EVENT_AUTH entry)."
    echo "[ERROR] Release branches older than release-5.2 do not support secured events."
    exit 1
  fi
  echo "[INFO] Operator at ${PTP_REPO}@${PTP_UNDER_TEST_BRANCH} supports ENABLE_EVENT_AUTH"
fi

# Build the event-consumer image when secured events are enabled and no
# explicit CONSUMER_IMG was provided by the job. This uses the same
# privileged pod mechanism as the main builder pod. Runs after the
# operator support check so an unsupported branch fails fast.
build_consumer_image

# When the consumer was built from source, point CONSUMER_IMG at it.
if [[ "${ENABLE_EVENT_AUTH}" == "true" && -z "${CONSUMER_IMG_EXPLICIT}" ]]; then
  export CONSUMER_IMG="${CONSUMER_IMG_TAG}"
  echo "[INFO] CONSUMER_IMG set to ${CONSUMER_IMG} (built from ${EVENT_CONSUMER_REPO}@${EVENT_CONSUMER_BRANCH})"
fi

# `make deploy` installs kustomize through hack/install_kustomize.sh on current
# branches, which resolves the release via the unauthenticated GitHub API.
# Shared CI egress IPs can exhaust that quota and fail the phase with "Github
# rate-limiter failed the request." Download the version pinned by the operator
# Makefile directly instead; the Makefile skips its installer when
# bin/kustomize already exists. The v4 and v5 releases share the same asset
# naming, so no module path or Go toolchain is involved. Legacy branches
# (4.12-4.15) have no KUSTOMIZE_VERSION and install kustomize with go install in
# their own Makefile, so leave bin/kustomize absent for them.
kustomize_version="$(sed -n 's/^KUSTOMIZE_VERSION[[:space:]]*?=[[:space:]]*//p' Makefile | head -n1 || true)"
case "${kustomize_version}" in
  v4.*|v5.*) ;;
  *) kustomize_version="" ;;
esac
if [[ -n "${kustomize_version}" ]]; then
  kustomize_arch="$(uname -m | sed -e 's/x86_64/amd64/' -e 's/aarch64/arm64/')"
  mkdir -p bin
  curl -fsSL --retry 3 \
    "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2F${kustomize_version}/kustomize_${kustomize_version}_linux_${kustomize_arch}.tar.gz" \
    | tar -xz -C bin kustomize
fi

# force downloading fresh images
grep -r "imagePullPolicy: IfNotPresent" --files-with-matches | awk '{print  "sed -i -e \"s@imagePullPolicy: IfNotPresent@imagePullPolicy: Always@g\" " $1 }' | bash

# deploy ptp-operator
# Pass ENABLE_EVENT_AUTH=true to `make deploy` when requested; never pass
# SECURED (upstream rejects it after the rename to ENABLE_EVENT_AUTH).
if [[ "${T5CI_DEPLOY_UPSTREAM:-false}" == "true" ]]; then
  deploy_args=(
    "NAMESPACE=openshift-ptp"
    "IMG=${IMG}"
    "LINUXPTP_DAEMON_IMAGE=${DAEMON_IMG}"
    "SIDECAR_EVENT_IMAGE=${SIDECAR_IMG}"
  )
  [[ "${ENABLE_EVENT_AUTH}" == "true" ]] && deploy_args+=("ENABLE_EVENT_AUTH=true")
  make deploy "${deploy_args[@]}"
else
  # Downstream: forward any image overrides provided by the job config. Each
  # override replaces the operator's packaged quay.io/openshift origin default
  # (e.g. with the promoted payload image in the ocp namespace). Unset overrides
  # leave the packaged default untouched.
  deploy_args=("IMG=${IMG}")
  [[ -n "${LINUXPTP_DAEMON_IMAGE:-}" ]] && deploy_args+=("LINUXPTP_DAEMON_IMAGE=${LINUXPTP_DAEMON_IMAGE}")
  [[ -n "${KUBE_RBAC_PROXY_IMAGE:-}" ]] && deploy_args+=("KUBE_RBAC_PROXY_IMAGE=${KUBE_RBAC_PROXY_IMAGE}")
  [[ -n "${SIDECAR_EVENT_IMAGE:-}" ]] && deploy_args+=("SIDECAR_EVENT_IMAGE=${SIDECAR_EVENT_IMAGE}")
  [[ "${ENABLE_EVENT_AUTH}" == "true" ]] && deploy_args+=("ENABLE_EVENT_AUTH=true")
  make deploy NAMESPACE=openshift-ptp "${deploy_args[@]}"
fi

step_marker "Wait for the linuxptp-daemon rollout"
# wait until the linuxptp-daemon pods are ready
retry_with_timeout 400 5 kubectl rollout status daemonset linuxptp-daemon -nopenshift-ptp --timeout=300s

# When ENABLE_EVENT_AUTH=true, verify that the operator's reconciliation
# updated the DaemonSet with the event-auth pod label before proceeding.
# Without this check, kubectl rollout status may pass against the stale
# (pre-event-auth) template, and the operator's later reconciliation
# triggers an un-waited second rollout that races with cert provisioning.
if [[ "${ENABLE_EVENT_AUTH}" == "true" ]]; then
  step_marker "Wait for event-auth label on linuxptp-daemon DaemonSet"
  event_auth_deadline=$((SECONDS + 300))
  while true; do
    label_val=$(kubectl get ds linuxptp-daemon -n openshift-ptp \
      -o 'jsonpath={.spec.template.metadata.labels.ptp\.openshift\.io/event-auth}' 2>/dev/null || true)
    if [[ "${label_val}" == "true" ]]; then
      echo "[INFO] DaemonSet linuxptp-daemon has ptp.openshift.io/event-auth=true"
      break
    fi
    if (( SECONDS > event_auth_deadline )); then
      echo "[ERROR] DaemonSet linuxptp-daemon did not receive the"
      echo "[ERROR] ptp.openshift.io/event-auth=true label within 300s."
      echo "[ERROR] The operator may not have reconciled the ENABLE_EVENT_AUTH flag."
      kubectl get ds linuxptp-daemon -n openshift-ptp -o yaml || true
      exit 1
    fi
    echo "Waiting for ptp.openshift.io/event-auth=true label on the DaemonSet template..."
    sleep 10
  done
  # The label update implies a new DaemonSet template; wait for the rollout.
  retry_with_timeout 400 5 kubectl rollout status daemonset linuxptp-daemon -nopenshift-ptp --timeout=300s
fi

# ---------------------------------------------------------------------------
# Enable PTP events on the cluster
# ---------------------------------------------------------------------------
step_marker "Enable PTP events (API ${EVENT_API_VERSION})"
if [[ "$EVENT_API_VERSION" == "1.0" ]]; then
  oc patch ptpoperatorconfigs.ptp.openshift.io default -nopenshift-ptp --patch '{"spec":{"ptpEventConfig":{"enableEventPublisher":true, "storageType":"emptyDir"}, "daemonNodeSelector": {"node-role.kubernetes.io/worker":""}}}' --type=merge
else
  oc patch ptpoperatorconfigs.ptp.openshift.io default -nopenshift-ptp --patch '{"spec":{"ptpEventConfig":{"enableEventPublisher":true, "apiVersion":"'"${EVENT_API_VERSION}"'"}, "daemonNodeSelector": {"node-role.kubernetes.io/worker":""}}}' --type=merge
fi

retry_with_timeout 400 5 kubectl rollout status daemonset linuxptp-daemon -nopenshift-ptp --timeout=300s

# ---------------------------------------------------------------------------
# Clone test code and run conformance tests
# ---------------------------------------------------------------------------
step_marker "Clone test code and run conformance tests"
cd -
echo "running conformance tests from ${TEST_REPO} branch ${TEST_BRANCH}"
git clone "${TEST_REPO}" -b "${TEST_BRANCH}" ptp-operator-conformance-test

cd ptp-operator-conformance-test

# configuration
cat <<'EOF' >"${SHARED_DIR}"/test-config.yaml
---
global:
  maxoffset: 100
  minoffset: -100
  holdover_timeout: 600
soaktest:
  disable_all: false
  event_output_file: "./event-output.csv"
  duration: 10
  failure_threshold: 2
  master_offset:
    spec:
      enable: true
      duration: 10
      failure_threshold: 20
    desc: "This test measures the master offset check"
  slave_clock_sync:
    spec:
      enable: true
      duration: 5
      failure_threshold: 1
    desc: "The test measures number of PTP time sync faults, and fails if > failure_threshold"
  cpu_utilization:
    spec:
      enable: true
      duration: 5
      failure_threshold: 3
      custom_params:
        prometheus_rate_time_window: "70s"
        node:
          cpu_threshold_mcores: 100
        pod:
          - pod_type: "ptp-operator"
            cpu_threshold_mcores: 30

          - pod_type: "linuxptp-daemon"
            cpu_threshold_mcores: 80

          - pod_type: "linuxptp-daemon"
            container: "cloud-event-proxy"
            cpu_threshold_mcores: 30

          - pod_type: "linuxptp-daemon"
            container: "linuxptp-daemon-container"
            cpu_threshold_mcores: 40
    desc: "The test measures PTP CPU usage and fails if >15mcores"
EOF


# --- Log collection and output directories ---
export LOG_TEST_MARKERS=true
export LOG_ARTIFACTS_DIR="${ARTIFACT_DIR}/pod-logs"
mkdir -p "$LOG_ARTIFACTS_DIR"
export JUNIT_OUTPUT_DIR=${ARTIFACT_DIR}
export PTP_TEST_CONFIG_FILE=${SHARED_DIR}/test-config.yaml

# ---------------------------------------------------------------------------
# Run test suites for each mode
# ---------------------------------------------------------------------------
step_marker "Wait for the PTP operator and linuxptp-daemon to become ready"
if ! kubectl rollout status deployment/ptp-operator -n openshift-ptp --timeout=300s; then
  echo "[ERROR] PTP operator deployment did not become ready"
  kubectl get deployment,daemonset,pods -n openshift-ptp -o wide || true
  kubectl describe deployment/ptp-operator -n openshift-ptp || true
  exit 1
fi
if ! kubectl rollout status daemonset/linuxptp-daemon -n openshift-ptp --timeout=300s; then
  echo "[ERROR] linuxptp-daemon daemonset did not become ready"
  kubectl get deployment,daemonset,pods -n openshift-ptp -o wide || true
  kubectl describe daemonset/linuxptp-daemon -n openshift-ptp || true
  exit 1
fi
echo "[INFO] --- PTP operator and linuxptp-daemon are ready ---"

print_time  # RTC logs

# Remove test-created PtpConfigs left by previous runs on a reused cluster;
# otherwise KEEP_PTPCONFIG=true reuses a stale config and skips the test fixes.
oc -n openshift-ptp get ptpconfig -o name 2>/dev/null | grep '/test-' | xargs -r oc delete || true

# Record provenance for this build before running any suite. The gather step
# compares this stamp with its own run id so junit left on the hypervisor by an
# earlier run is never published as this job's results (for example when a pre
# step fails and the tests never start). Recording it before the loop also
# keeps partial results attributable when a later mode times out.
run_id="${BUILD_ID:-${PROW_JOB_ID:-local-${NAMESPACE:-unknown}}}"
printf 'build=%s\njob=%s\nstarted=%s\n' \
  "${run_id}" "${JOB_NAME:-}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  >"${ARTIFACT_DIR}/test-run.env"
step_marker "Recorded the test run for build ${run_id}"

step_marker "Run test suites"
for mode in "${TEST_MODES[@]}"; do
  step_marker "Run PTP conformance tests (mode ${mode})"

  export PTP_TEST_MODE="${mode}"
  export JUNIT_OUTPUT_FILE="test_results.xml"
  set_events_output_file

  temp_status="temp_status_${mode}" # Convert to lowercase for variable naming
  exit_code=0
  ./scripts/run-tests.sh --kind "${PTP_TEST_KIND:-both}" --mode "${mode}" || exit_code=$?
  declare "$temp_status=$exit_code"

  # Get RTC logs
  print_time
done

# Record completion separately so partial results from a timed-out mode remain
# attributable to this build and are still published by the gather step.
printf 'completed=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"${ARTIFACT_DIR}/test-run.env"
step_marker "Recorded the test run completion"

# ---------------------------------------------------------------------------
# Collect results and determine exit status
# ---------------------------------------------------------------------------
step_marker "Collect results"
status=0
for mode in "${TEST_MODES[@]}"; do
  temp_status="temp_status_${mode}"
  # If the variable is not set return an error
  if [[ -z ${!temp_status+x} ]]; then
    echo "Error: Variable $temp_status is unset!"
    status=1
    continue
  fi

  value="${!temp_status}"
  echo "$temp_status = $value"

  if [[ "$value" -ne 0 ]]; then
    status=1
    break
  fi
done

# ---------------------------------------------------------------------------
# Cleanup and publish results
# ---------------------------------------------------------------------------
step_marker "Cleanup and publish results"
set +e
make undeploy
cd -

python3 -m venv "${SHARED_DIR}"/myenv
source "${SHARED_DIR}"/myenv/bin/activate
for attempt in $(seq 1 5); do
  git clone https://github.com/openshift-kni/telco5gci "${SHARED_DIR}"/telco5gci && break
  echo "WARNING: telco5gci clone attempt ${attempt}/5 failed"
  rm -rf "${SHARED_DIR}"/telco5gci
  [[ ${attempt} -lt 5 ]] && sleep 10
done
if [[ ! -d "${SHARED_DIR}"/telco5gci ]]; then
  echo "ERROR: Failed to clone telco5gci after 5 attempts"
  exit 1
fi
pip install -r "${SHARED_DIR}"/telco5gci/requirements.txt

# Create HTML reports for humans/aliens
python "${SHARED_DIR}"/telco5gci/j2html.py "${ARTIFACT_DIR}"/test_results_*xml -o "${ARTIFACT_DIR}"/test_results_all.html

for mode in "${TEST_MODES[@]}"; do
  python "${SHARED_DIR}"/telco5gci/j2html.py "${ARTIFACT_DIR}"/test_results_"${mode}".xml -o "${ARTIFACT_DIR}"/test_results_"${mode}".html
done

# merge junit files in to one
junitparser merge "${ARTIFACT_DIR}"/test_results_*xml "${ARTIFACT_DIR}"/test_results_all.xml &&
  cp "${ARTIFACT_DIR}"/test_results_all.xml "${ARTIFACT_DIR}"/junit.xml

# Create JSON reports for robots
python "${SHARED_DIR}"/telco5gci/junit2json.py "${ARTIFACT_DIR}"/test_results_all.xml -o "${ARTIFACT_DIR}"/test_results.json

# delete temp directory
rm -rf "$temp_dir"

# cancel "allows commands to fail without returning"
set -e

# return saved status
step_marker "PTP tests complete (exit ${status})"
exit "${status}"
TEST_SCRIPT
  tar -C "$SHARED_DIR" -cf - . | hv_ssh "tar -C ~/runner/shared -xf -"

  step_marker "Prepare the PTP test container"
  hv_ssh "command -v podman >/dev/null 2>&1" \
    || { echo "ERROR: hypervisor is missing podman"; exit 1; }
  hv_ssh "podman image exists registry.ci.openshift.org/ci/telco-runner:latest >/dev/null 2>&1 || podman pull registry.ci.openshift.org/ci/telco-runner:latest >/dev/null 2>&1" \
    || { echo "ERROR: unable to pull the telco-runner image on the hypervisor"; exit 1; }

  # The image uses /output as HOME, but that path is root-owned in the image.
  # Seed a writable copy so the test can create ~/bin and download oc. Do not
  # preserve the image ownership; the next run must be able to remove it as kni.
  hv_ssh "podman run --rm --replace --name telco5g-ptp-tests-seed --userns=keep-id --entrypoint /bin/bash -v ~/runner/output:/dest:Z registry.ci.openshift.org/ci/telco-runner:latest -c 'cp -r /output/. /dest/ && chown -R 1000:1000 /dest'" \
    || { echo "ERROR: unable to seed a writable /output for the test container"; exit 1; }

  step_marker "Start the PTP log relay"
  relay_start

  step_marker "Start the PTP test container"
  hv_ssh "cd ~/runner && nohup bash -c 'podman run --rm --replace --name telco5g-ptp-tests --net=host --userns=keep-id --entrypoint /bin/bash -v ~/runner/output:/output:Z -v ~/runner:/runner:Z -e RUN_ON_HYPERVISOR=true -e SHARED_DIR=/runner/shared -e ARTIFACT_DIR=/runner/artifacts -w /runner registry.ci.openshift.org/ci/telco-runner:latest /runner/shared/telco5g-ptp-tests-commands.sh; rc=\$?; echo \$rc > ~/runner/test.exitcode; rm -f ~/runner/test.pid' > ~/runner/tests-output.log 2>&1 & echo \$! > ~/runner/test.pid"

  step_marker "Wait for the PTP test run to finish"
  # Mirror the container output into the step log while the run is in progress;
  # otherwise the step stays silent for hours and a hang is hard to place.
  log_lines=0
  while hv_ssh "test -e ~/runner/test.pid"; do
    # Read the count of complete (newline-terminated) lines first, then print
    # only the lines up to that count. Anything appended after the count is read
    # stays for the next poll, so the cursor can never skip an incomplete record.
    line_count="$(hv_ssh "wc -l < ~/runner/tests-output.log 2>/dev/null || echo 0" | tr -d '[:space:]' || true)"
    if [[ "${line_count}" =~ ^[0-9]+$ ]] && (( line_count > log_lines )); then
      # Advance the cursor only when the chunk request succeeds, so a failed
      # SSH read is retried from the same range instead of being skipped.
      if chunk="$(hv_ssh "sed -n '$((log_lines + 1)),${line_count}p' ~/runner/tests-output.log 2>/dev/null")"; then
        if [[ -n "${chunk}" ]]; then
          printf '%s\n' "${chunk}"
        fi
        log_lines="${line_count}"
      fi
    fi
    echo "Waiting for the hypervisor test run..."
    sleep 30
  done

  relay_stop
  if hv_ssh "test -f ~/runner/log-relay.log"; then
    hv_ssh "cat ~/runner/log-relay.log" > "$ARTIFACT_DIR/log-relay.log" || true
  fi

  step_marker "Collect the test artifacts"
  mkdir -p "$ARTIFACT_DIR"
  if hv_ssh "test -d ~/runner/artifacts"; then
    hv_ssh "tar -C ~/runner/artifacts -cf - ." | tar -C "$ARTIFACT_DIR" -xf - || true
  fi
  if hv_ssh "test -f ~/runner/tests-output.log"; then
    hv_ssh "cat ~/runner/tests-output.log" > "$ARTIFACT_DIR/tests-output.log"
    cat "$ARTIFACT_DIR/tests-output.log"
  fi
  rc="$(hv_ssh "cat ~/runner/test.exitcode" 2>/dev/null || echo 1)"
  step_marker "PTP test phase complete (exit ${rc})"
  exit "$rc"
fi
