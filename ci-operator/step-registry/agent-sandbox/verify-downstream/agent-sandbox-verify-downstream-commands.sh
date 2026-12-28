#!/usr/bin/env bash
#
# Verify the downstream-only OpenShift configuration of the agent-sandbox
# operator after it has been installed via OLM.
#
# Checks the secure metrics endpoints, OpenShift service-ca serving
# certificates, ServiceMonitor, hardened NetworkPolicies, sandbox-router TLS
# proxy, TLS-profile RBAC and adherence, and the downstream CSV annotations.
#
# Environment Variables:
#   AGENT_SANDBOX_VERIFY_DOWNSTREAM        - "true" to verify, "false" to skip
#   AGENT_SANDBOX_NAMESPACE                - operator namespace (default: agent-sandbox-system)
#   AGENT_SANDBOX_CONTROLLER_DEPLOYMENT    - controller Deployment name (default: agent-sandbox-controller)
#   AGENT_SANDBOX_ROUTER_DEPLOYMENT        - router Deployment name (default: sandbox-router)
#   AGENT_SANDBOX_VERIFY_ROUTER            - verify router TLS/metrics (default: true)
#   AGENT_SANDBOX_REQUIRE_DOWNSTREAM_METRICS - require downstream metric families (default: false)
#   AGENT_SANDBOX_VERIFY_TLS_MIN_VERSION   - assert TLS profile minimum (default: true)
#   AGENT_SANDBOX_VERIFY_TIMEOUT           - seconds to wait for serving certs (default: 300)

set -euo pipefail

export SHARED_DIR=${SHARED_DIR:-/tmp}
export KUBECONFIG=${KUBECONFIG:-${SHARED_DIR}/kubeconfig}

AGENT_SANDBOX_VERIFY_DOWNSTREAM=${AGENT_SANDBOX_VERIFY_DOWNSTREAM:-true}
AGENT_SANDBOX_NAMESPACE=${AGENT_SANDBOX_NAMESPACE:-agent-sandbox-system}
CONTROLLER_DEPLOYMENT=${AGENT_SANDBOX_CONTROLLER_DEPLOYMENT:-agent-sandbox-controller}
ROUTER_DEPLOYMENT=${AGENT_SANDBOX_ROUTER_DEPLOYMENT:-sandbox-router}
VERIFY_ROUTER=${AGENT_SANDBOX_VERIFY_ROUTER:-true}
REQUIRE_DOWNSTREAM_METRICS=${AGENT_SANDBOX_REQUIRE_DOWNSTREAM_METRICS:-false}
VERIFY_TLS_MIN_VERSION=${AGENT_SANDBOX_VERIFY_TLS_MIN_VERSION:-true}
VERIFY_TIMEOUT=${AGENT_SANDBOX_VERIFY_TIMEOUT:-300}

CONTROLLER_SERVICE="agent-sandbox-controller"
CONTROLLER_HOST="${CONTROLLER_SERVICE}.${AGENT_SANDBOX_NAMESPACE}.svc"
METRICS_SECRET="agent-sandbox-metrics-tls"
SERVING_CA_CONFIGMAP="agent-sandbox-serving-ca"
ROUTER_SERVICE="sandbox-router-svc"
ROUTER_HOST="${ROUTER_SERVICE}.${AGENT_SANDBOX_NAMESPACE}.svc"
ROUTER_TLS_SECRET="sandbox-router-tls"

WORK_DIR=$(mktemp -d)
PF_PID=""
FAILURES=0

if [[ "${AGENT_SANDBOX_VERIFY_DOWNSTREAM}" != "true" ]]; then
  echo ">>> Skipping downstream verification (AGENT_SANDBOX_VERIFY_DOWNSTREAM=${AGENT_SANDBOX_VERIFY_DOWNSTREAM})"
  exit 0
fi

if test -s "${SHARED_DIR}/proxy-conf.sh"; then
  # shellcheck disable=SC1091
  source "${SHARED_DIR}/proxy-conf.sh"
fi

function cleanup() {
  local exitcode=$?
  set +e
  stop_port_forward
  rm -rf "${WORK_DIR}"
  if [[ ${exitcode} -ne 0 ]]; then
    echo ">>> Diagnostics"
    oc get deployment -n "${AGENT_SANDBOX_NAMESPACE}" -o wide 2>/dev/null || true
    oc get pods -n "${AGENT_SANDBOX_NAMESPACE}" -o wide 2>/dev/null || true
    oc get svc -n "${AGENT_SANDBOX_NAMESPACE}" 2>/dev/null || true
    oc get networkpolicy -n "${AGENT_SANDBOX_NAMESPACE}" 2>/dev/null || true
    oc get servicemonitor -n "${AGENT_SANDBOX_NAMESPACE}" 2>/dev/null || true
    oc get csv -n "${AGENT_SANDBOX_NAMESPACE}" 2>/dev/null || true
  fi
}
trap 'cleanup' EXIT

function ok() {
  echo ">>> OK: $*"
}

function fail() {
  echo ">>> FAIL: $*" >&2
  FAILURES=$((FAILURES + 1))
}

function warn() {
  echo ">>> WARN: $*"
}

# check_contains DESCRIPTION HAYSTACK NEEDLE
function check_contains() {
  local description="$1" haystack="$2" needle="$3"
  # A here-string avoids the SIGPIPE that `printf | grep -q` can produce when
  # grep exits on an early match; under pipefail that would report a present
  # value as missing.
  if grep -qF -- "${needle}" <<<"${haystack}"; then
    ok "${description}"
  else
    fail "${description} (missing: ${needle})"
  fi
}

# check_not_contains DESCRIPTION HAYSTACK NEEDLE
function check_not_contains() {
  local description="$1" haystack="$2" needle="$3"
  if grep -qF -- "${needle}" <<<"${haystack}"; then
    fail "${description} (unexpected: ${needle})"
  else
    ok "${description}"
  fi
}

# jq_check DESCRIPTION JSON FILTER
function jq_check() {
  local description="$1" json="$2" filter="$3"
  if printf '%s' "${json}" | jq -e "${filter}" >/dev/null; then
    ok "${description}"
  else
    fail "${description}"
  fi
}

# wait_until DESCRIPTION TIMEOUT_SECONDS INTERVAL_SECONDS FUNCTION [ARGS...]
function wait_until() {
  local description="$1" timeout_seconds="$2" interval_seconds="$3" condition_function="$4"
  local deadline=$((SECONDS + timeout_seconds))
  while (( SECONDS < deadline )); do
    if "${condition_function}" "${@:5}"; then
      ok "${description}"
      return 0
    fi
    sleep "${interval_seconds}"
  done
  fail "${description} (timeout after ${timeout_seconds}s)"
  return 1
}

function deployment_available() {
  oc wait deployment/"${CONTROLLER_DEPLOYMENT}" -n "${AGENT_SANDBOX_NAMESPACE}" \
    --for=condition=Available --timeout=5s >/dev/null 2>&1
}

function router_deployment_available() {
  oc wait deployment/"${ROUTER_DEPLOYMENT}" -n "${AGENT_SANDBOX_NAMESPACE}" \
    --for=condition=Available --timeout=5s >/dev/null 2>&1
}

function secret_populated() {
  local secret="$1"
  oc get secret "${secret}" -n "${AGENT_SANDBOX_NAMESPACE}" -o json 2>/dev/null \
    | jq -e '.data["tls.crt"] != null and (.data["tls.crt"] | length > 0)' >/dev/null 2>&1
}

function serving_ca_populated() {
  oc get configmap "${SERVING_CA_CONFIGMAP}" -n "${AGENT_SANDBOX_NAMESPACE}" -o json 2>/dev/null \
    | jq -e '.data["service-ca.crt"] != null and (.data["service-ca.crt"] | length > 0)' >/dev/null 2>&1
}

function start_port_forward() {
  local target="$1" local_port="$2" remote_port="$3"
  stop_port_forward
  oc port-forward -n "${AGENT_SANDBOX_NAMESPACE}" "${target}" "${local_port}:${remote_port}" \
    --address 127.0.0.1 >"${WORK_DIR}/port-forward.log" 2>&1 &
  PF_PID=$!
}

function stop_port_forward() {
  if [[ -n "${PF_PID}" ]]; then
    kill "${PF_PID}" >/dev/null 2>&1 || true
    wait "${PF_PID}" >/dev/null 2>&1 || true
    PF_PID=""
  fi
}

# fetch_https HOST PORT PATH CA_FILE OUTPUT_FILE
function fetch_https() {
  local host="$1" port="$2" path="$3" ca_file="$4" output_file="$5"
  curl --silent --show-error --fail --max-time 15 --noproxy '*' \
    --cacert "${ca_file}" \
    --resolve "${host}:${port}:127.0.0.1" \
    "https://${host}:${port}${path}" >"${output_file}"
}

# wait_for_https DESCRIPTION TIMEOUT HOST PORT PATH CA_FILE OUTPUT_FILE
function wait_for_https() {
  local description="$1" timeout_seconds="$2" host="$3" port="$4" path="$5" ca_file="$6" output_file="$7"
  local deadline=$((SECONDS + timeout_seconds))
  while (( SECONDS < deadline )); do
    if fetch_https "${host}" "${port}" "${path}" "${ca_file}" "${output_file}" 2>/dev/null; then
      ok "${description}"
      return 0
    fi
    sleep 3
  done
  fail "${description} (timeout after ${timeout_seconds}s)"
  return 1
}

# tls_probe HOST PORT PATH CA_FILE MIN_VERSION MAX_VERSION
# Returns:
#   0 - the request completed with TLS negotiated in [MIN, MAX]
#   1 - the server rejected the offered TLS version (protocol alert)
#   2 - the client could not attempt that TLS version (crypto policy/curl)
#   3 - any other failure (certificate, HTTP, transport)
function tls_probe() {
  local host="$1" port="$2" path="$3" ca_file="$4" min_version="$5" max_version="$6"
  local error_output status
  # curl selects the minimum TLS version with --tlsv<version>, not --tls-min.
  error_output=$(curl --silent --show-error --fail --max-time 15 --noproxy '*' \
    --cacert "${ca_file}" \
    --resolve "${host}:${port}:127.0.0.1" \
    "--tlsv${min_version}" \
    --tls-max "${max_version}" \
    "https://${host}:${port}${path}" 2>&1 >/dev/null) || status=$?
  status=${status:-0}

  if [[ ${status} -eq 0 ]]; then
    return 0
  fi
  # Only a server-side protocol alert proves the endpoint rejected the version.
  if grep -qiE 'alert protocol version|alert handshake failure|alert insufficient security|tlsv1 alert|sslv3 alert' <<<"${error_output}"; then
    return 1
  fi
  # A client that cannot offer the version (system crypto policy, curl build)
  # produces a local error, not a server alert.
  if [[ ${status} -eq 4 ]] \
    || grep -qiE 'no protocols available|no ciphers available|SSL_ERROR_NO_CYPHER_OVERLAP|option --tls|not supported' <<<"${error_output}"; then
    return 2
  fi
  return 3
}

# assert_tls_profile DESCRIPTION HOST PORT PATH CA_FILE ACCEPT_VERSION REJECT_VERSION
# Verifies, with a positive control from the same client, that the endpoint
# accepts ACCEPT_VERSION and rejects REJECT_VERSION with a protocol alert.
function assert_tls_profile() {
  local description="$1" host="$2" port="$3" path="$4" ca_file="$5"
  local accept_version="$6" reject_version="$7" status=0

  tls_probe "${host}" "${port}" "${path}" "${ca_file}" "${accept_version}" "${accept_version}" || status=$?
  case ${status} in
  0)
    ok "${description}: TLS ${accept_version} accepted"
    ;;
  2)
    warn "${description}: client cannot negotiate TLS ${accept_version}; skipping TLS profile check"
    return 0
    ;;
  *)
    fail "${description}: TLS ${accept_version} positive control failed (certificate, HTTP, or transport error)"
    return 0
    ;;
  esac

  status=0
  tls_probe "${host}" "${port}" "${path}" "${ca_file}" "${reject_version}" "${reject_version}" || status=$?
  case ${status} in
  1)
    ok "${description}: TLS ${reject_version} rejected"
    ;;
  2)
    warn "${description}: client cannot attempt TLS ${reject_version}; skipping rejection check"
    ;;
  *)
    fail "${description}: TLS ${reject_version} was not rejected by the server"
    ;;
  esac
}

echo ">>> Verifying downstream agent-sandbox configuration in namespace ${AGENT_SANDBOX_NAMESPACE}"

#========================================
# Wait for the deployments to be ready
#========================================
wait_until "controller Deployment Available" "${VERIFY_TIMEOUT}" 10 deployment_available || true
if [[ "${VERIFY_ROUTER}" == "true" ]]; then
  wait_until "sandbox-router Deployment Available" "${VERIFY_TIMEOUT}" 10 router_deployment_available || true
fi

#========================================
# Controller: secure metrics over OpenShift serving certs
#========================================
CONTROLLER_JSON=$(oc get deployment "${CONTROLLER_DEPLOYMENT}" -n "${AGENT_SANDBOX_NAMESPACE}" -o json)
CONTROLLER_ARGS=$(printf '%s' "${CONTROLLER_JSON}" | jq -r '.spec.template.spec.containers[].args[]?')
CONTROLLER_PORTS=$(printf '%s' "${CONTROLLER_JSON}" | jq -r '.spec.template.spec.containers[].ports[]? | "\(.name):\(.containerPort)"')
CONTROLLER_MOUNTS=$(printf '%s' "${CONTROLLER_JSON}" | jq -r '.spec.template.spec.containers[].volumeMounts[]? | "\(.name):\(.mountPath)"')
CONTROLLER_VOLUMES=$(printf '%s' "${CONTROLLER_JSON}" | jq -r '.spec.template.spec.volumes[]?.name')

check_contains "controller enables --metrics-secure-serving" "${CONTROLLER_ARGS}" "--metrics-secure-serving"
check_contains "controller serves metrics on :8443" "${CONTROLLER_ARGS}" "--metrics-bind-address=:8443"
check_contains "controller reads metrics certs from /etc/metrics-certs" "${CONTROLLER_ARGS}" "--metrics-cert-dir=/etc/metrics-certs"
check_contains "controller exposes metrics containerPort 8443" "${CONTROLLER_PORTS}" "metrics:8443"
check_contains "controller mounts metrics certs" "${CONTROLLER_MOUNTS}" "metrics-certs:/etc/metrics-certs"
check_contains "controller has metrics-certs volume" "${CONTROLLER_VOLUMES}" "metrics-certs"
check_not_contains "controller does not serve plaintext metrics on 8080" "${CONTROLLER_PORTS}" "metrics:8080"

if printf '%s' "${CONTROLLER_JSON}" | jq -e --arg secret "${METRICS_SECRET}" \
  'any(.spec.template.spec.volumes[]?; .name == "metrics-certs" and .secret.secretName == $secret)' >/dev/null; then
  ok "controller metrics-certs volume uses Secret ${METRICS_SECRET}"
else
  fail "controller metrics-certs volume does not use Secret ${METRICS_SECRET}"
fi

CONTROLLER_LOGS=$(oc logs deployment/"${CONTROLLER_DEPLOYMENT}" -n "${AGENT_SANDBOX_NAMESPACE}" \
  --tail=2000 2>/dev/null || true)
check_contains "controller applied the cluster OpenShift TLS profile" "${CONTROLLER_LOGS}" \
  "OpenShift cluster TLS profile applied to metrics server"

CONTROLLER_SVC_JSON=$(oc get service "${CONTROLLER_SERVICE}" -n "${AGENT_SANDBOX_NAMESPACE}" -o json)
if printf '%s' "${CONTROLLER_SVC_JSON}" \
  | jq -e --arg secret "${METRICS_SECRET}" \
    '.metadata.annotations["service.beta.openshift.io/serving-cert-secret-name"] == $secret' >/dev/null; then
  ok "controller Service requests ${METRICS_SECRET} serving cert"
else
  fail "controller Service serving-cert annotation missing or wrong"
fi
CONTROLLER_SVC_PORTS=$(printf '%s' "${CONTROLLER_SVC_JSON}" | jq -r '.spec.ports[]? | "\(.name):\(.port):\(.targetPort)"')
check_contains "controller Service exposes metrics on 8443" "${CONTROLLER_SVC_PORTS}" "metrics:8443:metrics"

wait_until "service-ca populated Secret ${METRICS_SECRET}" "${VERIFY_TIMEOUT}" 10 \
  secret_populated "${METRICS_SECRET}" || true
wait_until "service-ca populated ConfigMap ${SERVING_CA_CONFIGMAP}" "${VERIFY_TIMEOUT}" 10 \
  serving_ca_populated || true

SERVING_CA_FILE="${WORK_DIR}/service-ca.crt"
oc get configmap "${SERVING_CA_CONFIGMAP}" -n "${AGENT_SANDBOX_NAMESPACE}" \
  -o jsonpath='{.data.service-ca\.crt}' >"${SERVING_CA_FILE}" 2>/dev/null || true
if [[ ! -s "${SERVING_CA_FILE}" ]]; then
  fail "cannot read ${SERVING_CA_CONFIGMAP} service-ca.crt"
fi

#========================================
# Konflux image mirror sets
#========================================
# check_mirror_pairs KIND FIELD JSON
function check_mirror_pairs() {
  local kind="$1" field="$2" json="$3"
  local pair src dst
  for pair in \
    "registry.redhat.io/agent-sandbox/agent-sandbox-rhel9-operator|quay.io/redhat-user-workloads/ose-osc-tenant/agent-sandbox-operator" \
    "registry.redhat.io/agent-sandbox/agent-sandbox-operator-bundle|quay.io/redhat-user-workloads/ose-osc-tenant/agent-sandbox-bundle" \
    "registry.redhat.io/agent-sandbox/agent-sandbox-router|quay.io/redhat-user-workloads/ose-osc-tenant/agent-sandbox-router"; do
    src="${pair%%|*}"
    dst="${pair##*|}"
    if printf '%s' "${json}" | jq -e --arg field "${field}" --arg src "${src}" --arg dst "${dst}" '
      (.spec[$field] | map(select(.source == $src))) as $entries
      | ($entries | length) == 1
        and ($entries[0].mirrors | index($dst)) != null
        and $entries[0].mirrorSourcePolicy == "NeverContactSource"
    ' >/dev/null; then
      ok "${kind} redirects ${src} to ${dst} with NeverContactSource"
    else
      fail "${kind} does not redirect ${src} to ${dst} with NeverContactSource"
    fi
  done
}

for kind in imagetagmirrorset imagedigestmirrorset; do
  if [[ "${kind}" == "imagetagmirrorset" ]]; then
    mirror_field="imageTagMirrors"
  else
    mirror_field="imageDigestMirrors"
  fi
  MIRROR_SET_JSON=$(oc get "${kind}" agent-sandbox-registry -o json 2>/dev/null || true)
  if [[ -z "${MIRROR_SET_JSON}" ]]; then
    fail "${kind} agent-sandbox-registry not found"
    continue
  fi
  ok "${kind} agent-sandbox-registry exists"
  check_mirror_pairs "${kind}" "${mirror_field}" "${MIRROR_SET_JSON}"
done

#========================================
# ServiceMonitor scrapes HTTPS with the service-ca bundle
#========================================
SERVICEMONITOR_JSON=$(oc get servicemonitor controller-manager-metrics-monitor \
  -n "${AGENT_SANDBOX_NAMESPACE}" -o json 2>/dev/null || true)
if [[ -z "${SERVICEMONITOR_JSON}" ]]; then
  fail "ServiceMonitor controller-manager-metrics-monitor not found"
else
  if printf '%s' "${SERVICEMONITOR_JSON}" | jq -e '.spec.endpoints[0].scheme == "https"' >/dev/null; then
    ok "ServiceMonitor scrapes over HTTPS"
  else
    fail "ServiceMonitor does not use https scheme"
  fi
  if printf '%s' "${SERVICEMONITOR_JSON}" | jq -e --arg serverName "${CONTROLLER_HOST}" \
    '.spec.endpoints[0].tlsConfig.serverName == $serverName' >/dev/null; then
    ok "ServiceMonitor verifies ${CONTROLLER_HOST}"
  else
    fail "ServiceMonitor tlsConfig.serverName mismatch"
  fi
  if printf '%s' "${SERVICEMONITOR_JSON}" | jq -e --arg cm "${SERVING_CA_CONFIGMAP}" \
    '.spec.endpoints[0].tlsConfig.ca.configMap.name == $cm and .spec.endpoints[0].tlsConfig.ca.configMap.key == "service-ca.crt"' >/dev/null; then
    ok "ServiceMonitor trusts the service-ca bundle"
  else
    fail "ServiceMonitor does not reference ${SERVING_CA_CONFIGMAP}/service-ca.crt"
  fi
  if printf '%s' "${SERVICEMONITOR_JSON}" | jq -e \
    '.spec.endpoints[0].tlsConfig.insecureSkipVerify != true' >/dev/null; then
    ok "ServiceMonitor verifies the serving certificate"
  else
    fail "ServiceMonitor sets insecureSkipVerify, disabling certificate validation"
  fi
fi

#========================================
# Hardened NetworkPolicies
#========================================
CONTROLLER_NETPOL=$(oc get networkpolicy agent-sandbox-controller \
  -n "${AGENT_SANDBOX_NAMESPACE}" -o json 2>/dev/null || true)
if [[ -z "${CONTROLLER_NETPOL}" ]]; then
  fail "controller NetworkPolicy not found"
else
  jq_check "controller NetworkPolicy selects the controller pods" "${CONTROLLER_NETPOL}" \
    '.spec.podSelector.matchLabels == {"app":"agent-sandbox-controller"}'
  jq_check "controller NetworkPolicy allows DNS to openshift-dns on 5353" "${CONTROLLER_NETPOL}" \
    'any(.spec.egress[]?; (any(.ports[]?; .port == 5353))
      and any(."to"[]?; .namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "openshift-dns"))'
  jq_check "controller NetworkPolicy DNS rules are restricted to openshift-dns" "${CONTROLLER_NETPOL}" \
    '[ .spec.egress[]?
       | select(any(.ports[]?; (.port == 53 or .port == 5353)))
       | ((."to" // [])
          | (length == 1
             and (.[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "openshift-dns")))
     ] | all'
  jq_check "controller NetworkPolicy has no unrestricted egress rule" "${CONTROLLER_NETPOL}" \
    '[ .spec.egress[]?
       | select((((.ports // []) | length) == 0) and (((."to" // []) | length) == 0))
     ] | length == 0'
  jq_check "controller NetworkPolicy allows metrics ingress on 8443" "${CONTROLLER_NETPOL}" \
    'any(.spec.ingress[]?; any(.ports[]?; .port == 8443))'
  jq_check "controller NetworkPolicy does not allow plaintext 8080 ingress" "${CONTROLLER_NETPOL}" \
    '[ .spec.ingress[]?
       | select((((.ports // []) | length) == 0) or any(.ports[]?; .port == 8080))
     ] | length == 0'
fi

if [[ "${VERIFY_ROUTER}" == "true" ]]; then
  ROUTER_NETPOL=$(oc get networkpolicy sandbox-router \
    -n "${AGENT_SANDBOX_NAMESPACE}" -o json 2>/dev/null || true)
  if [[ -z "${ROUTER_NETPOL}" ]]; then
    fail "sandbox-router NetworkPolicy not found"
  else
    jq_check "router NetworkPolicy selects the router pods" "${ROUTER_NETPOL}" \
      '.spec.podSelector.matchLabels == {"app.kubernetes.io/component":"sandbox-router","app.kubernetes.io/name":"sandbox-router"}'
    jq_check "router NetworkPolicy allows DNS from openshift-dns" "${ROUTER_NETPOL}" \
      'any(.spec.egress[]?; (any(.ports[]?; .port == 5353))
        and any(."to"[]?; (."namespaceSelector".matchExpressions // []) | any(.[]; .values | index("openshift-dns") != null)))'
    jq_check "router NetworkPolicy DNS rules are restricted to kube-system/openshift-dns" "${ROUTER_NETPOL}" \
      '[ .spec.egress[]?
         | select(any(.ports[]?; (.port == 53 or .port == 5353)))
         | ((."to" // [])
            | (length == 1
               and ((.[0].namespaceSelector.matchExpressions // [])
                    | any(.[]; .key == "kubernetes.io/metadata.name"
                              and (.values | index("openshift-dns") != null)))))
       ] | all'
    jq_check "router NetworkPolicy has no unrestricted egress rule" "${ROUTER_NETPOL}" \
      '[ .spec.egress[]?
         | select((((.ports // []) | length) == 0) and (((."to" // []) | length) == 0))
       ] | length == 0'
    jq_check "router NetworkPolicy allows scraping on 9090 from monitoring namespaces" "${ROUTER_NETPOL}" \
      '([ .spec.ingress[]?
          | select((((.ports // []) | length) == 0) or any(.ports[]?; .port == 9090))
          | (((."from" // []) | length) > 0
             and all(."from"[]; (.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "monitoring"
                                or .namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "openshift-monitoring")))
        ]) as $checks
       | (($checks | length) > 0) and ($checks | all)'
    jq_check "router NetworkPolicy does not allow unrestricted scraping on 9090" "${ROUTER_NETPOL}" \
      '[ .spec.ingress[]?
         | select((((( .ports // []) | length) == 0) or any(.ports[]?; .port == 9090))
                  and (((."from" // []) | length) == 0))
       ] | length == 0'
    jq_check "router NetworkPolicy allows the TLS proxy on 8443" "${ROUTER_NETPOL}" \
      'any(.spec.ingress[]?; any(.ports[]?; .port == 8443))'
    jq_check "router NetworkPolicy does not allow plaintext 8080 ingress" "${ROUTER_NETPOL}" \
      '[ .spec.ingress[]?
         | select((((.ports // []) | length) == 0) or any(.ports[]?; .port == 8080))
       ] | length == 0'
  fi
fi

#========================================
# RBAC required by the TLS profile watcher
#========================================
for sa in agent-sandbox-controller sandbox-router; do
  if [[ "${sa}" == "sandbox-router" && "${VERIFY_ROUTER}" != "true" ]]; then
    continue
  fi
  if oc auth can-i get apiservers.config.openshift.io \
    --as "system:serviceaccount:${AGENT_SANDBOX_NAMESPACE}:${sa}" 2>/dev/null | grep -qx 'yes'; then
    ok "service account ${sa} can read config.openshift.io/apiservers"
  else
    fail "service account ${sa} cannot read config.openshift.io/apiservers"
  fi
done

#========================================
# CSV advertises the downstream OpenShift features
#========================================
CSV_JSON=$(oc get csv -n "${AGENT_SANDBOX_NAMESPACE}" -o json 2>/dev/null || true)
if [[ -z "${CSV_JSON}" ]]; then
  fail "no ClusterServiceVersion found"
else
  if printf '%s' "${CSV_JSON}" | jq -e \
    'any(.items[]; .metadata.annotations["features.operators.openshift.io/tls-profiles"] == "true")' >/dev/null; then
    ok "CSV advertises TLS profile support"
  else
    fail "CSV does not advertise features.operators.openshift.io/tls-profiles=true"
  fi
  if printf '%s' "${CSV_JSON}" | jq -e \
    'any(.items[]; (.metadata.annotations["operators.openshift.io/valid-subscription"] // "") | length > 0)' >/dev/null; then
    ok "CSV advertises a valid OpenShift subscription"
  else
    fail "CSV is missing operators.openshift.io/valid-subscription"
  fi
fi

#========================================
# Controller secure metrics endpoint
#========================================
CONTROLLER_METRICS_FILE="${WORK_DIR}/controller-metrics.txt"
start_port_forward "svc/${CONTROLLER_SERVICE}" 18443 8443
wait_for_https "controller secure metrics reachable over HTTPS" 90 \
  "${CONTROLLER_HOST}" 18443 /metrics "${SERVING_CA_FILE}" "${CONTROLLER_METRICS_FILE}" || true
stop_port_forward

CONTROLLER_METRICS=$(cat "${CONTROLLER_METRICS_FILE}" 2>/dev/null || true)
if [[ -z "${CONTROLLER_METRICS}" ]]; then
  if [[ "${REQUIRE_DOWNSTREAM_METRICS}" == "true" ]]; then
    fail "controller metrics endpoint returned no data; required downstream metrics cannot be verified"
  else
    warn "controller metrics endpoint returned no data"
  fi
elif grep -qE '^# (HELP|TYPE) agent_sandbox_' <<<"${CONTROLLER_METRICS}"; then
  ok "controller exposes agent_sandbox metrics"
else
  warn "controller metrics endpoint exposes no agent_sandbox metrics yet"
fi

for metric in agent_sandbox_stage_latency_ms \
  agent_sandbox_child_reconcile_errors_total \
  agent_sandbox_template_reconcile_errors_total; do
  if [[ -n "${CONTROLLER_METRICS}" ]] && grep -qE "^# TYPE ${metric} " <<<"${CONTROLLER_METRICS}"; then
    ok "downstream metric ${metric} exposed"
  elif [[ "${REQUIRE_DOWNSTREAM_METRICS}" == "true" ]]; then
    fail "downstream metric ${metric} not exposed"
  else
    warn "downstream metric ${metric} not exposed (set AGENT_SANDBOX_REQUIRE_DOWNSTREAM_METRICS=true to enforce)"
  fi
done

#========================================
# TLS profile minimum version
#========================================
# Read the profile once so a failed lookup is distinguishable from a
# successful lookup that leaves tlsSecurityProfile unset (the default).
TLS_PROFILE_JSON_OK=false
TLS_PROFILE_TYPE=""
TLS_PROFILE_MIN=""
if TLS_PROFILE_JSON=$(oc get apiserver cluster -o json 2>/dev/null) \
  && [[ -n "${TLS_PROFILE_JSON}" ]]; then
  TLS_PROFILE_JSON_OK=true
  TLS_PROFILE_TYPE=$(jq -r '.spec.tlsSecurityProfile.type // ""' <<<"${TLS_PROFILE_JSON}")
  TLS_PROFILE_MIN=$(jq -r '.spec.tlsSecurityProfile.custom.minTLSVersion // ""' <<<"${TLS_PROFILE_JSON}")
fi

TLS_ACCEPT_VERSION=""
TLS_REJECT_VERSION=""
VERIFY_TLS_VERSIONS=false

if [[ "${VERIFY_TLS_MIN_VERSION}" != "true" ]]; then
  echo ">>> Skipping TLS minimum version checks (AGENT_SANDBOX_VERIFY_TLS_MIN_VERSION != true)"
elif [[ "${TLS_PROFILE_JSON_OK}" != "true" ]]; then
  fail "cannot read the cluster APIServer TLS security profile (apiserver.config.openshift.io/cluster); skipping TLS version checks"
elif [[ "${TLS_PROFILE_TYPE}" == "Old" || "${TLS_PROFILE_MIN}" == "VersionTLS10" || "${TLS_PROFILE_MIN}" == "VersionTLS11" ]]; then
  echo ">>> Skipping TLS version checks: cluster profile ${TLS_PROFILE_TYPE:-${TLS_PROFILE_MIN}} allows legacy TLS"
else
  if [[ "${TLS_PROFILE_TYPE}" == "Modern" || "${TLS_PROFILE_MIN}" == "VersionTLS13" ]]; then
    TLS_ACCEPT_VERSION="1.3"
    TLS_REJECT_VERSION="1.2"
  else
    TLS_ACCEPT_VERSION="1.2"
    TLS_REJECT_VERSION="1.1"
  fi

  # curl selects the minimum TLS version with --tlsv<version> and the maximum
  # with --tls-max.
  CURL_HELP=$(curl --help all 2>/dev/null || true)
  if ! grep -q -- '--tls-max' <<<"${CURL_HELP}" \
    || ! grep -q -- "--tlsv${TLS_ACCEPT_VERSION}" <<<"${CURL_HELP}"; then
    warn "curl does not support --tlsv${TLS_ACCEPT_VERSION}/--tls-max; skipping TLS minimum version check"
  else
    VERIFY_TLS_VERSIONS=true
    start_port_forward "svc/${CONTROLLER_SERVICE}" 18443 8443
    # Give the port-forward a moment to bind before probing.
    wait_for_https "controller secure metrics reachable over HTTPS (TLS probe)" 60 \
      "${CONTROLLER_HOST}" 18443 /metrics "${SERVING_CA_FILE}" /dev/null || true
    assert_tls_profile "controller metrics" "${CONTROLLER_HOST}" 18443 /metrics \
      "${SERVING_CA_FILE}" "${TLS_ACCEPT_VERSION}" "${TLS_REJECT_VERSION}"
    stop_port_forward
  fi
fi

#========================================
# sandbox-router TLS proxy and secure metrics
#========================================
if [[ "${VERIFY_ROUTER}" == "true" ]]; then
  ROUTER_JSON=$(oc get deployment "${ROUTER_DEPLOYMENT}" -n "${AGENT_SANDBOX_NAMESPACE}" -o json)
  ROUTER_ARGS=$(printf '%s' "${ROUTER_JSON}" | jq -r '.spec.template.spec.containers[].args[]?')
  ROUTER_PORTS=$(printf '%s' "${ROUTER_JSON}" | jq -r '.spec.template.spec.containers[].ports[]? | "\(.name):\(.containerPort)"')
  ROUTER_MOUNTS=$(printf '%s' "${ROUTER_JSON}" | jq -r '.spec.template.spec.containers[].volumeMounts[]? | "\(.name):\(.mountPath)"')
  ROUTER_VOLUMES=$(printf '%s' "${ROUTER_JSON}" | jq -r '.spec.template.spec.volumes[]?.name')

  check_contains "router serves the TLS proxy on :8443" "${ROUTER_ARGS}" "--https-bind-address=:8443"
  check_contains "router uses the serving certificate" "${ROUTER_ARGS}" "--tls-cert-file=/etc/tls/tls.crt"
  check_contains "router uses the serving private key" "${ROUTER_ARGS}" "--tls-key-file=/etc/tls/tls.key"
  check_contains "router enables --metrics-secure-serving" "${ROUTER_ARGS}" "--metrics-secure-serving"
  check_contains "router reads an optional config file" "${ROUTER_ARGS}" "--config=/etc/sandbox-router/config.yaml"
  check_contains "router exposes proxy-tls containerPort 8443" "${ROUTER_PORTS}" "proxy-tls:8443"
  check_contains "router mounts the serving certs" "${ROUTER_MOUNTS}" "tls-certs:/etc/tls"
  check_contains "router has tls-certs volume" "${ROUTER_VOLUMES}" "tls-certs"
  check_contains "router has optional config volume" "${ROUTER_VOLUMES}" "router-config"

  if printf '%s' "${ROUTER_JSON}" | jq -e --arg secret "${ROUTER_TLS_SECRET}" \
    'any(.spec.template.spec.volumes[]?; .name == "tls-certs" and .secret.secretName == $secret)' >/dev/null; then
    ok "router tls-certs volume uses Secret ${ROUTER_TLS_SECRET}"
  else
    fail "router tls-certs volume does not use Secret ${ROUTER_TLS_SECRET}"
  fi
  if printf '%s' "${ROUTER_JSON}" | jq -e \
    'any(.spec.template.spec.volumes[]?; .name == "router-config" and .configMap.name == "sandbox-router-config" and .configMap.optional == true)' >/dev/null; then
    ok "router-config volume is an optional sandbox-router-config ConfigMap"
  else
    fail "router-config volume is not an optional sandbox-router-config ConfigMap"
  fi

  ROUTER_LOGS=$(oc logs deployment/"${ROUTER_DEPLOYMENT}" -n "${AGENT_SANDBOX_NAMESPACE}" \
    --tail=2000 2>/dev/null || true)
  check_contains "router applied the cluster OpenShift TLS profile" "${ROUTER_LOGS}" \
    "applied OpenShift cluster TLS profile"
  # The config ConfigMap is mounted with optional: true; the router must start
  # whether it is present or absent and log which settings the file changed.
  if grep -qE 'config file (not found; continuing without it|loaded)' <<<"${ROUTER_LOGS}"; then
    ok "router honors the optional config file"
  else
    fail "router did not report the optional config file state"
  fi

  ROUTER_SVC_JSON=$(oc get service "${ROUTER_SERVICE}" -n "${AGENT_SANDBOX_NAMESPACE}" -o json)
  if printf '%s' "${ROUTER_SVC_JSON}" \
    | jq -e --arg secret "${ROUTER_TLS_SECRET}" \
      '.metadata.annotations["service.beta.openshift.io/serving-cert-secret-name"] == $secret' >/dev/null; then
    ok "router Service requests ${ROUTER_TLS_SECRET} serving cert"
  else
    fail "router Service serving-cert annotation missing or wrong"
  fi
  ROUTER_SVC_PORTS=$(printf '%s' "${ROUTER_SVC_JSON}" | jq -r '.spec.ports[]? | "\(.name):\(.port):\(.targetPort)"')
  check_contains "router Service exposes proxy-tls on 8443" "${ROUTER_SVC_PORTS}" "proxy-tls:8443:proxy-tls"

  wait_until "service-ca populated Secret ${ROUTER_TLS_SECRET}" "${VERIFY_TIMEOUT}" 10 \
    secret_populated "${ROUTER_TLS_SECRET}" || true

  start_port_forward "svc/${ROUTER_SERVICE}" 18444 8443
  wait_for_https "router TLS proxy reachable over HTTPS" 90 \
    "${ROUTER_HOST}" 18444 /healthz "${SERVING_CA_FILE}" /dev/null || true

  if [[ "${VERIFY_TLS_VERSIONS}" == "true" ]]; then
    assert_tls_profile "router TLS proxy" "${ROUTER_HOST}" 18444 /healthz \
      "${SERVING_CA_FILE}" "${TLS_ACCEPT_VERSION}" "${TLS_REJECT_VERSION}"
  fi
  stop_port_forward

  ROUTER_METRICS_FILE="${WORK_DIR}/router-metrics.txt"
  start_port_forward "deployment/${ROUTER_DEPLOYMENT}" 19090 9090
  wait_for_https "router secure metrics reachable over HTTPS" 90 \
    "${ROUTER_HOST}" 19090 /metrics "${SERVING_CA_FILE}" "${ROUTER_METRICS_FILE}" || true
  if [[ "${VERIFY_TLS_VERSIONS}" == "true" ]]; then
    assert_tls_profile "router metrics" "${ROUTER_HOST}" 19090 /metrics \
      "${SERVING_CA_FILE}" "${TLS_ACCEPT_VERSION}" "${TLS_REJECT_VERSION}"
  fi
  stop_port_forward

  ROUTER_METRICS=$(cat "${ROUTER_METRICS_FILE}" 2>/dev/null || true)
  if [[ -n "${ROUTER_METRICS}" ]] && grep -qE '^# (HELP|TYPE) ' <<<"${ROUTER_METRICS}"; then
    ok "router secure metrics endpoint returns Prometheus metrics"
  else
    fail "router secure metrics endpoint did not return Prometheus metrics"
  fi
fi

#========================================
# Summary
#========================================
echo ">>> Downstream verification complete"
if [[ ${FAILURES} -ne 0 ]]; then
  echo ">>> ${FAILURES} downstream verification check(s) failed" >&2
  exit 1
fi
echo ">>> All downstream verification checks passed"
