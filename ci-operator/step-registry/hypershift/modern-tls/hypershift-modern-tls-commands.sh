#!/bin/bash
set -euo pipefail

echo "Configuring Modern TLS Security Profile for HyperShift cluster..."

export KUBECONFIG=${SHARED_DIR}/kubeconfig

if [[ -f "${SHARED_DIR}/cluster-name" ]]; then
  HOSTED_CLUSTER_NAME="$(<"${SHARED_DIR}/cluster-name")"
  # AWS HyperShift defaults to the clusters namespace; IBM Z kubevirt HCP
  # writes the real HostedCluster namespace to SHARED_DIR/cluster-namespace.
  if [[ -f "${SHARED_DIR}/cluster-namespace" ]]; then
    HOSTED_CLUSTER_NAMESPACE="$(<"${SHARED_DIR}/cluster-namespace")"
  else
    HOSTED_CLUSTER_NAMESPACE="clusters"
  fi
else
  HOSTED_CLUSTER_NAME=$(oc get hostedcluster -A -o jsonpath='{.items[0].metadata.name}')
  HOSTED_CLUSTER_NAMESPACE=$(oc get hostedcluster -A -o jsonpath='{.items[0].metadata.namespace}')
fi

if [[ -z "${HOSTED_CLUSTER_NAME}" ]]; then
  echo "Error: Could not find HostedCluster"
  exit 1
fi

HCP_NAMESPACE=$(oc get hostedcontrolplane -A -o jsonpath="{.items[?(@.metadata.name==\"${HOSTED_CLUSTER_NAME}\")].metadata.namespace}" 2>/dev/null || true)
if [[ -z "${HCP_NAMESPACE}" ]]; then
  HCP_NAMESPACE="clusters-${HOSTED_CLUSTER_NAME}"
fi

echo "Found HostedCluster: ${HOSTED_CLUSTER_NAME} in namespace ${HOSTED_CLUSTER_NAMESPACE}"
echo "Hosted control plane namespace: ${HCP_NAMESPACE}"

# IBM Z kubevirt create (hcpvirt-oz) may set spec.pausedUntil=true so CPO does not
# reset the ingress-operator NO_PROXY workaround. That pause also blocks MCS/ignition
# payload updates, so NodePool config never rolls after a TLS Security Profile change.
# Clear it before recording baselines / applying Modern TLS, then restore the
# NO_PROXY + pause workaround before guest stability checks. Other modern-tls
# consumers (no pausedUntil / no test-apps LB) are unaffected.
HOSTEDCLUSTER_CLEARED_PAUSE=false
HCPVIRT_OZ_LB_IP=""
HCPVIRT_OZ_RESTORE_NOPROXY=false

# Lookup test-apps LB. Distinguishes absence vs API failure (do not || true).
# Sets HCPVIRT_OZ_LB_IP on success. Returns:
#   0 = LB IP available
#   1 = service absent or IP empty/pending after retries (genuine no-workaround path)
#   2 = oc/API failure
lookup_test_apps_lb_ip() {
  local attempt err_file out rc
  err_file="$(mktemp)"
  for attempt in $(seq 1 12); do
    out=""
    set +e
    out="$(oc get svc test-apps -n "${HCP_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>"${err_file}")"
    rc=$?
    set -e
    if [[ ${rc} -ne 0 ]]; then
      if grep -qiE 'not found|NotFound' "${err_file}"; then
        rm -f "${err_file}"
        HCPVIRT_OZ_LB_IP=""
        return 1
      fi
      echo "  test-apps LB lookup failed (attempt ${attempt}/12): $(tr '\n' ' ' <"${err_file}")"
      sleep 5
      continue
    fi
    if [[ -n "${out}" && "${out}" != "<pending>" ]]; then
      rm -f "${err_file}"
      HCPVIRT_OZ_LB_IP="${out}"
      return 0
    fi
    echo "  test-apps LB IP not ready yet ('${out:-<empty>}'), retrying... (${attempt}/12)"
    sleep 5
  done
  if [[ -s "${err_file}" ]] && ! grep -qiE 'not found|NotFound' "${err_file}"; then
    echo "Error: failed to look up test-apps LB in ${HCP_NAMESPACE}: $(tr '\n' ' ' <"${err_file}")"
    rm -f "${err_file}"
    return 2
  fi
  rm -f "${err_file}"
  HCPVIRT_OZ_LB_IP=""
  return 1
}

ensure_hostedcluster_unpaused() {
  local paused_until err_file rc
  err_file="$(mktemp)"
  set +e
  paused_until="$(oc get hostedcluster -n "${HOSTED_CLUSTER_NAMESPACE}" "${HOSTED_CLUSTER_NAME}" -o jsonpath='{.spec.pausedUntil}' 2>"${err_file}")"
  rc=$?
  set -e
  if [[ ${rc} -ne 0 ]]; then
    echo "Error: failed to read HostedCluster ${HOSTED_CLUSTER_NAMESPACE}/${HOSTED_CLUSTER_NAME}: $(tr '\n' ' ' <"${err_file}")"
    rm -f "${err_file}"
    exit 1
  fi
  rm -f "${err_file}"

  if [[ -z "${paused_until}" ]]; then
    echo "HostedCluster is not paused (spec.pausedUntil unset)"
    return 0
  fi

  # Capture LB before clearing pause so restore does not depend on a later lookup.
  echo "Capturing test-apps LB IP before clearing pausedUntil..."
  set +e
  lookup_test_apps_lb_ip
  rc=$?
  set -e
  if [[ ${rc} -eq 2 ]]; then
    exit 1
  fi
  if [[ ${rc} -eq 0 ]]; then
    HCPVIRT_OZ_RESTORE_NOPROXY=true
    echo "  Saved test-apps LB IP ${HCPVIRT_OZ_LB_IP} for post-TLS NO_PROXY restore"
  else
    echo "  test-apps LB not present; will not restore NO_PROXY after TLS rollout"
  fi

  echo "HostedCluster spec.pausedUntil='${paused_until}' — removing so TLS/NodePool rollout can proceed"
  oc patch hostedcluster -n "${HOSTED_CLUSTER_NAMESPACE}" "${HOSTED_CLUSTER_NAME}" --type=json \
    -p '[{"op":"remove","path":"/spec/pausedUntil"}]'
  HOSTEDCLUSTER_CLEARED_PAUSE=true

  local deadline=$((SECONDS + 300))
  while (( SECONDS < deadline )); do
    local hcp_active
    hcp_active="$(oc get hostedcontrolplane -n "${HCP_NAMESPACE}" "${HOSTED_CLUSTER_NAME}" \
      -o jsonpath='{.status.conditions[?(@.type=="ReconciliationActive")].status}' 2>/dev/null || true)"
    if [[ "${hcp_active}" == "True" ]]; then
      echo "✓ HostedControlPlane ReconciliationActive=True"
      return 0
    fi
    echo "  Waiting for HostedControlPlane ReconciliationActive=True (current='${hcp_active:-<empty>}')..."
    sleep 10
  done
  echo "Warning: HostedControlPlane ReconciliationActive did not become True within 5m; continuing"
  oc get hostedcontrolplane -n "${HCP_NAMESPACE}" "${HOSTED_CLUSTER_NAME}" \
    -o jsonpath='{range .status.conditions[*]}{.type}={.status} | {.reason} | {.message}{"\n"}{end}' || true
}

# Mirror of hypershift-mce-ibmz-create-hcpvirt-oz ingress canary workaround. Only runs
# when this step cleared pausedUntil and a test-apps LB was captured (or is still available).
restore_hcpvirt_oz_ingress_workaround() {
  if [[ "${HOSTEDCLUSTER_CLEARED_PAUSE}" != "true" ]]; then
    return 0
  fi

  export KUBECONFIG="${SHARED_DIR}/kubeconfig"

  local lb_ip apps_domain noproxy_cur rc
  lb_ip="${HCPVIRT_OZ_LB_IP}"
  if [[ -z "${lb_ip}" || "${lb_ip}" == "<pending>" ]]; then
    if [[ "${HCPVIRT_OZ_RESTORE_NOPROXY}" != "true" ]]; then
      echo "HostedCluster was unpaused for TLS rollout without a prior test-apps LB; skipping NO_PROXY restore"
      return 0
    fi
    echo "Cached test-apps LB IP missing; retrying lookup before NO_PROXY restore..."
    set +e
    lookup_test_apps_lb_ip
    rc=$?
    set -e
    if [[ ${rc} -eq 2 ]]; then
      exit 1
    fi
    lb_ip="${HCPVIRT_OZ_LB_IP}"
    if [[ -z "${lb_ip}" || "${lb_ip}" == "<pending>" ]]; then
      echo "Error: HostedCluster was unpaused and test-apps LB was required for NO_PROXY restore, but LB IP is unavailable"
      exit 1
    fi
  fi

  apps_domain="apps.${HOSTED_CLUSTER_NAME}.phc-cicd.cis.ibm.net"
  echo "Restoring ingress-operator NO_PROXY workaround for ${apps_domain} (LB ${lb_ip})"
  oc set env deploy/ingress-operator -n "${HCP_NAMESPACE}" -c ingress-operator \
    "NO_PROXY=kube-apiserver,${lb_ip},.${apps_domain},phc-cicd.cis.ibm.net,127.0.0.1,localhost"

  echo "Re-pausing HostedCluster so CPO does not reset ingress-operator NO_PROXY"
  oc patch hostedcluster -n "${HOSTED_CLUSTER_NAMESPACE}" "${HOSTED_CLUSTER_NAME}" --type=merge \
    -p '{"spec":{"pausedUntil":"true"}}'

  noproxy_cur="$(oc get deploy ingress-operator -n "${HCP_NAMESPACE}" \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="ingress-operator")].env[?(@.name=="NO_PROXY")].value}')"
  echo "ingress-operator NO_PROXY=${noproxy_cur}"
  if [[ "${noproxy_cur}" != *"${lb_ip}"* ]]; then
    echo "WARNING: NO_PROXY missing ${lb_ip} after pause; re-applying"
    oc set env deploy/ingress-operator -n "${HCP_NAMESPACE}" -c ingress-operator \
      "NO_PROXY=kube-apiserver,${lb_ip},.${apps_domain},phc-cicd.cis.ibm.net,127.0.0.1,localhost"
  fi

  oc rollout status deploy/ingress-operator -n "${HCP_NAMESPACE}" --timeout=120s || true
  echo "✓ Restored hcpvirt-oz ingress NO_PROXY workaround and paused HostedCluster"
}

ensure_hostedcluster_unpaused

NODEPOOL_CONFIG_VERSION_ANNOTATION="hypershift.openshift.io/nodePoolCurrentConfigVersion"
NODEPOOL_CONFIG_ANNOTATION="hypershift.openshift.io/nodePoolCurrentConfig"

nodepool_annotation() {
  local nodepool_name=$1
  local annotation_key=$2
  oc get "nodepool/${nodepool_name}" -n "${HOSTED_CLUSTER_NAMESPACE}" \
    -o go-template="{{index .metadata.annotations \"${annotation_key}\"}}"
}

nodepool_config_version() {
  nodepool_annotation "$1" "${NODEPOOL_CONFIG_VERSION_ANNOTATION}"
}

nodepool_current_config() {
  nodepool_annotation "$1" "${NODEPOOL_CONFIG_ANNOTATION}"
}

nodepool_condition_status() {
  local nodepool_name=$1
  local condition_type=$2
  oc get "nodepool/${nodepool_name}" -n "${HOSTED_CLUSTER_NAMESPACE}" \
    -o jsonpath="{.status.conditions[?(@.type==\"${condition_type}\")].status}" 2>/dev/null || true
}

nodepool_condition_reason() {
  local nodepool_name=$1
  local condition_type=$2
  oc get "nodepool/${nodepool_name}" -n "${HOSTED_CLUSTER_NAMESPACE}" \
    -o jsonpath="{.status.conditions[?(@.type==\"${condition_type}\")].reason}" 2>/dev/null || true
}

mapfile -t NODEPOOLS < <(oc get nodepool -n "${HOSTED_CLUSTER_NAMESPACE}" \
  -o jsonpath="{range .items[?(@.spec.clusterName==\"${HOSTED_CLUSTER_NAME}\")]}{.metadata.name}{\"\\n\"}{end}")
if [[ ${#NODEPOOLS[@]} -eq 0 ]]; then
  mapfile -t NODEPOOLS < <(oc get nodepool -n "${HOSTED_CLUSTER_NAMESPACE}" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
fi

# After clearing pausedUntil, wait for MCS/ignition payload generation to become valid
# before recording NodePool baselines. Otherwise TLS rollout can hang on
# ValidGeneratedPayload=InvalidConfig (machine-config-server configmap out of date).
wait_nodepools_payload_ready() {
  if [[ ${#NODEPOOLS[@]} -eq 0 ]]; then
    return 0
  fi
  echo "Waiting for NodePool ValidGeneratedPayload to become ready..."
  local deadline=$((SECONDS + 600))
  for np in "${NODEPOOLS[@]}"; do
    while (( SECONDS < deadline )); do
      local payload_status payload_reason payload_msg
      payload_status="$(nodepool_condition_status "${np}" "ValidGeneratedPayload")"
      payload_reason="$(nodepool_condition_reason "${np}" "ValidGeneratedPayload")"
      payload_msg="$(oc get "nodepool/${np}" -n "${HOSTED_CLUSTER_NAMESPACE}" \
        -o jsonpath='{.status.conditions[?(@.type=="ValidGeneratedPayload")].message}' 2>/dev/null || true)"
      if [[ "${payload_status}" == "True" ]]; then
        echo "  ✓ NodePool/${np} ValidGeneratedPayload=True"
        break
      fi
      if [[ "${payload_reason}" == "InvalidConfig" ]]; then
        echo "  NodePool/${np} ValidGeneratedPayload still InvalidConfig: ${payload_msg}"
      else
        echo "  NodePool/${np} ValidGeneratedPayload status='${payload_status:-<empty>}' reason='${payload_reason:-<empty>}'"
      fi
      sleep 15
    done
    if [[ "$(nodepool_condition_status "${np}" "ValidGeneratedPayload")" != "True" ]]; then
      echo "Warning: NodePool/${np} ValidGeneratedPayload did not become True within 10m; continuing"
      oc get "nodepool/${np}" -n "${HOSTED_CLUSTER_NAMESPACE}" \
        -o jsonpath='{range .status.conditions[?(@.type=="ValidGeneratedPayload")]}{.type}={.status} | {.reason} | {.message}{"\n"}{end}' || true
    fi
  done
}

if [[ ${#NODEPOOLS[@]} -gt 0 ]]; then
  wait_nodepools_payload_ready
fi

declare -A NODEPOOL_BASELINE_CONFIG_VERSIONS=()
declare -A NODEPOOL_BASELINE_CONFIG_HASHES=()
if [[ ${#NODEPOOLS[@]} -eq 0 ]]; then
  echo "Warning: no NodePools found for HostedCluster ${HOSTED_CLUSTER_NAME}"
else
  echo "Recording NodePool config versions before TLS change..."
  for np in "${NODEPOOLS[@]}"; do
    baseline_version=""
    baseline_config=""
    for _ in $(seq 1 40); do
      baseline_version="$(nodepool_config_version "${np}")"
      baseline_config="$(nodepool_current_config "${np}")"
      if [[ -n "${baseline_version}" ]]; then
        break
      fi
      echo "  NodePool/${np}: waiting for ${NODEPOOL_CONFIG_VERSION_ANNOTATION} to be set..."
      sleep 15
    done
    if [[ -z "${baseline_version}" ]]; then
      echo "Error: could not read ${NODEPOOL_CONFIG_VERSION_ANNOTATION} on NodePool/${np} before TLS change"
      oc get "nodepool/${np}" -n "${HOSTED_CLUSTER_NAMESPACE}" -o yaml || true
      exit 1
    fi
    NODEPOOL_BASELINE_CONFIG_VERSIONS["${np}"]="${baseline_version}"
    NODEPOOL_BASELINE_CONFIG_HASHES["${np}"]="${baseline_config}"
    echo "  NodePool/${np}: ${NODEPOOL_CONFIG_VERSION_ANNOTATION}='${baseline_version}', ${NODEPOOL_CONFIG_ANNOTATION}='${baseline_config}'"
  done
fi

kas_generation="$(oc get deployment -n "${HCP_NAMESPACE}" kube-apiserver -o jsonpath='{.metadata.generation}')"

case "${TLS_13_ENABLE_TLS_ADHERENCE:-}" in
true)
  case "${TLS_13_TLS_ADHERENCE_POLICY}" in
  LegacyAdheringComponentsOnly|StrictAllComponents) ;;
  *)
    echo "Invalid TLS_13_TLS_ADHERENCE_POLICY='${TLS_13_TLS_ADHERENCE_POLICY}' (expected LegacyAdheringComponentsOnly or StrictAllComponents)"
    exit 1
    ;;
  esac
  ;;
false|"")
  ;;
*)
  echo "Invalid TLS_13_ENABLE_TLS_ADHERENCE='${TLS_13_ENABLE_TLS_ADHERENCE}' (expected literal \"true\" or \"false\")"
  exit 1
  ;;
esac

echo "Applying Modern TLS Security Profile to HostedCluster..."
if [[ "${TLS_13_ENABLE_TLS_ADHERENCE:-}" == "true" ]]; then
  oc patch hostedcluster -n "${HOSTED_CLUSTER_NAMESPACE}" "${HOSTED_CLUSTER_NAME}" --type=merge -p "{
    \"spec\": {
      \"configuration\": {
        \"apiServer\": {
          \"tlsAdherence\": \"${TLS_13_TLS_ADHERENCE_POLICY}\",
          \"tlsSecurityProfile\": {
            \"type\": \"Modern\",
            \"modern\": {}
          }
        }
      }
    }
  }"
else
  oc patch hostedcluster -n "${HOSTED_CLUSTER_NAMESPACE}" "${HOSTED_CLUSTER_NAME}" --type=merge -p '{
    "spec": {
      "configuration": {
        "apiServer": {
          "tlsSecurityProfile": {
            "type": "Modern",
            "modern": {}
          }
        }
      }
    }
  }'
fi

hc_tls_profile=$(oc get hostedcluster -n "${HOSTED_CLUSTER_NAMESPACE}" "${HOSTED_CLUSTER_NAME}" -o jsonpath='{.spec.configuration.apiServer.tlsSecurityProfile.type}')
if [[ "${hc_tls_profile}" != "Modern" ]]; then
  echo "Error: HostedCluster TLS Security Profile is '${hc_tls_profile}', expected 'Modern'"
  exit 1
fi
echo "✓ HostedCluster spec.configuration.apiServer.tlsSecurityProfile.type is Modern"

if [[ "${TLS_13_ENABLE_TLS_ADHERENCE:-}" == "true" ]]; then
  hc_tls_adherence=$(oc get hostedcluster -n "${HOSTED_CLUSTER_NAMESPACE}" "${HOSTED_CLUSTER_NAME}" -o jsonpath='{.spec.configuration.apiServer.tlsAdherence}')
  if [[ "${hc_tls_adherence}" != "${TLS_13_TLS_ADHERENCE_POLICY}" ]]; then
    echo "Error: HostedCluster tlsAdherence is '${hc_tls_adherence}', expected '${TLS_13_TLS_ADHERENCE_POLICY}'"
    exit 1
  fi
  echo "✓ HostedCluster spec.configuration.apiServer.tlsAdherence is ${hc_tls_adherence}"
fi

echo "Waiting for kube-apiserver to reconcile the TLS profile..."
rollout_deadline=$((SECONDS + 300))
while (( SECONDS < rollout_deadline )); do
  current_generation="$(oc get deployment -n "${HCP_NAMESPACE}" kube-apiserver -o jsonpath='{.metadata.generation}')"
  if (( current_generation > kas_generation )); then
    echo "kube-apiserver generation changed (${kas_generation} -> ${current_generation}), waiting for rollout..."
    oc rollout status deployment -n "${HCP_NAMESPACE}" kube-apiserver --timeout=15m
    break
  fi
  sleep 15
done
if (( SECONDS >= rollout_deadline )); then
  echo "kube-apiserver generation unchanged after 5m; continuing with TLS verification"
fi

echo "Waiting for all control plane deployments to finish rolling out..."
HCP_DEPLOYMENTS=$(oc get deployments -n "${HCP_NAMESPACE}" -o jsonpath='{.items[*].metadata.name}')
for dep in ${HCP_DEPLOYMENTS}; do
  echo "  Waiting for deployment/${dep}..."
  oc rollout status deployment/"${dep}" -n "${HCP_NAMESPACE}" --timeout=15m || {
    echo "  Warning: deployment/${dep} rollout did not complete within timeout"
  }
done
echo "All control plane deployments rolled out."

wait_nodepool_rollout() {
  if [[ ${#NODEPOOLS[@]} -eq 0 ]]; then
    return 0
  fi

  echo "Waiting for NodePool config rollout after HostedCluster TLS configuration change..."
  local timeout_seconds
  timeout_seconds="${NODEPOOL_ROLLOUT_TIMEOUT_SECONDS:-3600}"
  local deadline=$((SECONDS + timeout_seconds))

  for np in "${NODEPOOLS[@]}"; do
    local baseline_version="${NODEPOOL_BASELINE_CONFIG_VERSIONS[${np}]}"
    local baseline_config="${NODEPOOL_BASELINE_CONFIG_HASHES[${np}]}"
    local rollout_complete=false
    local saw_updating_config=false

    echo "  Waiting for NodePool/${np} config rollout (version baseline='${baseline_version}', config baseline='${baseline_config}')..."
    while (( SECONDS < deadline )); do
      local current_version current_config updating_config all_healthy
      current_version="$(nodepool_config_version "${np}")"
      current_config="$(nodepool_current_config "${np}")"
      updating_config="$(nodepool_condition_status "${np}" "UpdatingConfig")"
      all_healthy="$(nodepool_condition_status "${np}" "AllNodesHealthy")"

      if [[ "${updating_config}" == "True" ]]; then
        saw_updating_config=true
      fi

      if [[ -n "${current_version}" && "${current_version}" != "${baseline_version}" ]]; then
        echo "  ✓ NodePool/${np} config version rolled out: '${baseline_version}' -> '${current_version}'"
        rollout_complete=true
        break
      fi
      if [[ -n "${baseline_config}" && -n "${current_config}" && "${current_config}" != "${baseline_config}" ]]; then
        echo "  ✓ NodePool/${np} config hash rolled out: '${baseline_config}' -> '${current_config}'"
        rollout_complete=true
        break
      fi
      if [[ "${saw_updating_config}" == "true" && "${updating_config}" == "False" && "${all_healthy}" == "True" ]]; then
        echo "  ✓ NodePool/${np} finished UpdatingConfig with AllNodesHealthy=True (version='${current_version}')"
        rollout_complete=true
        break
      fi
      sleep 15
    done

    if [[ "${rollout_complete}" != "true" ]]; then
      local current_version current_config updating_config all_healthy
      current_version="$(nodepool_config_version "${np}")"
      current_config="$(nodepool_current_config "${np}")"
      updating_config="$(nodepool_condition_status "${np}" "UpdatingConfig")"
      all_healthy="$(nodepool_condition_status "${np}" "AllNodesHealthy")"
      if [[ "${updating_config}" == "False" && "${all_healthy}" == "True" && "${current_version}" == "${baseline_version}" ]]; then
        echo "  Warning: NodePool/${np} ${NODEPOOL_CONFIG_VERSION_ANNOTATION} remained '${current_version}' but NodePool is healthy; continuing"
      else
        echo "Error: timed out waiting for NodePool/${np} config rollout (version='${current_version:-<empty>}', UpdatingConfig='${updating_config}', AllNodesHealthy='${all_healthy}')"
        oc get "nodepool/${np}" -n "${HOSTED_CLUSTER_NAMESPACE}" -o yaml || true
        return 1
      fi
    fi

    echo "  Waiting for NodePool/${np} AllNodesHealthy=True..."
    oc wait "nodepool/${np}" -n "${HOSTED_CLUSTER_NAMESPACE}" \
      --for=condition=AllNodesHealthy=True --timeout="${NODEPOOL_ROLLOUT_TIMEOUT}"
  done
  echo "✓ NodePool config rollout complete"
}

wait_nodepool_rollout

# After TLS/NodePool reconciliation, restore the hcpvirt-oz pause + NO_PROXY
# workaround before guest stability checks (ingress canary). No-op for other jobs.
restore_hcpvirt_oz_ingress_workaround

verify_modern_tls_endpoint() {
  local api_server api_host api_port

  api_server="$(oc whoami --show-server)"
  api_host="${api_server#https://}"
  api_host="${api_host%:*}"
  api_port="${api_server##*:}"

  echo "Verifying Modern TLS profile on API server endpoint ${api_host}:${api_port}..."
  if ! echo | openssl s_client -connect "${api_host}:${api_port}" -tls1_3 -servername "${api_host}" 2>/dev/null | grep -qE 'Protocol.*TLSv1\.3'; then
    echo "Error: API server does not negotiate TLS 1.3"
    return 1
  fi
  if echo | openssl s_client -connect "${api_host}:${api_port}" -tls1_2 -servername "${api_host}" 2>/dev/null | grep -qE 'Protocol.*TLSv1\.2'; then
    echo "Error: API server still negotiates TLS 1.2 (expected Modern profile)"
    return 1
  fi
  echo "✓ API server endpoint enforces Modern TLS (TLS 1.3 only)"
}

wait_guest_machine_config_pools() {
  echo "Checking guest cluster MachineConfigPools..."
  local mcp_names
  if ! mcp_names="$(oc get mcp -o name 2>&1)"; then
    if [[ "${mcp_names}" == *"(NotFound)"* ]]; then
      echo "MachineConfigPool API is not available on guest cluster; skipping MCP wait"
      return 0
    fi
    echo "Error: failed to list MachineConfigPools: ${mcp_names}" >&2
    return 1
  fi

  if [[ -z "${mcp_names//[$'\t\r\n ']/}" ]]; then
    echo "No MachineConfigPools on guest cluster; skipping MCP wait (node rollout validated via NodePool)"
    return 0
  fi

  echo "Waiting for all MachineConfigPools to finish updating on guest cluster..."
  local deadline=$((SECONDS + MCP_ROLLOUT_TIMEOUT_SECONDS))
  while (( SECONDS < deadline )); do
    if oc wait mcp --all --for=condition=UPDATED=True --timeout=30s && \
       oc wait mcp --all --for=condition=UPDATING=False --timeout=30s && \
       oc wait mcp --all --for=condition=DEGRADED=False --timeout=30s; then
      echo "✓ All MachineConfigPools are updated"
      return 0
    fi
    echo "MachineConfigPools still updating..."
    sleep 15
  done
  echo "Error: timed out waiting for MachineConfigPools"
  oc get mcp -o wide || true
  return 1
}

wait_guest_tuned_daemonset() {
  echo "Waiting for tuned DaemonSet on all guest nodes..."
  local tuned_lookup
  if ! tuned_lookup="$(oc -n openshift-cluster-node-tuning get ds/tuned -o name 2>&1)"; then
    if [[ "${tuned_lookup}" == *"(NotFound)"* ]]; then
      echo "Warning: tuned DaemonSet not found in openshift-cluster-node-tuning; skipping tuned readiness check"
      return 0
    fi
    echo "Error: failed to look up tuned DaemonSet: ${tuned_lookup}" >&2
    return 1
  fi

  oc wait --for=condition=Available ds/tuned -n openshift-cluster-node-tuning --timeout="${TUNED_ROLLOUT_TIMEOUT}"

  local desired ready
  desired=$(oc get ds/tuned -n openshift-cluster-node-tuning -o jsonpath='{.status.desiredNumberScheduled}')
  ready=$(oc get ds/tuned -n openshift-cluster-node-tuning -o jsonpath='{.status.numberReady}')
  if [[ -z "${desired}" || "${desired}" -eq 0 ]]; then
    echo "Warning: tuned DaemonSet has no scheduled pods"
    return 0
  fi
  if [[ "${ready}" -lt "${desired}" ]]; then
    echo "Error: tuned DaemonSet has ${ready}/${desired} ready pods"
    oc get pods -n openshift-cluster-node-tuning -o wide || true
    return 1
  fi
  echo "✓ tuned DaemonSet ready on ${ready}/${desired} nodes"
}

export KUBECONFIG=${SHARED_DIR}/nested_kubeconfig

echo "Waiting for guest cluster APIServer to reflect Modern TLS profile..."
guest_tls_verified=false
for i in {1..40}; do
  tls_profile=$(oc get apiserver/cluster -o jsonpath='{.spec.tlsSecurityProfile.type}' 2>/dev/null || echo "")
  if [[ "$tls_profile" == "Modern" ]]; then
    echo "✓ Guest cluster APIServer tlsSecurityProfile.type is Modern"
    guest_tls_verified=true
    break
  fi
  if verify_modern_tls_endpoint; then
    echo "Guest cluster APIServer tlsSecurityProfile.type is '${tls_profile}' (HyperShift may not mirror this field)"
    guest_tls_verified=true
    break
  fi
  echo "Waiting for Modern TLS profile to propagate (attempt $i/40)..."
  sleep 15
done

if [[ "${guest_tls_verified}" != "true" ]]; then
  tls_profile=$(oc get apiserver/cluster -o jsonpath='{.spec.tlsSecurityProfile.type}' 2>/dev/null || echo "NotFound")
  echo "Guest cluster APIServer tlsSecurityProfile.type is '${tls_profile}'"
  verify_modern_tls_endpoint
fi

if oc adm wait-for-stable-cluster --help >/dev/null 2>&1; then
  echo "Waiting for guest cluster to become stable..."
  oc adm wait-for-stable-cluster --minimum-stable-period=2m --timeout="${GUEST_STABLE_CLUSTER_TIMEOUT}"
else
  echo "Warning: oc adm wait-for-stable-cluster is not available; skipping cluster stability wait"
fi

wait_guest_machine_config_pools
wait_guest_tuned_daemonset

if [[ "${TLS_13_ENABLE_TLS_ADHERENCE:-}" == "true" ]]; then
  guest_tls_adherence=$(oc get apiserver/cluster -o jsonpath='{.spec.tlsAdherence}' 2>/dev/null || echo "")
  if [[ -n "${guest_tls_adherence}" && "${guest_tls_adherence}" != "${TLS_13_TLS_ADHERENCE_POLICY}" ]]; then
    echo "Error: guest APIServer tlsAdherence is '${guest_tls_adherence}', expected '${TLS_13_TLS_ADHERENCE_POLICY}'"
    exit 1
  fi
  if [[ "${guest_tls_adherence}" == "${TLS_13_TLS_ADHERENCE_POLICY}" ]]; then
    echo "✓ Guest cluster APIServer tlsAdherence is ${guest_tls_adherence}"
  else
    echo "Guest cluster APIServer tlsAdherence is not mirrored yet (HyperShift may only enforce via node rollout)"
  fi
fi

echo "✓ Modern TLS Security Profile successfully applied and node rollout complete"
