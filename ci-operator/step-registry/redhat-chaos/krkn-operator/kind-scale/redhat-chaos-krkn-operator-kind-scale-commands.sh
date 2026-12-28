#!/usr/bin/env bash
set -o errexit
set -o nounset
set -o pipefail
umask 077

readonly WORK_DIR=/tmp/krkn-kind-scale
readonly BURNER_DIR=/tmp/kube-burner-ocp
readonly OPERATOR_DIR=/tmp/krkn-operator
readonly REMOTE_DIR=/home/ec2-user/krkn-kind-scale
readonly TARGET_NAMESPACE="${TARGET_NAMESPACE:-krkn-operator-system}"
readonly KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-krkn-scale}"
readonly BURNER_REPOSITORY="${KUBE_BURNER_OCP_REPOSITORY:-https://github.com/kube-burner/kube-burner-ocp.git}"
readonly BURNER_REF="${KUBE_BURNER_OCP_REF:-main}"
readonly OPERATOR_REPOSITORY="${KRKN_API_TEST_REPOSITORY:-${KRKN_OPERATOR_REPOSITORY:-https://github.com/krkn-chaos/krkn-operator.git}}"
readonly OPERATOR_CHART_REPOSITORY="${KRKN_OPERATOR_CHART_REPOSITORY:-krkn-chaos/charts/krkn-operator}"
readonly K6_VERSION="${K6_VERSION:-0.56.0}"
readonly PROMETHEUS_STACK_VERSION="${PROMETHEUS_STACK_VERSION:-94.6.0}"
readonly ARTIFACTS="${ARTIFACT_DIR}/kind-scale"
readonly KEY="${SHARED_DIR}/private.pem"
readonly IP_FILE="${SHARED_DIR}/public_ip"
RESOURCE_SUFFIX="$(date +%s)-$$"
readonly RESOURCE_SUFFIX
readonly METRICS_RBAC_NAME="krkn-kind-scale-metrics-reader-${RESOURCE_SUFFIX}"
readonly PROMETHEUS_TOKEN_SECRET="krkn-kind-scale-prometheus-token-${RESOURCE_SUFFIX}"

command -v curl >/dev/null
command -v jq >/dev/null
if [[ ! "${OPERATOR_CHART_REPOSITORY}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$ ]]; then
  echo "Invalid Krkn Operator chart repository: ${OPERATOR_CHART_REPOSITORY}" >&2
  exit 1
fi

resolve_latest_operator_version() {
  local page=1 response page_candidates candidates="" latest pattern
  case "${KRKN_OPERATOR_INCLUDE_PRERELEASE:-true}" in
    true)
      pattern='^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$'
      ;;
    false)
      pattern='^[0-9]+\.[0-9]+\.[0-9]+$'
      ;;
    *)
      echo "KRKN_OPERATOR_INCLUDE_PRERELEASE must be true or false" >&2
      return 1
      ;;
  esac

  while :; do
    response=""
    for attempt in 1 2 3; do
      if response="$(curl --fail --location --silent --show-error --retry 1 \
        --max-time 30 \
        "https://quay.io/api/v1/repository/${OPERATOR_CHART_REPOSITORY}/tag/?onlyActiveTags=true&limit=100&page=${page}")"; then
        break
      fi
      echo "WARN: failed to query the Krkn Operator chart tags (page ${page}, attempt ${attempt})" >&2
      response=""
      sleep $((attempt * 3))
    done
    if [[ -z "${response}" ]]; then
      echo "ERROR: unable to resolve Krkn Operator chart version from Quay" >&2
      return 1
    fi

    page_candidates="$(printf '%s' "${response}" | jq -r --arg pattern "${pattern}" '
      .tags[]?
      | select(.name | test($pattern))
      | [(.start_ts // 0), .name]
      | @tsv')"
    if [[ -n "${page_candidates}" ]]; then
      candidates+="${page_candidates}"$'\n'
    fi

    if [[ "$(printf '%s' "${response}" | jq -r '.has_additional // false')" != "true" ]]; then
      break
    fi
    page=$((page + 1))
    if (( page > 100 )); then
      echo "ERROR: no Krkn Operator chart version found within 100 Quay pages" >&2
      return 1
    fi
  done

  latest="$(printf '%s' "${candidates}" | awk -F '\t' 'NF >= 2' | sort -t $'\t' -k1,1n -k2,2V | tail -n 1 | cut -f2-)"
  if [[ -z "${latest}" ]]; then
    echo "ERROR: no matching Krkn Operator chart version was found in Quay" >&2
    return 1
  fi
  printf '%s\n' "${latest}"
}

if [[ -n "${KRKN_OPERATOR_VERSION:-}" ]]; then
  operator_version="${KRKN_OPERATOR_VERSION#v}"
else
  operator_version="$(resolve_latest_operator_version)"
fi
if [[ ! "${operator_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
  echo "Invalid Krkn Operator chart version: ${operator_version}" >&2
  exit 1
fi
readonly OPERATOR_VERSION="${operator_version}"
readonly OPERATOR_REF="${KRKN_API_TEST_REF:-${KRKN_OPERATOR_REF:-main}}"

echo "Testing Krkn Operator chart ${OPERATOR_VERSION} from oci://quay.io/${OPERATOR_CHART_REPOSITORY}"
echo "Using Krkn API test ref ${OPERATOR_REF}"

test -f "${KEY}"
test -s "${IP_FILE}"
chmod 400 "${KEY}"

REMOTE_IP="$(<"${IP_FILE}")"
readonly REMOTE_IP
REMOTE_HOST="ec2-user@${REMOTE_IP}"
readonly REMOTE_HOST
readonly SSH_OPTIONS=(-o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -i "${KEY}")

rm -rf "${WORK_DIR}" "${BURNER_DIR}" "${OPERATOR_DIR}"
mkdir -p "${WORK_DIR}" "${ARTIFACTS}"

remote() {
  ssh "${SSH_OPTIONS[@]}" "${REMOTE_HOST}" "$@"
}

copy_to_remote() {
  scp "${SSH_OPTIONS[@]}" "$1" "${REMOTE_HOST}:$2"
}

remote_arch=$(remote uname -m)
case "${remote_arch}" in
  x86_64) remote_arch=amd64 ;;
  aarch64) remote_arch=arm64 ;;
  *) echo "Unsupported KinD VM architecture: ${remote_arch}" >&2; exit 1 ;;
esac

git clone --depth 1 --no-checkout "${BURNER_REPOSITORY}" "${BURNER_DIR}"
git -C "${BURNER_DIR}" fetch --depth 1 origin "${BURNER_REF}"
git -C "${BURNER_DIR}" checkout --detach FETCH_HEAD
GOOS=linux GOARCH="${remote_arch}" make -C "${BURNER_DIR}" ARCH="${remote_arch}" build
readonly BURNER_BINARY="${BURNER_DIR}/bin/${remote_arch}/kube-burner-ocp"
test -x "${BURNER_BINARY}"

git clone --depth 1 --no-checkout "${OPERATOR_REPOSITORY}" "${OPERATOR_DIR}"
git -C "${OPERATOR_DIR}" fetch --depth 1 origin "${OPERATOR_REF}"
git -C "${OPERATOR_DIR}" checkout --detach FETCH_HEAD
readonly K6_SCRIPT="${OPERATOR_DIR}/test/scale/api/api-load-test-minimal.js"
test -f "${K6_SCRIPT}"

default_operator_value() {
  local variable="$1"
  sed -n "s/^${variable}=.*:-\\([^}]*\\)}\"$/\\1/p" "${OPERATOR_DIR}/scripts/test-api.sh"
}

readonly ADMIN_USER_ID="${ADMIN_USER_ID:-$(default_operator_value ADMIN_EMAIL)}"
readonly ADMIN_PASSWORD="${ADMIN_PASSWORD:-$(default_operator_value ADMIN_PASSWORD)}"
readonly K6_ARCHIVE="k6-v${K6_VERSION}-linux-${remote_arch}.tar.gz"
readonly K6_DOWNLOAD_DIR="${WORK_DIR}/k6"
mkdir -p "${K6_DOWNLOAD_DIR}/unpacked"
curl --fail --location --retry 3 \
  "https://github.com/grafana/k6/releases/download/v${K6_VERSION}/${K6_ARCHIVE}" \
  --output "${K6_DOWNLOAD_DIR}/${K6_ARCHIVE}"
curl --fail --location --retry 3 \
  "https://github.com/grafana/k6/releases/download/v${K6_VERSION}/k6-v${K6_VERSION}-checksums.txt" \
  --output "${K6_DOWNLOAD_DIR}/checksums.txt"
checksum=$(awk -v archive="${K6_ARCHIVE}" '$2 == archive {print $1; exit}' "${K6_DOWNLOAD_DIR}/checksums.txt")
test -n "${checksum}"
printf '%s  %s\n' "${checksum}" "${K6_DOWNLOAD_DIR}/${K6_ARCHIVE}" | sha256sum --check --status
tar --extract --gzip --file "${K6_DOWNLOAD_DIR}/${K6_ARCHIVE}" \
  --directory "${K6_DOWNLOAD_DIR}/unpacked" --strip-components=1
readonly K6_BINARY="${K6_DOWNLOAD_DIR}/unpacked/k6"
test -x "${K6_BINARY}"

remote "mkdir -p '${REMOTE_DIR}/artifacts' '${REMOTE_DIR}/bin'"
copy_to_remote "${BURNER_BINARY}" "${REMOTE_DIR}/bin/kube-burner-ocp"
copy_to_remote "${K6_BINARY}" "${REMOTE_DIR}/bin/k6"
copy_to_remote "${K6_SCRIPT}" "${REMOTE_DIR}/api-load-test-minimal.js"

{
  printf 'TARGET_NAMESPACE=%q\n' "${TARGET_NAMESPACE}"
  printf 'KIND_CLUSTER_NAME=%q\n' "${KIND_CLUSTER_NAME}"
  printf 'KRKN_OPERATOR_VERSION=%q\n' "${OPERATOR_VERSION}"
  printf 'KRKN_OPERATOR_CHART_REPOSITORY=%q\n' "${OPERATOR_CHART_REPOSITORY}"
  printf 'KRKN_CRD_SCALE_ITERATIONS=%q\n' "${KRKN_CRD_SCALE_ITERATIONS:-100}"
  printf 'KRKN_CRD_SCALE_CATEGORY_REPLICAS=%q\n' "${KRKN_CRD_SCALE_CATEGORY_REPLICAS:-5}"
  printf 'KRKN_CRD_SCALE_USER_REPLICAS=%q\n' "${KRKN_CRD_SCALE_USER_REPLICAS:-6}"
  printf 'KRKN_CRD_SCALE_USER_GROUP_REPLICAS=%q\n' "${KRKN_CRD_SCALE_USER_GROUP_REPLICAS:-8}"
  printf 'KRKN_CRD_SCALE_PROVIDER_CONFIG_REPLICAS=%q\n' "${KRKN_CRD_SCALE_PROVIDER_CONFIG_REPLICAS:-3}"
  printf 'KRKN_CRD_SCALE_CHURN_CYCLES=%q\n' "${KRKN_CRD_SCALE_CHURN_CYCLES:-0}"
  printf 'KRKN_CRD_SCALE_CHURN_DURATION=%q\n' "${KRKN_CRD_SCALE_CHURN_DURATION:-0}"
  printf 'KRKN_CRD_SCALE_CHURN_DELAY=%q\n' "${KRKN_CRD_SCALE_CHURN_DELAY:-2m}"
  printf 'KRKN_CRD_SCALE_CHURN_PERCENT=%q\n' "${KRKN_CRD_SCALE_CHURN_PERCENT:-10}"
  printf 'KRKN_CRD_SCALE_CHURN_MODE=%q\n' "${KRKN_CRD_SCALE_CHURN_MODE:-objects}"
  printf 'KRKN_CRD_SCALE_ALERTING=%q\n' "${KRKN_CRD_SCALE_ALERTING:-true}"
  printf 'KRKN_CRD_SCALE_WAIT_FOR_CONVERGENCE=%q\n' "${KRKN_CRD_SCALE_WAIT_FOR_CONVERGENCE:-false}"
  printf 'KRKN_API_RUN_WEBSOCKET=%q\n' "${KRKN_API_RUN_WEBSOCKET:-false}"
  printf 'KRKN_API_TEST_REF=%q\n' "${OPERATOR_REF}"
  printf 'KRKN_API_CRUD_VUS=%q\n' "${KRKN_API_CRUD_VUS:-5}"
  printf 'KRKN_API_CRUD_DURATION=%q\n' "${KRKN_API_CRUD_DURATION:-2m}"
  printf 'KRKN_API_TEST_PREFIX=%q\n' "${KRKN_API_TEST_PREFIX:-prow-kind-api-scale}"
  printf 'PROMETHEUS_STACK_VERSION=%q\n' "${PROMETHEUS_STACK_VERSION}"
  printf 'METRICS_RBAC_NAME=%q\n' "${METRICS_RBAC_NAME}"
  printf 'PROMETHEUS_TOKEN_SECRET=%q\n' "${PROMETHEUS_TOKEN_SECRET}"
  printf 'ADMIN_USER_ID=%q\n' "${ADMIN_USER_ID}"
  printf 'ADMIN_PASSWORD=%q\n' "${ADMIN_PASSWORD}"
} > "${WORK_DIR}/remote-env"
chmod 600 "${WORK_DIR}/remote-env"
copy_to_remote "${WORK_DIR}/remote-env" "${REMOTE_DIR}/remote-env"
remote "chmod 600 '${REMOTE_DIR}/remote-env'"

{
  printf 'chart_repository=%s\n' "oci://quay.io/${OPERATOR_CHART_REPOSITORY}"
  printf 'chart_version=%s\n' "${OPERATOR_VERSION}"
  printf 'api_test_ref=%s\n' "${OPERATOR_REF}"
} > "${ARTIFACTS}/operator-resolution.txt"

cat > "${WORK_DIR}/remote-run.sh" <<'REMOTE_SCRIPT'
#!/usr/bin/env bash
set -o errexit
set -o nounset
set -o pipefail

readonly REMOTE_DIR=/home/ec2-user/krkn-kind-scale
readonly ARTIFACTS="${REMOTE_DIR}/artifacts"
readonly WORK_DIR="${REMOTE_DIR}/work"
source "${REMOTE_DIR}/remote-env"

OPERATOR_SERVICE_MONITOR=""

mkdir -p "${WORK_DIR}" "${ARTIFACTS}"

cleanup() {
  if [[ -n "${PORT_FORWARD_PID:-}" ]]; then
    kill "${PORT_FORWARD_PID}" 2>/dev/null || true
    wait "${PORT_FORWARD_PID}" 2>/dev/null || true
  fi
  if [[ -n "${PROMETHEUS_PORT_FORWARD_PID:-}" ]]; then
    curl --fail --silent http://127.0.0.1:19090/api/v1/targets \
      > "${ARTIFACTS}/prometheus-targets.json" 2>/dev/null || true
    kill "${PROMETHEUS_PORT_FORWARD_PID}" 2>/dev/null || true
    wait "${PROMETHEUS_PORT_FORWARD_PID}" 2>/dev/null || true
  fi
  kubectl get pods -n "${TARGET_NAMESPACE}" -o wide > "${ARTIFACTS}/pods.txt" 2>&1 || true
  kubectl get events -n "${TARGET_NAMESPACE}" --sort-by=.lastTimestamp > "${ARTIFACTS}/events.txt" 2>&1 || true
  kubectl logs deployment/krkn-operator-operator -n "${TARGET_NAMESPACE}" --all-containers --tail=500 > "${ARTIFACTS}/operator.log" 2>&1 || true
  find "${WORK_DIR}" -maxdepth 1 -type d -name 'collected-metrics-*' \
    -exec cp -R {} "${ARTIFACTS}/" \; 2>/dev/null || true
  kubectl delete secret "${PROMETHEUS_TOKEN_SECRET}" -n "${TARGET_NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete clusterrolebinding "${METRICS_RBAC_NAME}" --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete clusterrole "${METRICS_RBAC_NAME}" --ignore-not-found >/dev/null 2>&1 || true
  if [[ -n "${OPERATOR_SERVICE_MONITOR}" ]]; then
    kubectl patch servicemonitor "${OPERATOR_SERVICE_MONITOR}" -n "${TARGET_NAMESPACE}" \
      --type json \
      -p='[{"op":"remove","path":"/spec/endpoints/0/authorization"}]' \
      >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

command -v kind
command -v kubectl
command -v curl

if ! command -v helm >/dev/null 2>&1; then
  helm_version=v3.17.3
  helm_arch=amd64
  [[ "$(uname -m)" == "aarch64" ]] && helm_arch=arm64
  helm_archive="/tmp/helm-${helm_version}-linux-${helm_arch}.tar.gz"
  curl --fail --location --retry 3 "https://get.helm.sh/helm-${helm_version}-linux-${helm_arch}.tar.gz" --output "${helm_archive}"
  curl --fail --location --retry 3 "https://get.helm.sh/helm-${helm_version}-linux-${helm_arch}.tar.gz.sha256sum" --output "${helm_archive}.sha256sum"
  printf '%s  %s\n' "$(awk '{print $1}' "${helm_archive}.sha256sum")" "${helm_archive}" | sha256sum --check --status
  tar --extract --gzip --file "${helm_archive}" --directory /tmp
  install -m 0755 "/tmp/linux-${helm_arch}/helm" "${REMOTE_DIR}/bin/helm"
  export PATH="${REMOTE_DIR}/bin:${PATH}"
fi

if ! kind get clusters | grep -Fxq "${KIND_CLUSTER_NAME}"; then
  kind create cluster --name "${KIND_CLUSTER_NAME}" --wait 5m
fi
kind export kubeconfig --name "${KIND_CLUSTER_NAME}"
kubectl cluster-info

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm repo update
helm upgrade --install kind-prometheus \
  prometheus-community/kube-prometheus-stack \
  --version "${PROMETHEUS_STACK_VERSION}" \
  --namespace monitoring \
  --create-namespace \
  --wait \
  --timeout 10m \
  --set grafana.enabled=false \
  --set alertmanager.enabled=false \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  > "${ARTIFACTS}/prometheus-install.log" 2>&1

PROMETHEUS_SERVICE="$(kubectl get svc -n monitoring \
  -l 'app=kube-prometheus-stack-prometheus,app.kubernetes.io/instance=kind-prometheus' \
  -o jsonpath='{.items[0].metadata.name}')"
test -n "${PROMETHEUS_SERVICE}"
kubectl port-forward --address 127.0.0.1 \
  -n monitoring "svc/${PROMETHEUS_SERVICE}" 19090:9090 \
  > "${ARTIFACTS}/prometheus-port-forward.log" 2>&1 &
PROMETHEUS_PORT_FORWARD_PID=$!
for _ in $(seq 1 60); do
  if curl --fail --silent http://127.0.0.1:19090/-/ready >/dev/null; then
    break
  fi
  sleep 2
done
curl --fail --silent http://127.0.0.1:19090/-/ready >/dev/null

helm upgrade --install krkn-operator "oci://quay.io/${KRKN_OPERATOR_CHART_REPOSITORY}" \
  --version "${KRKN_OPERATOR_VERSION}" \
  --namespace "${TARGET_NAMESPACE}" \
  --create-namespace \
  --set acm.enabled=false \
  --set monitoring.enabled=true \
  > "${ARTIFACTS}/helm-install.log" 2>&1

kubectl wait --for=condition=available deployment/krkn-operator-operator \
  -n "${TARGET_NAMESPACE}" --timeout=300s

# The chart creates the ServiceMonitor. Prometheus still needs permission to
# GET the operator's secure /metrics endpoint on this disposable cluster.
OPERATOR_SERVICE_ACCOUNT="$(kubectl get deployment/krkn-operator-operator \
  -n "${TARGET_NAMESPACE}" -o jsonpath='{.spec.template.spec.serviceAccountName}')"
PROMETHEUS_POD="$(kubectl get pod -n monitoring \
  -l 'app=kube-prometheus-stack-prometheus,app.kubernetes.io/instance=kind-prometheus' \
  -o jsonpath='{.items[0].metadata.name}')"
PROMETHEUS_SERVICE_ACCOUNT="$(kubectl get pod "${PROMETHEUS_POD}" -n monitoring \
  -o jsonpath='{.spec.serviceAccountName}')"
test -n "${PROMETHEUS_SERVICE_ACCOUNT}"
test -n "${OPERATOR_SERVICE_ACCOUNT}"
test "$(kubectl auth can-i create tokenreviews.authentication.k8s.io \
  --as="system:serviceaccount:${TARGET_NAMESPACE}:${OPERATOR_SERVICE_ACCOUNT}")" = yes
test "$(kubectl auth can-i create subjectaccessreviews.authorization.k8s.io \
  --as="system:serviceaccount:${TARGET_NAMESPACE}:${OPERATOR_SERVICE_ACCOUNT}")" = yes
PROMETHEUS_TOKEN="$(kubectl create token "${PROMETHEUS_SERVICE_ACCOUNT}" \
  -n monitoring --duration=24h)"
test -n "${PROMETHEUS_TOKEN}"

kubectl apply -f - <<METRICS_RBAC
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${METRICS_RBAC_NAME}
rules:
- nonResourceURLs:
  - /metrics
  verbs:
  - get
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${METRICS_RBAC_NAME}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ${METRICS_RBAC_NAME}
subjects:
- kind: ServiceAccount
  name: ${PROMETHEUS_SERVICE_ACCOUNT}
  namespace: monitoring
METRICS_RBAC
test "$(kubectl auth can-i get --non-resource-url=/metrics \
  --as="system:serviceaccount:monitoring:${PROMETHEUS_SERVICE_ACCOUNT}")" = yes

kubectl create secret generic "${PROMETHEUS_TOKEN_SECRET}" \
  -n "${TARGET_NAMESPACE}" \
  --from-literal=token="${PROMETHEUS_TOKEN}" \
  --dry-run=client -o yaml | kubectl apply -f -

for _ in $(seq 1 60); do
  OPERATOR_SERVICE_MONITOR="$(kubectl get servicemonitor -n "${TARGET_NAMESPACE}" \
    -l 'app.kubernetes.io/component=operator' \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -n "${OPERATOR_SERVICE_MONITOR}" ]]; then
    break
  fi
  sleep 2
done
test -n "${OPERATOR_SERVICE_MONITOR}"
OPERATOR_METRICS_SERVICE="$(kubectl get svc -n "${TARGET_NAMESPACE}" \
  -l 'app.kubernetes.io/component=operator,control-plane=controller-manager' \
  -o jsonpath='{.items[0].metadata.name}')"
test -n "${OPERATOR_METRICS_SERVICE}"
kubectl patch servicemonitor "${OPERATOR_SERVICE_MONITOR}" -n "${TARGET_NAMESPACE}" \
  --type merge \
  -p '{"spec":{"endpoints":[{"port":"https","scheme":"https","authorization":{"type":"Bearer","credentials":{"name":"'"${PROMETHEUS_TOKEN_SECRET}"'","key":"token"}},"tlsConfig":{"insecureSkipVerify":true}}]}}'

wait_for_operator_metrics() {
  local response
  for _ in $(seq 1 60); do
    response="$(curl --fail --silent -G http://127.0.0.1:19090/api/v1/query \
      --data-urlencode "query=up{namespace=\"${TARGET_NAMESPACE}\",service=\"${OPERATOR_METRICS_SERVICE}\"}" \
      2>/dev/null || true)"
    if printf '%s' "${response}" | grep -Eq '"value":\[[^]]*,[[:space:]]*"1"\]'; then
      return 0
    fi
    sleep 2
  done
  curl --fail --silent http://127.0.0.1:19090/api/v1/targets \
    > "${ARTIFACTS}/prometheus-targets-before-failure.json" 2>/dev/null || true
  echo "Krkn operator metrics target did not become healthy" >&2
  return 1
}
wait_for_operator_metrics

kubectl get all -n "${TARGET_NAMESPACE}" > "${ARTIFACTS}/resources-before-scale.txt"

kubectl port-forward --address 127.0.0.1 \
  -n "${TARGET_NAMESPACE}" svc/krkn-operator-operator 18080:8080 \
  > "${ARTIFACTS}/port-forward.log" 2>&1 &
PORT_FORWARD_PID=$!
for _ in $(seq 1 60); do
  if curl --fail --silent http://127.0.0.1:18080/api/v1/auth/is-registered >/dev/null; then
    break
  fi
  sleep 2
done
curl --fail --silent http://127.0.0.1:18080/api/v1/auth/is-registered >/dev/null

run_k6() {
  local profile="$1"
  PROFILE="${profile}" \
  BASE_URL=http://127.0.0.1:18080 \
  ADMIN_USER_ID="${ADMIN_USER_ID}" \
  ADMIN_PASSWORD="${ADMIN_PASSWORD}" \
  REGISTER_FIRST_ADMIN=true \
  SCALE_TEST_CONFIRMATION=I_UNDERSTAND_DISPOSABLE_CLUSTER \
  CLEANUP=true \
  TEST_PREFIX="${KRKN_API_TEST_PREFIX}" \
  VUS="${KRKN_API_CRUD_VUS}" \
  DURATION="${KRKN_API_CRUD_DURATION}" \
    "${REMOTE_DIR}/bin/k6" run \
    --summary-export="${ARTIFACTS}/${profile}-summary.json" \
    "${REMOTE_DIR}/api-load-test-minimal.js" \
    2>&1 | tee "${ARTIFACTS}/k6-${profile}.log"
}

run_k6 baseline

validate_kube_burner_results() {
  local metrics_directory metric_file metric
  metrics_directory="$(find "${WORK_DIR}" -maxdepth 1 -type d -name 'collected-metrics-*' -print -quit)"
  test -n "${metrics_directory}"
  test -f "${metrics_directory}/jobSummary.json"
  if grep -Eq '"passed"[[:space:]]*:[[:space:]]*false' "${metrics_directory}/jobSummary.json"; then
    echo "kube-burner reported a failed job" >&2
    return 1
  fi

  for metric in \
    krknControllerReconcileTotal \
    krknCRDRequestP99Seconds \
    krknOperatorContainerCPUSecondsRate \
    krknOperatorContainerMemoryWorkingSetBytes; do
    metric_file="${metrics_directory}/${metric}.json"
    test -f "${metric_file}"
    if ! grep -Eq '^\[[[:space:]]*\{' "${metric_file}"; then
      echo "kube-burner metric ${metric} is empty" >&2
      return 1
    fi
  done

  if [[ "${KRKN_CRD_SCALE_ALERTING}" == "true" ]] && ! grep -q 'Evaluating alerts for job' "${ARTIFACTS}/kube-burner.log"; then
    echo "kube-burner did not evaluate the Krkn alert profile" >&2
    return 1
  fi
}

validate_prometheus_metrics() {
  local response
  response="$(curl --fail --silent -G http://127.0.0.1:19090/api/v1/query \
    --data-urlencode "query=count(controller_runtime_reconcile_total{namespace=\"${TARGET_NAMESPACE}\"})")"
  printf '%s\n' "${response}" > "${ARTIFACTS}/krkn-reconcile-query.json"
  if ! printf '%s' "${response}" | grep -Eq '"result":[[:space:]]*\[[[:space:]]*\{'; then
    echo "Prometheus returned no Krkn reconciliation series" >&2
    return 1
  fi
}

(
  cd "${WORK_DIR}"
  if [[ "${KRKN_CRD_SCALE_WAIT_FOR_CONVERGENCE}" == "true" ]]; then
    convergence_args=(--wait-for-convergence)
  else
    convergence_args=()
  fi
  "${REMOTE_DIR}/bin/kube-burner-ocp" krkn-crd-scale \
    --iterations="${KRKN_CRD_SCALE_ITERATIONS}" \
    --namespace="${TARGET_NAMESPACE}" \
    --category-replicas="${KRKN_CRD_SCALE_CATEGORY_REPLICAS}" \
    --user-replicas="${KRKN_CRD_SCALE_USER_REPLICAS}" \
    --user-group-replicas="${KRKN_CRD_SCALE_USER_GROUP_REPLICAS}" \
    --provider-config-replicas="${KRKN_CRD_SCALE_PROVIDER_CONFIG_REPLICAS}" \
    --churn-cycles="${KRKN_CRD_SCALE_CHURN_CYCLES}" \
    --churn-duration="${KRKN_CRD_SCALE_CHURN_DURATION}" \
    --churn-delay="${KRKN_CRD_SCALE_CHURN_DELAY}" \
    --churn-percent="${KRKN_CRD_SCALE_CHURN_PERCENT}" \
    --churn-mode="${KRKN_CRD_SCALE_CHURN_MODE}" \
    --alerting="${KRKN_CRD_SCALE_ALERTING}" \
    "${convergence_args[@]}" \
    --prometheus-url=http://127.0.0.1:19090 \
    --local-indexing \
    --ignore-health-check \
    2>&1 | tee "${ARTIFACTS}/kube-burner.log"
)

validate_prometheus_metrics
validate_kube_burner_results

run_k6 crud
if [[ "${KRKN_API_RUN_WEBSOCKET}" == "true" ]]; then
  run_k6 websocket
fi
REMOTE_SCRIPT

chmod 700 "${WORK_DIR}/remote-run.sh"
copy_to_remote "${WORK_DIR}/remote-run.sh" "${REMOTE_DIR}/remote-run.sh"

set +e
remote "bash ${REMOTE_DIR}/remote-run.sh"
status=$?
remote "tar -czf ${REMOTE_DIR}/artifacts.tar.gz -C ${REMOTE_DIR} artifacts" || true
scp "${SSH_OPTIONS[@]}" "${REMOTE_HOST}:${REMOTE_DIR}/artifacts.tar.gz" "${WORK_DIR}/artifacts.tar.gz" || true
set -e

if [[ -f "${WORK_DIR}/artifacts.tar.gz" ]]; then
  tar --extract --gzip --file "${WORK_DIR}/artifacts.tar.gz" \
    --directory "${ARTIFACTS}" --strip-components=1
fi

exit "${status}"
