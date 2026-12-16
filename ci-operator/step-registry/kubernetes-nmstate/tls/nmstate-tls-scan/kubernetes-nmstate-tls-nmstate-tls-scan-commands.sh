#!/bin/bash
set -o nounset
set -o errexit
set -o pipefail

# NMState-specific TLS scan: runs the tls-scanner against the three nmstate Services
# from a restricted pod in openshift-monitoring. No RBAC, NetworkPolicy, or SCC changes.

if test -f "${SHARED_DIR}/proxy-conf.sh"; then
  # shellcheck disable=SC1090
  source "${SHARED_DIR}/proxy-conf.sh"
fi

# Hardcoded nmstate Service targets and Modern profile (job config retains them for docs but step hardcodes)
TARGETS="nmstate-webhook.openshift-nmstate.svc:443,nmstate-monitor.openshift-nmstate.svc:8443,nmstate-console-plugin.openshift-nmstate.svc:9443"
TLS_PROFILE_TYPE="Modern"

SCANNER_IMAGE="${PULL_SPEC_TLS_SCANNER_TOOL}"
ARTIFACT_DIR="${ARTIFACT_DIR:-/tmp/artifacts}"
SCANNER_ARTIFACT_DIR="${ARTIFACT_DIR}/tls-scanner"
mkdir -p "${SCANNER_ARTIFACT_DIR}"

# Scanner pod resources from job env (defaults match job config)
scanner_cpu_request="${SCANNER_CPU_REQUEST:-1}"
scanner_cpu_limit="${SCANNER_CPU_LIMIT:-2}"
scanner_mem_request="${SCANNER_MEM_REQUEST:-1Gi}"
scanner_mem_limit="${SCANNER_MEM_LIMIT:-2Gi}"
echo "Scanner pod resources: cpu=${scanner_cpu_request}/${scanner_cpu_limit} memory=${scanner_mem_request}/${scanner_mem_limit}"

# Namespace for the pod: openshift-monitoring (existing, not created/deleted by this step)
NAMESPACE="openshift-monitoring"

# Pod name will be determined from API generateName result; cleanup only after ownership
POD_NAME=""
_CLEANUP_POD_NAME=""
_CLEANUP_NAMESPACE="${NAMESPACE}"
cleanup() {
  if [[ -n "${_CLEANUP_POD_NAME:-}" ]]; then
    echo "Cleaning up pod ${_CLEANUP_POD_NAME} in ${_CLEANUP_NAMESPACE}..."
    # Remove only the pod this invocation created (per-run name from API, ignore errors, don't mask exit code)
    oc delete pod "${_CLEANUP_POD_NAME}" -n "${_CLEANUP_NAMESPACE}" --ignore-not-found --wait=false || true
  fi
}
# Trap not armed yet — will be armed only after successful create with returned name

# Verify image is set (step dependency ensures it is)
if [[ -z "${SCANNER_IMAGE:-}" ]]; then
  echo "PULL_SPEC_TLS_SCANNER_TOOL not set" >&2; exit 1
fi

echo "=== NMState TLS Scanner ==="
echo "Image: ${SCANNER_IMAGE}"
echo "Targets: ${TARGETS}"
echo "TLS profile: ${TLS_PROFILE_TYPE}"
echo "Pod: ${POD_NAME} in ${NAMESPACE} (restricted, non-host, automountServiceAccountToken false)"
echo "Artifact dir: ${SCANNER_ARTIFACT_DIR}"

# Create the scanner pod: restricted SCC, arbitrary UID, no hostNetwork/hostPID, no RBAC
# Use generateName so API allocates a unique per-run name; capture returned name for ownership
echo "Creating scanner pod in ${NAMESPACE} with generateName..."
create_output=$(cat <<EOF | oc create -f - -o name 2>&1
apiVersion: v1
kind: Pod
metadata:
  generateName: nmstate-tls-scanner-
  namespace: ${NAMESPACE}
  labels:
    app: nmstate-tls-scanner
    ci.openshift.io/job: nmstate-tls-scan
    ci.openshift.io/build-id: "${BUILD_ID:-unknown}"
spec:
  automountServiceAccountToken: false
  serviceAccountName: default
  restartPolicy: Never
  hostNetwork: false
  hostPID: false
  dnsPolicy: ClusterFirst
  containers:
  - name: scanner
    image: ${SCANNER_IMAGE}
    command:
    - /bin/bash
    - -c
    - |
      mkdir -p /results
      # Verify artifact path is writable with arbitrary UID (restricted SCC)
      touch /results/.writable-test || { echo "cannot write to /results" >&2; exit 1; }
      rm -f /results/.writable-test
      /usr/local/bin/tls-scanner -j 4 --targets=${TARGETS} --tls-profile-type ${TLS_PROFILE_TYPE} \
        --json-file /results/results.json \
        --csv-file /results/results.csv \
        --junit-file /results/junit_tls_scan.xml \
        --log-file /results/scan.log 2>&1 | tee /results/output.log
      SCAN_EXIT_CODE=\${PIPESTATUS[0]}
      echo "Scan complete. Exit code: \${SCAN_EXIT_CODE}" | tee -a /results/output.log
      touch /results/scan.done
      # Keep pod alive for artifact collection before exiting with scanner code
      sleep 60
      exit \${SCAN_EXIT_CODE}
    resources:
      requests:
        cpu: "${scanner_cpu_request}"
        memory: ${scanner_mem_request}
      limits:
        cpu: "${scanner_cpu_limit}"
        memory: ${scanner_mem_limit}
    securityContext:
      allowPrivilegeEscalation: false
      runAsNonRoot: true
      capabilities:
        drop:
        - ALL
      seccompProfile:
        type: RuntimeDefault
    volumeMounts:
    - name: results
      mountPath: /results
  volumes:
  - name: results
    emptyDir: {}
EOF
)
create_exit=$?
echo "${create_output}"
if [[ ${create_exit} -ne 0 ]]; then
  echo "Failed to create pod (create exit ${create_exit}): ${create_output}" >&2
  exit 1
fi
# Capture pod name from API output (e.g. "pod/nmstate-tls-scanner-abc12 created")
POD_NAME=$(echo "${create_output}" | sed -n 's|pod/\(.*\) created|\1|p' | tr -d ' \n')
if [[ -z "${POD_NAME}" ]]; then
  # Fallback: try to extract from -o name output if different format
  POD_NAME=$(echo "${create_output}" | awk -F'/' '{print $2}' | awk '{print $1}')
fi
if [[ -z "${POD_NAME}" ]]; then
  echo "Failed to parse pod name from create output: ${create_output}" >&2
  exit 1
fi
# Arm deletion only after ownership established (using returned name)
_CLEANUP_POD_NAME="${POD_NAME}"
trap cleanup EXIT
echo "Pod ${POD_NAME} created (per-run, owned)"

echo "Waiting for scanner pod to start..."
oc wait --for=condition=Ready pod/${POD_NAME} -n "${NAMESPACE}" --timeout=5m || {
  echo "Pod failed to start:"
  oc describe pod/${POD_NAME} -n "${NAMESPACE}" || true
  oc get events -n "${NAMESPACE}" --field-selector involvedObject.name=${POD_NAME} || true
  exit 1
}

echo "Streaming scanner logs (live)..."
oc logs -f pod/${POD_NAME} -n "${NAMESPACE}" &
LOGS_PID=$!

echo "Waiting for scan to finish (pod stays alive 60s after scan for artifact collection)..."
while true; do
  phase=$(oc get pod/${POD_NAME} -n "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
  echo "Poll: phase=${phase}"
  if oc exec pod/${POD_NAME} -n "${NAMESPACE}" -- test -f /results/scan.done 2>/dev/null; then
    echo "/results/scan.done found — proceeding to copy artifacts"
    break
  fi
  if [[ "$phase" == "Succeeded" || "$phase" == "Failed" ]]; then
    echo "Warning: pod ${phase} before artifact collection — oc cp may fail"
    break
  fi
  sleep 10
done

echo "Copying artifacts..."
oc cp "${NAMESPACE}/${POD_NAME}:/results/." "${SCANNER_ARTIFACT_DIR}/" || echo "Warning: Failed to copy some artifacts"

# Copy JUnit for Spyglass (preserve on both success and failure)
if [[ -f "${SCANNER_ARTIFACT_DIR}/junit_tls_scan.xml" ]]; then
  junit_artifact="${ARTIFACT_DIR}/junit_tls_scan.xml"
  cp "${SCANNER_ARTIFACT_DIR}/junit_tls_scan.xml" "${junit_artifact}" || true
  echo "JUnit results copied to ${junit_artifact} for Spyglass"
fi

# Log output for debugging
if [[ -f "${SCANNER_ARTIFACT_DIR}/output.log" ]]; then
  echo "=== Scanner output.log tail ==="
  tail -n 50 "${SCANNER_ARTIFACT_DIR}/output.log" || true
fi

wait $LOGS_PID 2>/dev/null || true

# Explicit validation: fail if any target missing, skipped, or lacks OK Modern APIServer verdict
echo "Validating nmstate targets against ${SCANNER_ARTIFACT_DIR}/results.json..."
if ! python3 - "${TARGETS}" "${SCANNER_ARTIFACT_DIR}/results.json" "${SCANNER_ARTIFACT_DIR}/results.csv" <<'PY'
import sys, json, csv, os
targets_str = sys.argv[1]
json_path = sys.argv[2]
csv_path = sys.argv[3]
targets = [t.strip() for t in targets_str.split(',') if t.strip()]
try:
    with open(json_path) as f:
        data = json.load(f)
except Exception as e:
    print(f"ERROR: cannot read {json_path}: {e}", file=sys.stderr)
    sys.exit(1)
found = {}
for ip_res in data.get('ip_results', []):
    ip = ip_res.get('ip', '')
    for pr in ip_res.get('port_results', []):
        port = pr.get('port')
        if ip and port:
            key = f"{ip}:{port}"
            found[key] = pr
missing = []
not_ok = []
non_compliant = []
for t in targets:
    pr = found.get(t)
    if pr is None:
        missing.append(t)
        print(f"MISSING: target {t} not found in results.json", file=sys.stderr)
        continue
    status = pr.get('status')
    if status != 'OK':
        not_ok.append(t)
        print(f"NOT_OK: target {t} status {status} reason={pr.get('reason','')} (expected OK)", file=sys.stderr)
        continue
    comp = pr.get('api_server_tls_config_compliance')
    if comp is None:
        non_compliant.append(t)
        print(f"NON_COMPLIANT: target {t} has no APIServer compliance result (expected Modern)", file=sys.stderr)
        continue
    if comp.get('configured_profile') != 'Modern':
        non_compliant.append(t)
        print(f"NON_COMPLIANT: target {t} has wrong profile '{comp.get('configured_profile')}' (expected Modern)", file=sys.stderr)
        continue
    if not (comp.get('version') and comp.get('ciphers')):
        non_compliant.append(t)
        print(f"NON_COMPLIANT: target {t} Modern APIServer compliance failed: version={comp.get('version')} ciphers={comp.get('ciphers')} profile={comp.get('configured_profile')}", file=sys.stderr)
        continue
    print(f"OK: target {t} status OK and Modern APIServer compliant (version={comp.get('version')} ciphers={comp.get('ciphers')} profile={comp.get('configured_profile')})")
if os.path.exists(csv_path):
    try:
        with open(csv_path) as f:
            reader = csv.DictReader(f)
            csv_found = set(f"{row.get('IP')}:{row.get('Port')}" for row in reader if row.get('IP') and row.get('Port'))
            for t in targets:
                if t not in csv_found:
                    print(f"CSV_MISSING: {t} not in results.csv", file=sys.stderr)
    except Exception as e:
        print(f"WARN: cannot check CSV {csv_path}: {e}", file=sys.stderr)
if missing or not_ok or non_compliant:
    print(f"VALIDATION FAILED: {len(targets)} targets, {len(missing)} missing, {len(not_ok)} not OK, {len(non_compliant)} non-compliant", file=sys.stderr)
    sys.exit(1)
else:
    print(f"VALIDATION PASSED: all {len(targets)} nmstate targets are OK and Modern APIServer compliant")
PY
then
  echo "NMState target validation failed — preserving artifacts and failing step" >&2
  echo "Artifacts at ${SCANNER_ARTIFACT_DIR}/results.json, results.csv, junit_tls_scan.xml, output.log" >&2
  exit 1
fi
echo "NMState target validation succeeded"

# Check pod exit code (scanner exits non-zero on compliance failures; preserve artifacts before checking)
pod_phase=$(oc get pod/${POD_NAME} -n "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
pod_exit_code=$(oc get pod/${POD_NAME} -n "${NAMESPACE}" -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null || echo "")
echo "Scanner pod phase=${pod_phase} exitCode=${pod_exit_code}"

if [[ "${pod_phase}" == "Failed" ]]; then
  echo "Scanner pod failed (exit ${pod_exit_code}) — check validation above for compliance failures" >&2
  exit "${pod_exit_code:-1}"
elif [[ "${pod_phase}" != "Succeeded" ]]; then
  # Wait briefly for terminal phase
  for i in 1 2 3 4 5 6; do
    sleep 5
    pod_phase=$(oc get pod/${POD_NAME} -n "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
    if [[ "${pod_phase}" == "Succeeded" || "${pod_phase}" == "Failed" ]]; then break; fi
  done
  if [[ "${pod_phase}" == "Failed" ]]; then
    pod_exit_code=$(oc get pod/${POD_NAME} -n "${NAMESPACE}" -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null || echo "")
    echo "Scanner pod failed after wait: ${pod_phase} ${pod_exit_code}" >&2
    exit "${pod_exit_code:-1}"
  elif [[ "${pod_phase}" != "Succeeded" ]]; then
    echo "Scanner pod did not complete (phase ${pod_phase})" >&2
    oc describe pod/${POD_NAME} -n "${NAMESPACE}" || true
    exit 1
  fi
fi

echo "=== NMState TLS Scanner Complete ==="
echo "Artifacts saved to: ${SCANNER_ARTIFACT_DIR}"
ls -la "${SCANNER_ARTIFACT_DIR}" || true

# Cleanup handled by trap (only the returned per-run pod); explicit delete here would double-delete
# Keep trap armed until exit; it will run on both success and failure without masking exit code
# No explicit delete needed — trap will handle it

