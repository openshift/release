#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

command -v yq >/dev/null || { echo "yq not found in image ci/quay-deploy-tools; refusing to download at runtime" >&2; exit 1; }

if [ "${MAP_TESTS}" = "true" ]; then
    eval "$(
        curl -fsSL \
https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/refs/heads/main/libs/bash/ci-operator/interop/common/ExitTrap--PostProcessPrep.sh
    )"
fi

# Tracks the Quay install for Sippy's quay-lifecycle suite. Empty
# QL_INSTALL_STATUS means the install was never attempted.
QL_INSTALL_START=""
QL_INSTALL_STATUS=""
QL_INSTALL_FAILURE=""

# shellcheck disable=SC2329 # invoked only from write_quay_install_junit, below
function ql_xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e "s/'/\&apos;/g" -e 's/"/\&quot;/g'
}

# shellcheck disable=SC2329 # invoked only from on_exit, below
function write_quay_install_junit() {
  local exit_code="$1"

  # No Subscription was ever created: an infra failure, not a Quay install attempt.
  if [[ -z "${QL_INSTALL_START}" ]]; then
    return 0
  fi

  # The install started but the script exited (e.g. a hard timeout kill) before
  # it recorded a result; that is still a failure, not a skip.
  if [[ -z "${QL_INSTALL_STATUS}" && "${exit_code}" -ne 0 ]]; then
    QL_INSTALL_STATUS="failed"
    QL_INSTALL_FAILURE="step exited with status ${exit_code}"
  fi

  local install_time=$(( $(date +%s) - QL_INSTALL_START ))
  local failures=0
  [[ "${QL_INSTALL_STATUS}" == "failed" ]] && failures=1

  local tmp
  tmp="$(mktemp "${ARTIFACT_DIR}/junit_quay_install.xml.XXXXXX")"
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    printf '<testsuite name="quay-lifecycle" tests="1" failures="%d" skipped="0" time="%d">\n' \
      "${failures}" "${install_time}"
    printf '  <testcase name="[sig-quay] install should succeed" time="%d"' "${install_time}"
    if [[ "${failures}" -eq 1 ]]; then
      printf '>\n    <failure message="%s">%s</failure>\n  </testcase>\n' \
        "$(ql_xml_escape "${QL_INSTALL_FAILURE}")" "$(ql_xml_escape "${QL_INSTALL_FAILURE}")"
    else
      printf '/>\n'
    fi
    echo '</testsuite>'
  } > "${tmp}"
  mv "${tmp}" "${ARTIFACT_DIR}/junit_quay_install.xml"
}

# shellcheck disable=SC2329 # invoked only via the EXIT trap installed below
function on_exit() {
  local ec=$?
  if [ "${MAP_TESTS}" = "true" ]; then
    _lpCrCompName="${LP_IO__CR_COMP_NAME:-${DR__RP__CR_COMP_NAME:-}}"
    _lpCrCompName="${_lpCrCompName:-lp-ocp-compat--Quay}"
    LP_IO__ET_PPP__NEW_TS_NAME="${_lpCrCompName}--%s" \
      ExitTrap--PostProcessPrep junit--quay-tests__deploy-quay-odf__quay-tests-deploy-quay-odf.xml || true
  fi
  write_quay_install_junit "${ec}"
  exit "${ec}"
}
trap on_exit EXIT

QUAY_NS="quay-enterprise"

function archive_pod_info() {
  local ns="${QUAY_NS}"
  echo "Archiving pod status and logs from namespace ${ns}..."
  oc get pods -n "${ns}" -o wide > "${ARTIFACT_DIR}/pods_status.txt" 2>&1 || true
  oc get pods -n "${ns}" -o yaml > "${ARTIFACT_DIR}/pods_full.yaml" 2>&1 || true
  mkdir -p "${ARTIFACT_DIR}/pod_logs"
  while read -r pod; do
    [[ -z "${pod}" ]] && continue
    containers=$(oc get pod "${pod}" -n "${ns}" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}' 2>/dev/null || true)
    for container in ${containers}; do
      oc logs "${pod}" -n "${ns}" -c "${container}" > "${ARTIFACT_DIR}/pod_logs/${pod}_${container}.log" 2>&1 || true
      oc logs "${pod}" -n "${ns}" -c "${container}" --previous > "${ARTIFACT_DIR}/pod_logs/${pod}_${container}_previous.log" 2>&1 || true
    done
  done < <(oc get pods -n "${ns}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n')
}

function print_quayregistry_conditions() {
  local ns="${QUAY_NS}"
  if command -v jq >/dev/null 2>&1; then
    oc -n "${ns}" get quayregistry quay -o json 2>/dev/null \
      | jq -r '.status.conditions[]? | "\(.type)=\(.status) reason=\(.reason // "") msg=\(.message // "")"' >&2 || true
  else
    oc -n "${ns}" get quayregistry quay -o yaml 2>/dev/null >&2 || true
  fi
}

function print_failing_pod_logs() {
  local ns="${QUAY_NS}"
  local name status restarts
  while read -r name _ status restarts _; do
    [[ -z "${name}" ]] && continue
    case "${status}" in
      CrashLoopBackOff|Error|ErrImagePull|ImagePullBackOff|CreateContainerConfigError|CreateContainerError|OOMKilled|Init:CrashLoopBackOff|Init:Error|Failed) ;;
      *) continue ;;
    esac
    echo "===== ${name} status=${status} restarts=${restarts} =====" >&2
    local containers
    containers=$(oc get pod "${name}" -n "${ns}" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}' 2>/dev/null || true)
    for container in ${containers}; do
      echo "----- ${name}/${container} (tail 80) -----" >&2
      oc logs "${name}" -n "${ns}" -c "${container}" --tail=80 2>&1 || true
      echo "----- ${name}/${container} previous (tail 40) -----" >&2
      oc logs "${name}" -n "${ns}" -c "${container}" --previous --tail=40 2>&1 || true
    done
  done < <(oc get pods -n "${ns}" --no-headers 2>/dev/null || true)
}

# quay-prepare-ci-image writes this in quay/quay presubmits so the operator
# migrates and deploys that quay-server digest from the first reconcile. Every
# other caller leaves it absent and installs the catalog's Quay image.
QUAY_CI_DIGEST=""
SUB_CONFIG=""
if [[ -s "${SHARED_DIR}/quay-ci-image" ]]; then
  QUAY_CI_DIGEST="$(<"${SHARED_DIR}/quay-ci-image")"
  SUB_CONFIG="  config:
    env:
    - name: RELATED_IMAGE_COMPONENT_QUAY
      value: ${QUAY_CI_DIGEST}"
  echo "Deploying CI quay image ${QUAY_CI_DIGEST} through the operator" >&2
fi

function ci_image_fail() {
  QL_INSTALL_STATUS="failed"
  QL_INSTALL_FAILURE="$1"
  echo "ERROR: $1" >&2
  oc -n "${QUAY_NS}" get deployments,jobs,pods -o wide >&2 || true
  oc -n "${QUAY_NS}" describe deployments,jobs >"${ARTIFACT_DIR}/ci-image-describe.txt" 2>&1 || true
  print_failing_pod_logs
  oc -n "${QUAY_NS}" get events --sort-by='.lastTimestamp' >&2 || true
  archive_pod_info
  exit 1
}

# OLM merges Subscription config.env into the operator Deployment; the first
# QuayRegistry reconcile must already see the CI image.
function wait_operator_ci_image() {
  [[ -n "${QUAY_CI_DIGEST}" ]] || return 0
  local deploy value="" deadline=$((SECONDS + 600))
  deploy=$(oc -n "${QUAY_NS}" get csv "${CSV}" -o jsonpath='{.spec.install.spec.deployments[0].name}' || true)
  [[ -n "${deploy}" ]] || ci_image_fail "could not read the operator deployment name from CSV ${CSV}"
  echo "Waiting for operator deployment ${deploy} to roll out with RELATED_IMAGE_COMPONENT_QUAY=${QUAY_CI_DIGEST}..." >&2
  while (( SECONDS < deadline )); do
    value=$(oc -n "${QUAY_NS}" get deployment "${deploy}" \
      -o jsonpath='{.spec.template.spec.containers[*].env[?(@.name=="RELATED_IMAGE_COMPONENT_QUAY")].value}' 2>/dev/null || true)
    if [[ "${value}" == "${QUAY_CI_DIGEST}" ]] && oc -n "${QUAY_NS}" rollout status "deployment/${deploy}" --timeout=10s >&2; then
      echo "Operator deployment ${deploy} rolled out with the CI quay image" >&2
      return 0
    fi
    sleep 10
  done
  ci_image_fail "operator deployment ${deploy} did not roll out with RELATED_IMAGE_COMPONENT_QUAY=${QUAY_CI_DIGEST} within 10m (has '${value}')"
}

# Fail closed unless the operator ran the CI image's migrations in its upgrade
# Job and started the app pods on it without migrating again.
function verify_ci_image_deploy() {
  [[ -n "${QUAY_CI_DIGEST}" ]] || return 0
  local pods job bad route ca code i
  pods=$(oc -n "${QUAY_NS}" get pods -l quay-component=quay-app -o json) || ci_image_fail "could not list quay-app pods"
  jq -r '.items[] | "quay-app pod \(.metadata.name) container-started=\(first(.status.containerStatuses[]? | select(.name == "quay-app") | .state.running.startedAt) // "none") ready=\(first(.status.conditions[]? | select(.type == "Ready") | "\(.status)@\(.lastTransitionTime)") // "none")"' <<<"${pods}" >&2
  [[ "$(jq '.items | length' <<<"${pods}")" -gt 0 ]] || ci_image_fail "no quay-app pods found"
  # quay-entrypoint.sh runs ${QUAYENTRY:-$1}, defaulting to registry.
  bad=$(jq -r --arg img "${QUAY_CI_DIGEST}" '.items[] | .metadata.name as $pod | .spec.containers[] | select(.name == "quay-app")
      | ((first(.env[]? | select(.name == "QUAYENTRY") | .value) // "") as $e
         | if $e != "" then $e else ((.args // [])[0] // "registry") end) as $mode
      | select(.image != $img or $mode != "registry-nomigrate")
      | "\($pod): image=\(.image) entry=\($mode)"' <<<"${pods}")
  [[ -z "${bad}" ]] || ci_image_fail "quay-app pods are not on ${QUAY_CI_DIGEST} with registry-nomigrate: ${bad//$'\n'/; }"

  job=$(oc -n "${QUAY_NS}" get job quay-quay-app-upgrade -o json) || ci_image_fail "upgrade job quay-quay-app-upgrade not found"
  jq -e --arg img "${QUAY_CI_DIGEST}" '(.status.succeeded // 0) >= 1
      and ([.spec.template.spec.containers[] | select(.name == "quay-app-upgrade") | .image] == [$img])' <<<"${job}" >/dev/null \
    || ci_image_fail "upgrade job quay-quay-app-upgrade did not succeed on ${QUAY_CI_DIGEST}"
  echo "Upgrade job and quay-app pods run ${QUAY_CI_DIGEST}" >&2

  route=$(<"${SHARED_DIR}/quayroute")
  [[ -n "${route}" ]] || ci_image_fail "quayroute is empty"
  ca=$(mktemp)
  if [[ -s "${SHARED_DIR}/ssl.cert" ]]; then
    # ENABLE_BUILD_SUPPORT sets TLS_MANAGED=false and installs this cert (leaf +
    # self-signed rootCA appended, see provisioning-tls-commands.sh) on a
    # passthrough route, which the default-ingress-cert CA cannot verify.
    cp "${SHARED_DIR}/ssl.cert" "${ca}"
  else
    oc -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}' >"${ca}" || true
  fi
  [[ -s "${ca}" ]] || ci_image_fail "could not read the CA bundle for the Quay health check"
  for i in $(seq 1 30); do
    code=$(curl -sS --connect-timeout 10 --max-time 30 --cacert "${ca}" -o /dev/null -w '%{http_code}' "${route}/health/instance" || true)
    if [[ "${code}" == "200" ]]; then
      echo "Quay at ${route} is healthy on the CI image" >&2
      rm -f "${ca}"
      return 0
    fi
    echo "Attempt ${i}/30: ${route}/health/instance returned ${code}, retrying..." >&2
    sleep 10
  done
  ci_image_fail "Quay health check at ${route}/health/instance failed"
}

QUAY_OPERATOR_CHANNEL="$QUAY_OPERATOR_CHANNEL"
QUAY_OPERATOR_SOURCE="$QUAY_OPERATOR_SOURCE"

#Deploy Quay Operator to OCP namespace 'quay-enterprise'
cat <<EOF | oc apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: quay-enterprise
EOF

cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: quay
  namespace: quay-enterprise
spec:
  targetNamespaces:
  - quay-enterprise
EOF

# NooBaa-managed object storage requires quay-install-odf-operator to have run
# earlier in the job with SETUP_NOOBAA=true; that step is what creates this
# storageclass. This step never creates NooBaa itself.
if ! oc get storageclass openshift-storage.noobaa.io &>/dev/null; then
  echo "ERROR: storageclass openshift-storage.noobaa.io not found." >&2
  echo "       Run quay-install-odf-operator with SETUP_NOOBAA=true earlier in this job to create it." >&2
  exit 1
fi

QL_INSTALL_START="$(date +%s)"
SUB=$(
  cat <<EOF | oc apply -f - -o jsonpath='{.metadata.name}'
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: quay-operator
  namespace: quay-enterprise
spec:
  installPlanApproval: Automatic
  name: quay-operator
  channel: $QUAY_OPERATOR_CHANNEL
  source: $QUAY_OPERATOR_SOURCE
  sourceNamespace: openshift-marketplace
${SUB_CONFIG}
EOF
)

echo "The Quay Operator subscription is $SUB"

CSV_READY=false
for _ in {1..60}; do
  CSV=$(oc -n quay-enterprise get subscription quay-operator -o jsonpath='{.status.installedCSV}' || true)
  if [[ -n "$CSV" ]]; then
    if [[ "$(oc -n quay-enterprise get csv "$CSV" -o jsonpath='{.status.phase}')" == "Succeeded" ]]; then
      echo "ClusterServiceVersion \"$CSV\" ready"
      CSV_READY=true
      break
    fi
  fi
  sleep 10
done
if [[ "$CSV_READY" != "true" ]]; then
  QL_INSTALL_STATUS="failed"
  QL_INSTALL_FAILURE="Timed out waiting for Quay Operator CSV to reach Succeeded phase"
  echo "Timed out waiting for Quay Operator CSV to reach Succeeded phase" >&2
  echo "=== CSV Status ===" >&2
  oc -n quay-enterprise get csv -o wide 2>&1 || true
  echo "=== Subscription Status ===" >&2
  oc -n quay-enterprise get subscription quay-operator -o jsonpath='{.status}' 2>&1 || true
  echo "" >&2
  echo "=== CatalogSource Status ===" >&2
  oc get catalogsource -n openshift-marketplace -o wide 2>&1 || true
  archive_pod_info
  exit 1
fi
echo "Quay Operator is deployed successfully"

echo "Waiting for QuayRegistry CRD to be available..."
for _ in {1..30}; do
  if oc get crd quayregistries.quay.redhat.com &>/dev/null; then
    echo "QuayRegistry CRD is available"
    break
  fi
  sleep 5
done
if ! oc get crd quayregistries.quay.redhat.com &>/dev/null; then
  QL_INSTALL_STATUS="failed"
  QL_INSTALL_FAILURE="Timed out waiting for QuayRegistry CRD"
  echo "Timed out waiting for QuayRegistry CRD" >&2
  echo "=== Operator Pod Logs ===" >&2
  oc logs -n quay-enterprise -l name=quay-operator --tail=100 2>&1 || true
  echo "=== Events ===" >&2
  oc get events -n quay-enterprise --sort-by='.lastTimestamp' 2>&1 | tail -30 || true
  archive_pod_info
  exit 1
fi

mkdir -p /tmp/QUAY_ODF && cd /tmp/QUAY_ODF

#Deploy Quay, here disable monitoring component
cat >>config.yaml <<EOF
CREATE_PRIVATE_REPO_ON_PUSH: true
CREATE_NAMESPACE_ON_PUSH: true
FEATURE_EXTENDED_REPOSITORY_NAMES: true
FEATURE_QUOTA_MANAGEMENT: true
FEATURE_AUTO_PRUNE: true
FEATURE_PROXY_CACHE: true
PERMANENTLY_DELETE_TAGS: true
RESET_CHILD_MANIFEST_EXPIRATION: true
FEATURE_SUPERUSER_CONFIGDUMP: true
FEATURE_UI_V2: true
FEATURE_SUPERUSERS_FULL_ACCESS: true
FEATURE_UI_MODELCARD: true
USERFILES_LOCATION: default
USERFILES_PATH: userfiles/
FEATURE_ANONYMOUS_ACCESS: true
BROWSER_API_CALLS_XHR_ONLY: false
FEATURE_USERNAME_CONFIRMATION: false
AUTHENTICATION_TYPE: Database
FEATURE_LISTEN_IP_VERSION: IPv4
REPO_MIRROR_ROLLBACK: false
AUTOPRUNE_TASK_RUN_MINIMUM_INTERVAL_MINUTES: 1
FEATURE_IMAGE_EXPIRY_TRIGGER: true
NOTIFICATION_TASK_RUN_MINIMUM_INTERVAL_MINUTES: 1
DEFAULT_TAG_EXPIRATION: 2w
TAG_EXPIRATION_OPTIONS:
  - 2w
  - 4w
  - 8w
  - 1d
REDIS_FLUSH_INTERVAL_SECONDS: 30
FEATURE_IMAGE_PULL_STATS: true
FEATURE_ORG_MIRROR: true
FEATURE_IMMUTABLE_TAGS: true
PULL_METRICS_REDIS:
        host: quay-quay-redis
        port: 6379
        db: 1
FEATURE_MAILING: false
FEATURE_OTEL_TRACING: false
EOF

# Merge a config fragment into config.yaml with list-append semantics ('*+',
# not '*', so a fragment's lists extend the defaults instead of replacing them).
# Validate first so a present-but-malformed fragment fails the step clearly
# instead of corrupting config.yaml.
function merge_config_fragment() {
	local fragment="$1"
	if ! yq e 'true' "${fragment}" >/dev/null 2>&1; then
		echo "ERROR: ${fragment} is not valid YAML" >&2
		exit 1
	fi
	yq eval-all -i 'select(fileIndex == 0) *+ select(fileIndex == 1)' config.yaml "${fragment}"
}

# Merge order: Mailpit fragment -> OTel fragment -> explicit QUAY_EXTRA_CONFIG,
# so an explicit override still wins over the service-owned fragments. A
# missing fragment is a silent no-op, leaving the disabled default above.
if [[ -s "${SHARED_DIR}/quay-mail-config.yaml" ]]; then
	echo "Merging Mailpit config fragment into defaults..."
	merge_config_fragment "${SHARED_DIR}/quay-mail-config.yaml"
fi

if [[ -s "${SHARED_DIR}/quay-otel-config.yaml" ]]; then
	echo "Merging Jaeger/OTel config fragment into defaults..."
	merge_config_fragment "${SHARED_DIR}/quay-otel-config.yaml"
fi

if [[ -n "${QUAY_EXTRA_CONFIG:-}" ]]; then
	echo "Merging extra Quay config into defaults..."
	echo "${QUAY_EXTRA_CONFIG}" >extra_config.yaml
	merge_config_fragment extra_config.yaml
fi

# Strip field-group keys for components this CR keeps managed. The operator
# injects those values; leaving them in configBundleSecret blocks rollout.
# Runs unconditionally now: a no-op on the defaults block when no overlay
# above added any of these keys. The DISTRIBUTED_STORAGE_* / FEATURE_PROXY_STORAGE
# keys are additionally stripped here because objectstorage is managed: true
# below -- the operator owns distributed storage configuration entirely.
yq -i '
	del(
		.FEATURE_SECURITY_SCANNER,
		.FEATURE_SECURITY_NOTIFICATIONS,
		.SECURITY_SCANNER_ENDPOINT,
		.SECURITY_SCANNER_INDEXING_INTERVAL,
		.SECURITY_SCANNER_V4_ENDPOINT,
		.SECURITY_SCANNER_V4_NAMESPACE_WHITELIST,
		.SECURITY_SCANNER_V4_PSK,
		.FEATURE_REPO_MIRROR,
		.REPO_MIRROR_INTERVAL,
		.REPO_MIRROR_SERVER_HOSTNAME,
		.REPO_MIRROR_TLS_VERIFY,
		.BUILDLOGS_REDIS,
		.USER_EVENTS_REDIS,
		.DB_URI,
		.DB_CONNECTION_ARGS,
		.SERVER_HOSTNAME,
		.PREFERRED_URL_SCHEME,
		.EXTERNAL_TLS_TERMINATION,
		.DISTRIBUTED_STORAGE_DEFAULT_LOCATIONS,
		.DISTRIBUTED_STORAGE_PREFERENCE,
		.DISTRIBUTED_STORAGE_CONFIG,
		.FEATURE_PROXY_STORAGE
	)
' config.yaml

# The operator names its managed objectstorage location "local_us" (quay-operator
# pkg/kustomize/secrets.go, ComponentObjectStorage case). QUAY_EXTRA_CONFIG sets
# USERFILES_LOCATION / LOG_ARCHIVE_LOCATION / ACTION_LOG_ARCHIVE_LOCATION to
# "default", which would otherwise name a location the operator never creates.
yq -i '
	with(select(has("USERFILES_LOCATION")); .USERFILES_LOCATION = "local_us") |
	with(select(has("LOG_ARCHIVE_LOCATION")); .LOG_ARCHIVE_LOCATION = "local_us") |
	with(select(has("ACTION_LOG_ARCHIVE_LOCATION")); .ACTION_LOG_ARCHIVE_LOCATION = "local_us")
' config.yaml

# Build support requires unmanaged TLS plus a virtual builder. When enabled, the
# quay-provisioning-{tls,builder} steps have already written the
# cert/key, build-cluster CA, and builder config to SHARED_DIR. Fold the builder
# config into the bundle (after the extra-config merge, so it is not stripped) and
# hand the operator the unmanaged cert material. Do not echo config_builder.yaml:
# it carries the Quay password and builder SA token. (This script runs without
# set -x, so the append below is not traced.)
TLS_MANAGED="true"
if [[ "${ENABLE_BUILD_SUPPORT:-false}" == "true" ]]; then
  echo "Build support enabled: configuring unmanaged TLS + virtual builder" >&2
  for f in config_builder.yaml ssl.cert ssl.key build_cluster.crt; do
    if [[ ! -s "${SHARED_DIR}/${f}" ]]; then
      echo "ERROR: ENABLE_BUILD_SUPPORT=true but ${SHARED_DIR}/${f} is missing." >&2
      echo "       Ensure quay-provisioning-tls and -builder ran first." >&2
      exit 1
    fi
  done
  TLS_MANAGED="false"
  cat "${SHARED_DIR}/config_builder.yaml" >> config.yaml

  # The builder image is always the RELATED_IMAGE_COMPONENT_BUILDER the
  # Subscription's installed CSV ships, so the builder matches the installed
  # operator. quay-provisioning-builder leaves "from-csv" for it. No fallback.
  if ! grep -qE '^ *BUILDER_CONTAINER_IMAGE: from-csv$' config.yaml; then
    echo "ERROR: config_builder.yaml has no 'BUILDER_CONTAINER_IMAGE: from-csv' line to fill" >&2
    QL_INSTALL_STATUS="failed"
    QL_INSTALL_FAILURE="config_builder.yaml has no builder image placeholder"
    exit 1
  fi
  csv_json=$(oc -n quay-enterprise get csv "$CSV" -o json)
  mapfile -t builder_images < <(jq -r '[.spec.install.spec.deployments[]?.spec.template.spec.containers[]?.env[]?
      | select(.name == "RELATED_IMAGE_COMPONENT_BUILDER") | .value // empty | select(. != "")]
      | unique | .[]' <<<"$csv_json")
  if [[ ${#builder_images[@]} -ne 1 ]]; then
    echo "ERROR: CSV ${CSV} must set exactly one non-empty RELATED_IMAGE_COMPONENT_BUILDER value; got: ${builder_images[*]:-none}" >&2
    QL_INSTALL_STATUS="failed"
    QL_INSTALL_FAILURE="Quay Operator CSV ${CSV} has no unique builder image"
    exit 1
  fi
  echo "Builder image from CSV ${CSV}: ${builder_images[0]}" >&2
  sed -i -E "s|^( *BUILDER_CONTAINER_IMAGE:) from-csv$|\1 ${builder_images[0]}|" config.yaml

  oc create secret generic -n quay-enterprise config-bundle-secret \
    --from-file config.yaml=./config.yaml \
    --from-file ssl.cert="${SHARED_DIR}/ssl.cert" \
    --from-file ssl.key="${SHARED_DIR}/ssl.key" \
    --from-file extra_ca_cert_build_cluster.crt="${SHARED_DIR}/build_cluster.crt"
else
  oc create secret generic -n quay-enterprise --from-file config.yaml=./config.yaml config-bundle-secret
fi

wait_operator_ci_image

echo "Creating Quay registry..." >&2
cat <<EOF | oc apply -f -
apiVersion: quay.redhat.com/v1
kind: QuayRegistry
metadata:
  name: quay
  namespace: quay-enterprise
spec:
  configBundleSecret: config-bundle-secret
  components:
  - kind: objectstorage
    managed: true
  - kind: monitoring
    managed: false
  - kind: horizontalpodautoscaler
    managed: false
  - kind: quay
    managed: true
  - kind: mirror
    managed: true
  - kind: clair
    managed: true
  - kind: tls
    managed: ${TLS_MANAGED}
  - kind: route
    managed: true
EOF

echo "Waiting for Quay to become ready (timeout: 15m)..." >&2
for i in $(seq 1 90); do
  status="$(oc -n "${QUAY_NS}" get quayregistry quay -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)"
  if [[ "$status" == "True" ]]; then
    echo "Quay is ready (after $((i * 10))s)" >&2
    QL_INSTALL_STATUS="passed"
    oc -n "${QUAY_NS}" get quayregistries -o yaml >"$ARTIFACT_DIR/quayregistries.yaml" || true
    oc get quayregistry quay -n "${QUAY_NS}" -o jsonpath='{.status.registryEndpoint}' > "$SHARED_DIR"/quayroute || true
    verify_ci_image_deploy
    archive_pod_info
    exit 0
  fi
  if (( i % 6 == 0 )); then
    echo "[$((i * 10))s] Quay not ready yet. Component status:" >&2
    print_quayregistry_conditions
  fi
  sleep 10
done

echo "Timed out waiting for Quay to become ready" >&2
ql_conditions="$(oc -n "${QUAY_NS}" get quayregistry quay -o jsonpath='{.status.conditions}' 2>/dev/null || true)"
QL_INSTALL_STATUS="failed"
QL_INSTALL_FAILURE="Timed out waiting for Quay to become ready: ${ql_conditions}"
echo "Final QuayRegistry conditions:" >&2
print_quayregistry_conditions
echo "Pods in ${QUAY_NS} namespace:" >&2
oc -n "${QUAY_NS}" get pods -o wide >&2 || true
print_failing_pod_logs
echo "Events in ${QUAY_NS} namespace:" >&2
oc -n "${QUAY_NS}" get events --sort-by='.lastTimestamp' >&2 || true

oc -n "${QUAY_NS}" get quayregistries -o yaml >"$ARTIFACT_DIR/quayregistries.yaml" || true
oc -n "${QUAY_NS}" get pods -o yaml >"$ARTIFACT_DIR/quay-pods.yaml" || true
oc -n "${QUAY_NS}" get events --sort-by='.lastTimestamp' -o yaml >"$ARTIFACT_DIR/quay-events.yaml" || true
oc -n "${QUAY_NS}" get deployments -o yaml >"$ARTIFACT_DIR/quay-deployments.yaml" || true
archive_pod_info
exit 1
