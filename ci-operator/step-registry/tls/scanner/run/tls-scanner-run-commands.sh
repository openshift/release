#!/bin/bash
set -o nounset
set -o errexit
set -o pipefail

# Clusters behind a bastion (e.g. baremetal dev-scripts) are only reachable
# through the proxy configured by the install steps.
if test -f "${SHARED_DIR}/proxy-conf.sh"; then
  # shellcheck disable=SC1090
  source "${SHARED_DIR}/proxy-conf.sh"
fi

run_tls_scan() {

  local scanner_pod_mode="${SCANNER_POD_MODE:-false}"
  case "${scanner_pod_mode}" in
    true|false) ;;
    *) echo "Invalid SCANNER_POD_MODE: expected true or false" >&2; exit 1 ;;
  esac
  local pqc_report_only="${PQC_REPORT_ONLY:-false}"
  case "${pqc_report_only}" in
    true|false) ;;
    *) echo "Invalid PQC_REPORT_ONLY: expected true or false" >&2; exit 1 ;;
  esac
  local export_csv="${TLS_SCANNER_EXPORT_CSV:-false}"
  case "${export_csv}" in
    true|false) ;;
    *) echo "Invalid TLS_SCANNER_EXPORT_CSV: expected true or false" >&2; exit 1 ;;
  esac
  if [[ "${scanner_pod_mode}" == "true" && ( -n "${SCANNER_NAMESPACE:-}" || -n "${TLS_SCANNER_CLUSTER_LABEL:-}" ) ]]; then
      echo "SCANNER_POD_MODE requires the scanner-owned namespace and no cluster label" >&2
      exit 1
  fi

  # Explicit opt-in for CI metrics allowance (nmstate main only, default off)
  local ci_allow_metrics="${CI_ALLOW_METRICS_8443:-false}"
  case "${ci_allow_metrics}" in
    true|false) ;;
    *) echo "Invalid CI_ALLOW_METRICS_8443: expected true or false" >&2; exit 1 ;;
  esac
  if [[ "${ci_allow_metrics}" == "true" ]]; then
      # Reject incompatible modes before touching cluster state
      if [[ "${scanner_pod_mode}" != "true" ]]; then
          echo "Invalid CI_ALLOW_METRICS_8443=true: requires SCANNER_POD_MODE=true" >&2
          exit 1
      fi
      if [[ -n "${SCANNER_NAMESPACE:-}" ]]; then
          echo "Invalid CI_ALLOW_METRICS_8443=true: incompatible with SCANNER_NAMESPACE override (must use owned tls-scanner namespace)" >&2
          exit 1
      fi
      if [[ -n "${TLS_SCANNER_CLUSTER_LABEL:-}" ]]; then
          echo "Invalid CI_ALLOW_METRICS_8443=true: incompatible with TLS_SCANNER_CLUSTER_LABEL (must be empty)" >&2
          exit 1
      fi
      if [[ -z "${TARGETS:-}" ]]; then
          echo "Invalid CI_ALLOW_METRICS_8443=true: requires TARGETS to be set" >&2
          exit 1
      fi
      echo "CI metrics allowance opt-in enabled (per-run policy will be created)"
  fi

  # TLS Scanner - scans TLS configurations of all pods in the cluster
  local NAMESPACE="${SCANNER_NAMESPACE:-tls-scanner}"
  local OWNS_NAMESPACE=true
  # When SCANNER_NAMESPACE is explicitly set, deploy into an existing namespace
  # (do not create/delete it). Check the variable itself, not the resolved value,
  # so that SCANNER_NAMESPACE=tls-scanner is also treated as externally owned.
  if [[ -n "${SCANNER_NAMESPACE:-}" ]]; then
      OWNS_NAMESPACE=false
  fi
  local SCANNER_IMAGE="${PULL_SPEC_TLS_SCANNER_TOOL}"
  local ARTIFACT_DIR="${ARTIFACT_DIR:-/tmp/artifacts}"

  if [[ -n "${TLS_SCANNER_CLUSTER_LABEL:-}" ]]; then
    if [[ "${PQC_CHECK:-false}" == "true" ]]; then
      SCANNER_ARTIFACT_DIR="${ARTIFACT_DIR}/tls-scanner/pqc-${TLS_SCANNER_CLUSTER_LABEL}"
    else
      SCANNER_ARTIFACT_DIR="${ARTIFACT_DIR}/tls-scanner/${TLS_SCANNER_CLUSTER_LABEL}"
    fi
    case "${TLS_SCANNER_CLUSTER_LABEL}" in
      management)
        export KUBECONFIG="${SHARED_DIR}/kubeconfig"
        if [[ -z "${SCAN_NAMESPACE:-}" && -f "${SHARED_DIR}/cluster-name" ]]; then
          CLUSTER_NAME="$(<"${SHARED_DIR}/cluster-name")"
          SCAN_NAMESPACE="clusters-${CLUSTER_NAME}"
        fi
        ;;
      guest)
        export KUBECONFIG="${SHARED_DIR}/nested_kubeconfig"
        ;;
      *)
        echo "Unknown TLS_SCANNER_CLUSTER_LABEL: ${TLS_SCANNER_CLUSTER_LABEL}"
        exit 1
        ;;
    esac
  else
    SCANNER_ARTIFACT_DIR="${ARTIFACT_DIR}/tls-scanner"
  fi

  echo "TLS scanner target: ${TLS_SCANNER_CLUSTER_LABEL:-default} cluster"
  echo "KUBECONFIG: ${KUBECONFIG:-<unset>}"
  if [[ -n "${SCAN_NAMESPACE:-}" ]]; then
    echo "Namespace filter: ${SCAN_NAMESPACE}"
  fi

  # Determine scanner arguments: explicit Service targets (opt-in) or legacy discovery
  if [[ -n "${TARGETS:-}" ]]; then
      # Validate TARGETS as comma-separated host:port list without shell/YAML interpretation
      # Reject whitespace entirely to avoid shell word splitting and YAML quoting issues
      if [[ "${TARGETS}" =~ [[:space:]] ]]; then
          echo "Invalid TARGETS: must not contain whitespace" >&2
          echo "Value: ${TARGETS}" >&2
          exit 1
      fi
      local targets_trimmed="${TARGETS}"
      if [[ -z "${targets_trimmed}" ]]; then
          echo "Invalid TARGETS: must not be empty" >&2
          exit 1
      fi
      # Reject any shell metacharacters beyond allowed set (alphanumerics, dot, hyphen, underscore, colon, comma)
      # This ensures the value can be passed as one --targets argument without shell interpolation
      if [[ "${targets_trimmed}" =~ [^a-zA-Z0-9.,:_-] ]]; then
          echo "Invalid TARGETS: contains disallowed characters (only alphanumeric, dot, hyphen, underscore, colon, comma allowed)" >&2
          echo "Value: ${TARGETS}" >&2
          exit 1
      fi
      local host_pat='[a-zA-Z0-9]([a-zA-Z0-9_.-]*[a-zA-Z0-9])?'
      local target_pat="^${host_pat}:[0-9]{1,5}(,${host_pat}:[0-9]{1,5})*$"
      if ! [[ "${targets_trimmed}" =~ ${target_pat} ]]; then
          echo "Invalid TARGETS: expected comma-separated host:port list (e.g. svc.ns.svc:443,svc2.ns.svc:8443)" >&2
          echo "Value: ${TARGETS}" >&2
          exit 1
      fi
      IFS=',' read -ra target_array <<< "${targets_trimmed}"
      for t in "${target_array[@]}"; do
          local port="${t##*:}"
          if ! [[ "${port}" =~ ^[0-9]+$ ]] || (( 10#${port} < 1 || 10#${port} > 65535 )); then
              echo "Invalid TARGETS: port ${port} out of range (1-65535) in target ${t}" >&2
              exit 1
          fi
      done
      # Modern-only opt-in: require TLS_PROFILE_TYPE to be explicitly Modern before scanning
      if [[ -z "${TLS_PROFILE_TYPE:-}" ]]; then
          echo "Invalid TARGETS: TLS_PROFILE_TYPE must be set to Modern for explicit Service scan (Modern-only opt-in)" >&2
          exit 1
      fi
      local tls_profile_check="${TLS_PROFILE_TYPE//[[:space:]]/}"
      tls_profile_check="${tls_profile_check,,}"
      if [[ "${tls_profile_check}" != "modern" ]]; then
          echo "Invalid TLS_PROFILE_TYPE '${TLS_PROFILE_TYPE}' for explicit TARGETS scan: expected Modern (only Modern is allowed for this opt-in)" >&2
          exit 1
      fi
      # Safe to pass as one --targets argument: validated to contain only safe characters, no spaces
      SCANNER_ARGS="--targets=${targets_trimmed}"
      echo "Explicit targets mode: ${targets_trimmed}"
      echo "TLS profile enforcement: Modern (verified via APIServer compliance)"
      if [[ -n "${SCAN_NAMESPACE:-}" ]]; then
          echo "Note: SCAN_NAMESPACE is set but ignored in explicit TARGETS mode (all targets scanned directly)" >&2
      fi
      if [[ -n "${COMPONENT_FILTER:-}" ]]; then
          echo "Note: COMPONENT_FILTER is set but ignored in explicit TARGETS mode" >&2
      fi
      if [[ -n "${SCAN_LIMIT_IPS:-}" && "${SCAN_LIMIT_IPS}" != "0" ]]; then
          echo "Note: SCAN_LIMIT_IPS is set but ignored in explicit TARGETS mode" >&2
      fi
  else
      if [[ -n "${SCAN_NAMESPACE:-}" ]]; then
          SCANNER_ARGS="--all-pods --namespace-filter ${SCAN_NAMESPACE}"
      else
          SCANNER_ARGS="--all-pods"
      fi

      if [[ -n "${COMPONENT_FILTER:-}" ]]; then
          local component_name='[a-zA-Z0-9]([a-zA-Z0-9_.-]*[a-zA-Z0-9])?'
          local component_list="^[[:blank:]]*${component_name}[[:blank:]]*(,[[:blank:]]*${component_name}[[:blank:]]*)*$"
          if [[ ! "${COMPONENT_FILTER}" =~ ${component_list} ]]; then
              echo "Invalid COMPONENT_FILTER: expected comma-separated component names" >&2
              exit 1
          fi
          local component_filter_arg
          printf -v component_filter_arg '%q' "--component-filter=${COMPONENT_FILTER}"
          SCANNER_ARGS="${SCANNER_ARGS} ${component_filter_arg}"
          echo "Component filter: ${COMPONENT_FILTER}"
      fi

      if [[ -n "${SCAN_LIMIT_IPS:-}" && "${SCAN_LIMIT_IPS}" != "0" ]]; then
          SCANNER_ARGS="${SCANNER_ARGS} --limit-ips ${SCAN_LIMIT_IPS}"
          echo "Limiting scan to ${SCAN_LIMIT_IPS} IPs (smoke testing)."
      fi
  fi

  # Enable post-quantum cryptography checks when requested (applies to both modes)
  if [[ "${PQC_CHECK:-false}" == "true" ]]; then
      SCANNER_ARGS="${SCANNER_ARGS} --pqc-check"
      echo "PQC readiness mode enabled: checks TLS 1.3 support and mlkem or mlkem25519 support per target."
  fi

  # Assert TLS named groups/curves independently of PQC readiness (applies to both modes)
  if [[ -n "${EXPECTED_GROUPS:-}" ]]; then
      local groups_mode="${EXPECTED_GROUPS_MODE:-contains}"
      case "${groups_mode}" in
        contains|exact) ;;
        *)
          echo "Invalid EXPECTED_GROUPS_MODE='${groups_mode}' (expected contains or exact)"
          exit 1
          ;;
      esac
      local expected_groups="${EXPECTED_GROUPS//[[:space:]]/}"
      if [[ -z "${expected_groups}" ]]; then
          echo "EXPECTED_GROUPS must list at least one group after removing whitespace"
          exit 1
      fi
      SCANNER_ARGS="${SCANNER_ARGS} --expected-groups=${expected_groups} --expected-groups-mode=${groups_mode}"
      echo "Expected groups check enabled: groups=${expected_groups} mode=${groups_mode}"
  fi

  # tls-scanner only accepts Old, Intermediate and Modern for
  # --tls-profile-type: a Custom profile has no predefined cipher list, so the
  # CLI override cannot express it (the scanner exits before scanning). For a
  # cluster running a Custom profile (e.g. after tls-groups-configure or
  # hypershift-tls-groups), omit the flag and let the scanner read the
  # effective profile from APIServer/cluster instead. Note that the CLI
  # override implies StrictAllComponents enforcement, while reading from the
  # API honours the cluster's tlsAdherence setting.
  if [[ -n "${TLS_PROFILE_TYPE:-}" ]]; then
      # Trim surrounding whitespace so validation accepts exactly what the
      # scanner itself accepts (its CLI normalizes case and whitespace).
      local tls_profile_type="${TLS_PROFILE_TYPE}"
      tls_profile_type="${tls_profile_type#"${tls_profile_type%%[![:space:]]*}"}"
      tls_profile_type="${tls_profile_type%"${tls_profile_type##*[![:space:]]}"}"
      case "${tls_profile_type,,}" in
        old|intermediate|modern)
          SCANNER_ARGS="${SCANNER_ARGS} --tls-profile-type ${tls_profile_type}"
          echo "Using expected TLS profile type for compliance checks: ${tls_profile_type}"
          ;;
        custom)
          echo "TLS_PROFILE_TYPE=Custom: no --tls-profile-type override, scanner reads the effective profile from APIServer/cluster"
          echo "Note: on HyperShift management passes that profile comes from the shared management cluster's own APIServer CR and is informational only; the expected-groups assertion is profile-independent"
          ;;
        *)
          echo "Invalid TLS_PROFILE_TYPE '${TLS_PROFILE_TYPE}' (supported: Old, Intermediate, Modern, Custom)"
          exit 1
          ;;
      esac
  fi

  # SCANNER_CPU / SCANNER_MEMORY are deprecated but still honoured as fallback
  # defaults for both request and limit when the split vars aren't explicitly
  # set, so that a lower CPU request (e.g. 500m) can get the Pod scheduled
  # while still allowing it to burst up to the higher limit.
  local scanner_cpu_request="${SCANNER_CPU_REQUEST:-${SCANNER_CPU}}"
  local scanner_cpu_limit="${SCANNER_CPU_LIMIT:-${SCANNER_CPU}}"
  local scanner_mem_request="${SCANNER_MEM_REQUEST:-${SCANNER_MEMORY}}"
  local scanner_mem_limit="${SCANNER_MEM_LIMIT:-${SCANNER_MEMORY}}"
  if [[ "${TLS_SCANNER_CLUSTER_LABEL:-}" == "guest" ]]; then
    scanner_cpu_request="${SCANNER_CPU_GUEST_REQUEST:-${SCANNER_CPU_GUEST}}"
    scanner_cpu_limit="${SCANNER_CPU_GUEST_LIMIT:-${SCANNER_CPU_GUEST}}"
    scanner_mem_request="${SCANNER_MEM_GUEST_REQUEST:-${SCANNER_MEMORY_GUEST}}"
    scanner_mem_limit="${SCANNER_MEM_GUEST_LIMIT:-${SCANNER_MEMORY_GUEST}}"
  fi
  echo "Scanner pod resources: cpu=${scanner_cpu_request}/${scanner_cpu_limit} memory=${scanner_mem_request}/${scanner_mem_limit}"

  mkdir -p "${SCANNER_ARTIFACT_DIR}"

  echo "=== TLS Scanner ==="
  echo "Image: ${SCANNER_IMAGE}"

  # For management cluster scans, deploy the scanner pod into the HCP namespace
  # so it satisfies the HCP NetworkPolicy intra-namespace allow rules.
  # The HCP namespace already exists and must not be deleted at cleanup.
  if [[ "${TLS_SCANNER_CLUSTER_LABEL:-}" == "management" && -n "${SCAN_NAMESPACE:-}" ]]; then
      NAMESPACE="${SCAN_NAMESPACE}"
      OWNS_NAMESPACE=false
  fi

  if [[ "${OWNS_NAMESPACE}" == "true" ]]; then
      # Shared clusters can retain tls-scanner resources from prior jobs.
      # Pods are immutable; delete any leftover namespace before recreating.
      echo "Removing any previous tls-scanner resources..."
      oc delete namespace "${NAMESPACE}" --ignore-not-found --wait=true --timeout=120s || true
      oc create namespace "${NAMESPACE}"
  else
      # Just remove any leftover scanner pod from a prior run; do not touch the namespace.
      oc delete pod/tls-scanner -n "${NAMESPACE}" --ignore-not-found --wait=true --timeout=60s || true
  fi

  # CI-only metrics allowance: per-run unique policy (only when CI_ALLOW_METRICS_8443=true)
  local ci_netpol_namespace="openshift-nmstate"
  local ci_netpol_name=""
  _CI_NETPOL_NAME=""
  _CI_NETPOL_NAMESPACE="${ci_netpol_namespace}"
  _CI_NETPOL_CREATED="false"

  # Snapshot locals into global variables so the EXIT trap can reference them
  # after run_tls_scan returns and locals go out of scope.
  _CLEANUP_NAMESPACE="${NAMESPACE}"
  _CLEANUP_OWNS_NAMESPACE="${OWNS_NAMESPACE}"
  cleanup() {
      echo "Cleaning up..."
      # Remove CI-owned NetworkPolicy if created (preserve scan result, ignore delete errors)
      if [[ "${_CI_NETPOL_CREATED:-false}" == "true" ]]; then
          echo "Removing CI metrics allowance NetworkPolicy ${_CI_NETPOL_NAME}..."
          oc delete networkpolicy "${_CI_NETPOL_NAME}" -n "${_CI_NETPOL_NAMESPACE}" --ignore-not-found --wait=false || true
      fi
      if [[ "${_CLEANUP_OWNS_NAMESPACE}" == "true" ]]; then
          oc delete namespace "${_CLEANUP_NAMESPACE}" --ignore-not-found --wait=false || true
      else
          oc delete pod/tls-scanner -n "${_CLEANUP_NAMESPACE}" --ignore-not-found --wait=false || true
      fi
  }
  trap cleanup EXIT

  # hostNetwork/hostPID are required for host-mode scanning but defeat NetworkPolicy
  # for pod-mode management cluster scans (host-networked pods source from the node
  # IP, which does not match any pod/namespace selector in HCP ingress rules).
  # Pod-mode scanning uses the kube API for discovery and exec, so neither is needed.
  local pod_annotations=""
  local run_as_user_yaml="      runAsUser: 65532"
  if [[ "${scanner_pod_mode}" == "true" ]]; then
      pod_annotations="  annotations:
    openshift.io/required-scc: restricted-v2"
      run_as_user_yaml=""
  fi
  if [[ "${OWNS_NAMESPACE}" == "false" || "${scanner_pod_mode}" == "true" ]]; then
      HOST_NETWORK="false"
      HOST_PID="false"
      # PodSecurity restricted-compliant securityContext for HCP namespace scans.
      # The scanner binary only needs kube API access in pod-mode, so root is not required.
      SECURITY_CONTEXT_YAML="      allowPrivilegeEscalation: false
      runAsNonRoot: true
${run_as_user_yaml}
      capabilities:
        drop:
        - ALL
      seccompProfile:
        type: RuntimeDefault"
  else
      HOST_NETWORK="true"
      HOST_PID="true"
      SECURITY_CONTEXT_YAML="      privileged: true
      runAsUser: 0"
  fi

  # Explicit Service targets require cluster DNS for *svc resolution; hostNetwork pods default to host DNS.
  local dns_policy_yaml=""
  if [[ -n "${TARGETS:-}" ]]; then
      if [[ "${HOST_NETWORK}" == "true" ]]; then
          dns_policy_yaml="  dnsPolicy: ClusterFirstWithHostNet"
      else
          dns_policy_yaml="  dnsPolicy: ClusterFirst"
      fi
      echo "Explicit targets: using ${dns_policy_yaml#*: } DNS policy for Service name resolution"
  fi

  # CI-only metrics allowance for regular-pod mode (main job): allow 8443 to metrics only from tls-scanner pods
  if [[ "${ci_allow_metrics}" == "true" ]]; then
      # Generate per-run unique name to avoid adopting existing policy (record API name)
      local ci_netpol_suffix
      ci_netpol_suffix="$(date +%s)-$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n' 2>/dev/null || printf '%04x' $RANDOM)"
      if [[ -n "${BUILD_ID:-}" ]]; then
          ci_netpol_suffix="${BUILD_ID}-${ci_netpol_suffix}"
      fi
      ci_netpol_name="ci-tls-scanner-allow-metrics-8443-${ci_netpol_suffix}"
      ci_netpol_name="${ci_netpol_name,,}"
      ci_netpol_name="${ci_netpol_name//_/-}"
      ci_netpol_name="${ci_netpol_name:0:253}"
      if ! [[ "${ci_netpol_name}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
          echo "Invalid generated NetworkPolicy name ${ci_netpol_name}" >&2; exit 1
      fi
      _CI_NETPOL_NAME="${ci_netpol_name}"
      echo "Applying CI metrics allowance NetworkPolicy ${_CI_NETPOL_NAME} in ${ci_netpol_namespace} (per-run)..."
      local create_output
      create_output=$(cat <<EOF | oc create -f - 2>&1
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${_CI_NETPOL_NAME}
  namespace: ${ci_netpol_namespace}
  labels:
    ci.openshift.io/owned: tls-scanner
    ci.openshift.io/job: tls-adherence
    ci.openshift.io/build-id: "${BUILD_ID:-unknown}"
spec:
  podSelector:
    matchLabels:
      app: kubernetes-nmstate
      component: kubernetes-nmstate-metrics
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: tls-scanner
      podSelector:
        matchLabels:
          app: tls-scanner
    ports:
    - port: 8443
      protocol: TCP
  policyTypes:
  - Ingress
EOF
) || { echo "Failed to create CI metrics allowance policy ${_CI_NETPOL_NAME}: ${create_output}" >&2; exit 1; }
      if ! echo "${create_output}" | grep -q "${_CI_NETPOL_NAME}"; then
          echo "Warning: unexpected create output: ${create_output}" >&2
      fi
      _CI_NETPOL_CREATED="true"
      echo "CI metrics allowance policy ${_CI_NETPOL_NAME} created: ${create_output}"
  fi

  # Grant cluster-admin to the default service account for full API access
  oc adm policy add-cluster-role-to-user cluster-admin -z default -n "${NAMESPACE}"

  # Grant privileged SCC to the service account (required for hostNetwork/hostPID/privileged
  # container in host-mode scans).
  if [[ "${OWNS_NAMESPACE}" == "true" && "${scanner_pod_mode}" == "false" ]]; then
      oc adm policy add-scc-to-user privileged -z default -n "${NAMESPACE}"
  fi

  # Wait for RBAC/SCC changes to propagate before creating the pod
  # This ensures the SCC admission controller sees the new binding
  echo "Waiting for RBAC/SCC changes to propagate..."
  sleep 10

  # Create the scanner pod
  cat <<EOF | oc create -f -
apiVersion: v1
kind: Pod
metadata:
  name: tls-scanner
  namespace: ${NAMESPACE}
${pod_annotations}
  labels:
    app: tls-scanner
    # Required when running in an HCP namespace (OWNS_NAMESPACE=false): HyperShift's
    # management-kas NetworkPolicy isolates pods without this label from the management
    # cluster kube API (172.30.x.x service CIDR) via OVN ACLs that sit below standard
    # NetworkPolicy. The label exempts the scanner so it can list pods via the
    # management cluster API, which is the first thing tls-scanner does on startup.
    hypershift.openshift.io/need-management-kas-access: "true"
spec:
  serviceAccountName: default
  restartPolicy: Never
  hostNetwork: ${HOST_NETWORK}
  hostPID: ${HOST_PID}
${dns_policy_yaml}
  containers:
  - name: scanner
    image: ${SCANNER_IMAGE}
    command:
    - /bin/bash
    - -c
    - |
      mkdir -p /results
      /usr/local/bin/tls-scanner -j 4 ${SCANNER_ARGS} \
        --json-file /results/results.json \
        --csv-file /results/results.csv \
        --junit-file /results/junit_tls_scan.xml \
        --log-file /results/scan.log 2>&1 | tee /results/output.log
      SCAN_EXIT_CODE=\${PIPESTATUS[0]}
      echo "Scan complete. Exit code: \${SCAN_EXIT_CODE}" | tee -a /results/output.log
      touch /results/scan.done
      # Keep pod alive for artifact collection before exiting with the scanner's code.
      sleep 120
      exit \${SCAN_EXIT_CODE}
    resources:
      requests:
        cpu: "${scanner_cpu_request}"
        memory: ${scanner_mem_request}
      limits:
        cpu: "${scanner_cpu_limit}"
        memory: ${scanner_mem_limit}
    securityContext:
${SECURITY_CONTEXT_YAML}
    volumeMounts:
    - name: results
      mountPath: /results
  volumes:
  - name: results
    emptyDir: {}
EOF

  echo "Waiting for scanner pod to start..."
  oc wait --for=condition=Ready pod/tls-scanner -n "${NAMESPACE}" --timeout=5m || {
      echo "Pod failed to start:"
      oc describe pod/tls-scanner -n "${NAMESPACE}"
      oc get events -n "${NAMESPACE}"
      exit 1
  }

  echo "Streaming scanner logs (live)..."
  oc logs -f pod/tls-scanner -n "${NAMESPACE}" &
  LOGS_PID=$!

  echo "Waiting for scan to finish (pod stays alive 120s after scan for artifact collection)..."
  while true; do
      phase=$(oc get pod/tls-scanner -n "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
      echo "Poll: phase=${phase}"
      # Scanner completion check first — must copy artifacts while pod is still running.
      if oc exec pod/tls-scanner -n "${NAMESPACE}" -- test -f /results/scan.done 2>/dev/null; then
          echo "/results/scan.done found — proceeding to copy artifacts"
          break
      fi
      # Fallback: pod already exited (sleep window expired or crash).
      if [[ "$phase" == "Succeeded" || "$phase" == "Failed" ]]; then
          echo "Warning: pod ${phase} before artifact collection — oc cp will likely fail"
          break
      fi
      sleep 15
  done

  echo "Copying artifacts..."
  oc cp "${NAMESPACE}/tls-scanner:/results/." "${SCANNER_ARTIFACT_DIR}/" || echo "Warning: Failed to copy some artifacts"

  if [[ "${export_csv}" == "true" ]]; then
      if [[ ! -f "${SCANNER_ARTIFACT_DIR}/results.csv" ]]; then
          echo "TLS_SCANNER_EXPORT_CSV is set but results.csv was not collected"
          exit 1
      fi
      cp "${SCANNER_ARTIFACT_DIR}/results.csv" "${SHARED_DIR}/tls-scanner-results.csv"
      echo "Copied results.csv to ${SHARED_DIR}/tls-scanner-results.csv"
  fi

  if [[ -f "${SCANNER_ARTIFACT_DIR}/junit_tls_scan.xml" ]]; then
      if [[ "${PQC_CHECK:-false}" == "true" && -n "${TLS_SCANNER_CLUSTER_LABEL:-}" ]]; then
        junit_artifact="${ARTIFACT_DIR}/junit_pqc_scan_${TLS_SCANNER_CLUSTER_LABEL}.xml"
      elif [[ -n "${TLS_SCANNER_CLUSTER_LABEL:-}" ]]; then
        junit_artifact="${ARTIFACT_DIR}/junit_tls_scan_${TLS_SCANNER_CLUSTER_LABEL}.xml"
      else
        junit_artifact="${ARTIFACT_DIR}/junit_tls_scan.xml"
      fi
      cp "${SCANNER_ARTIFACT_DIR}/junit_tls_scan.xml" "${junit_artifact}"
      echo "JUnit results copied to ${junit_artifact} for Spyglass"
  fi

  # Explicit Service targets validation: must have OK Modern-compliant result for each expected target
  # Preserve artifacts on failure (artifacts already copied above), then fail step if any check fails
  if [[ -n "${TARGETS:-}" ]]; then
      echo "Validating explicit targets against ${SCANNER_ARTIFACT_DIR}/results.json..."
      if ! python3 - "${TARGETS}" "${SCANNER_ARTIFACT_DIR}/results.json" "${SCANNER_ARTIFACT_DIR}/results.csv" <<'PY'
import sys, json, csv, os
targets_str = sys.argv[1]
json_path = sys.argv[2]
csv_path = sys.argv[3]
targets = [t.strip() for t in targets_str.split(',') if t.strip()]
# Load JSON
try:
    with open(json_path) as f:
        data = json.load(f)
except Exception as e:
    print(f"ERROR: cannot read {json_path}: {e}", file=sys.stderr)
    sys.exit(1)
# Build map host:port -> PortResult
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
        print(f"MISSING: target {t} not found in results.json (no scan job or no result)", file=sys.stderr)
        continue
    status = pr.get('status')
    if status != 'OK':
        not_ok.append(t)
        print(f"NOT_OK: target {t} status {status} reason={pr.get('reason','')} (expected OK)", file=sys.stderr)
        continue
    comp = pr.get('api_server_tls_config_compliance')
    if comp is None:
        non_compliant.append(t)
        print(f"NON_COMPLIANT: target {t} has no APIServer compliance result (expected Modern APIServer verdict; ingress/kubelet fallback not allowed for this opt-in)", file=sys.stderr)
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
# CSV cross-check (informational)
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
    print(f"VALIDATION PASSED: all {len(targets)} explicit targets are OK and Modern-compliant")
PY
      then
          echo "Explicit target validation failed — preserving artifacts and failing step" >&2
          echo "Artifacts at ${SCANNER_ARTIFACT_DIR}/results.json, results.csv, junit_tls_scan.xml" >&2
          exit 1
      fi
      echo "Explicit target validation succeeded"
  fi

  wait $LOGS_PID 2>/dev/null || true

  # Check final pod status. The scanner exits non-zero when compliance findings
  # are detected. Keep that fatal by default; in PQC report-only mode, suppress
  # only an explicit PQC compliance result after its artifacts were collected.
  # Startup, execution, and artifact-collection failures remain fatal.
  local pod_phase
  pod_phase="$(oc get pod/tls-scanner -n "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")"
  local pod_exit_code
  pod_exit_code="$(oc get pod/tls-scanner -n "${NAMESPACE}" -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null || echo "")"

  if [[ "${pod_phase}" == "Failed" ]]; then
      echo "Scanner pod exited with phase=${pod_phase} code=${pod_exit_code}"
      if [[ -f "${SCANNER_ARTIFACT_DIR}/junit_tls_scan.xml" ]]; then
          echo "Artifacts were collected — scanner found TLS compliance issues."
          if [[ "${pqc_report_only}" == "true" && "${PQC_CHECK:-false}" == "true" && -f "${SCANNER_ARTIFACT_DIR}/output.log" ]] && \
              grep -Fq "PQC COMPLIANCE CHECK: FAILED" "${SCANNER_ARTIFACT_DIR}/output.log"; then
              echo "PQC report-only mode: recording findings without failing this step."
              return 0
          fi
      else
          echo "No artifacts found — scanner may have crashed."
          oc describe pod/tls-scanner -n "${NAMESPACE}"
      fi
      exit "${pod_exit_code:-1}"
  elif [[ "${pod_phase}" != "Succeeded" ]]; then
      local poll_timeout=600
      local poll_interval=10
      echo "Scanner pod in unexpected phase: ${pod_phase} — polling until terminal (up to $((poll_timeout/60))m)"
      local wait_elapsed=0
      while (( wait_elapsed < poll_timeout )); do
          pod_phase="$(oc get pod/tls-scanner -n "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")"
          if [[ "${pod_phase}" == "Succeeded" || "${pod_phase}" == "Failed" ]]; then
              break
          fi
          sleep "${poll_interval}"
          (( wait_elapsed += poll_interval )) || true
      done
      if [[ "${pod_phase}" == "Failed" ]]; then
          pod_exit_code="$(oc get pod/tls-scanner -n "${NAMESPACE}" -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null || echo "")"
          echo "Scanner pod exited with phase=${pod_phase} code=${pod_exit_code}"
          if [[ -f "${SCANNER_ARTIFACT_DIR}/junit_tls_scan.xml" ]]; then
              echo "Artifacts were collected — scanner found TLS compliance issues."
              if [[ "${pqc_report_only}" == "true" && "${PQC_CHECK:-false}" == "true" && -f "${SCANNER_ARTIFACT_DIR}/output.log" ]] && \
                  grep -Fq "PQC COMPLIANCE CHECK: FAILED" "${SCANNER_ARTIFACT_DIR}/output.log"; then
                  echo "PQC report-only mode: recording findings without failing this step."
                  return 0
              fi
          else
              echo "No artifacts found — scanner may have crashed."
              oc describe pod/tls-scanner -n "${NAMESPACE}"
          fi
          exit "${pod_exit_code:-1}"
      elif [[ "${pod_phase}" != "Succeeded" ]]; then
          echo "Scanner did not complete successfully - timeout exceeded (phase: ${pod_phase})"
          oc describe pod/tls-scanner -n "${NAMESPACE}"
          exit 1
      fi
  fi

  echo "=== TLS Scanner Complete ==="
  echo "Artifacts saved to: ${SCANNER_ARTIFACT_DIR}"
  ls -la "${SCANNER_ARTIFACT_DIR}" || true

  # Unregister the trap so it doesn't fire after the function returns (local
  # variables NAMESPACE/OWNS_NAMESPACE would be unbound at that point).
  if [[ "${scanner_pod_mode}" == "true" ]]; then
      cleanup
  fi
  trap - EXIT
}

if [[ "${TLS_SCANNER_RUN_HYPERSHIFT:-false}" == "true" ]]; then
  OVERALL_EXIT_CODE=0

  # First pass: TLS compliance only. Explicitly override PQC_CHECK in subshells.
  for label in management guest; do
    echo "=== TLS scanner: ${label} cluster ==="
    (
      export TLS_SCANNER_CLUSTER_LABEL="${label}"
      export PQC_CHECK="false"
      run_tls_scan
    ) || OVERALL_EXIT_CODE=1
    echo "=== TLS scanner: ${label} cluster complete ==="
  done

  # Second pass: PQC readiness check (only if PQC_CHECK was originally enabled).
  if [[ "${PQC_CHECK:-false}" == "true" ]]; then
    echo "=== TLS scanner: PQC readiness pass ==="
    for label in management guest; do
      echo "=== PQC scanner: ${label} cluster ==="
      (
        export TLS_SCANNER_CLUSTER_LABEL="${label}"
        export PQC_CHECK="true"
        run_tls_scan
      ) || OVERALL_EXIT_CODE=1
      echo "=== PQC scanner: ${label} cluster complete ==="
    done
    echo "=== PQC readiness pass complete ==="
  fi

  echo "=== HyperShift TLS scanner complete (management + guest) ==="
  exit "${OVERALL_EXIT_CODE}"
fi

run_tls_scan
