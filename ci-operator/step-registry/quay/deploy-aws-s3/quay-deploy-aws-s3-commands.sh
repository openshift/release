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
    LP_IO__ET_PPP__NEW_TS_NAME="${DR__RP__CR_COMP_NAME}--%s" \
      ExitTrap--PostProcessPrep junit--quay-tests__deploy-quay-aws-s3__quay-tests-deploy-quay-aws-s3.xml || true
  fi
  write_quay_install_junit "${ec}"
  exit "${ec}"
}
trap on_exit EXIT

QUAY_NS="quay-enterprise"

# OLM names an unpack Job after its ConfigMap. Every supported OLM release
# labels the Job with operatorframework.io/bundle-unpack-ref; 4.14-4.19 Pods
# instead have the Job controller label, while 4.20+ adds the bundle label to
# the Pod template. Post gather-extra also snapshots marketplace resources, but
# this best-effort timeout capture can see OCP 5.0 Jobs/Pods before their
# 300-second finished-Job TTL removes them; it cannot guarantee their presence.
function archive_olm_bundle_unpack_diagnostics() {
  local root="${ARTIFACT_DIR}/olm-bundle-unpack"
  local job_label="operatorframework.io/bundle-unpack-ref"
  local pod_job_label="batch.kubernetes.io/job-name"
  local catalog_namespace="openshift-marketplace"
  local timeout_seconds=10
  local max_jobs=3
  local max_pods=3
  local max_containers=3
  local bundle_ref job pod container containers catalogsource_uid selected_bundle_configmaps
  local jobs_collected=0
  local job_events_collected=0
  local pods_collected=0

  mkdir -p "${root}" || return 0

  # The Subscription, InstallPlans, and CSVs explain the resolution state in
  # the target Quay namespace. None of these commands reads Secrets.
  timeout "${timeout_seconds}" oc -n "${QUAY_NS}" get subscription quay-operator -o yaml \
    > "${root}/subscription.yaml" 2>&1 || true
  timeout "${timeout_seconds}" oc -n "${QUAY_NS}" get installplan -o yaml \
    > "${root}/installplans.yaml" 2>&1 || true
  timeout "${timeout_seconds}" oc -n "${QUAY_NS}" get csv -o yaml \
    > "${root}/csvs.yaml" 2>&1 || true
  timeout "${timeout_seconds}" oc -n "${QUAY_NS}" get events \
    --field-selector='involvedObject.name=quay-operator' --sort-by='.lastTimestamp' \
    > "${root}/subscription-events.txt" 2>&1 || true
  timeout "${timeout_seconds}" oc -n "${catalog_namespace}" get catalogsource \
    "${QUAY_OPERATOR_SOURCE}" -o yaml > "${root}/catalogsource.yaml" 2>&1 || true
  timeout "${timeout_seconds}" oc -n "${catalog_namespace}" get events \
    --field-selector="involvedObject.name=${QUAY_OPERATOR_SOURCE}" --sort-by='.lastTimestamp' \
    > "${root}/catalogsource-events.txt" 2>&1 || true

  # The bundle-unpack Job label is the hash of the ConfigMap it unpacks, but
  # does not name the CatalogSource. OLM gives that ConfigMap an owner reference
  # to the CatalogSource, so resolve the exact hash values before querying Jobs
  # and their Pods by the Job controller label.
  # Newest ConfigMaps are first so the fixed bound prioritizes the active
  # resolution rather than historical bundles reused by the CatalogSource.
  if ! command -v jq >/dev/null 2>&1; then
    echo "jq is unavailable; unable to select bundle unpack resources safely" \
      > "${root}/bundle-selection-unavailable.txt"
    return 0
  fi
  catalogsource_uid="$(timeout "${timeout_seconds}" oc -n "${catalog_namespace}" get catalogsource \
    "${QUAY_OPERATOR_SOURCE}" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  selected_bundle_configmaps="$(timeout "${timeout_seconds}" oc -n "${catalog_namespace}" get configmap -o json \
    2> "${root}/catalog-configmaps.err" \
    | jq -c --arg source "${QUAY_OPERATOR_SOURCE}" --arg uid "${catalogsource_uid}" '
        [.items[]?
         | select(any(.metadata.ownerReferences[]?; .kind == "CatalogSource" and .name == $source and ($uid == "" or .uid == $uid)))
         | {name: .metadata.name, created: (.metadata.creationTimestamp // "")}]
        | sort_by(.created) | reverse
      ' || true)"
  if ! jq -e 'type == "array"' >/dev/null 2>&1 <<< "${selected_bundle_configmaps}"; then
    selected_bundle_configmaps='[]'
  fi
  printf '%s\n' "${selected_bundle_configmaps}" > "${root}/selected-bundle-configmaps.json"
  while IFS= read -r bundle_ref; do
    [[ -n "${bundle_ref}" ]] || continue
    if [[ "${jobs_collected}" -ge "${max_jobs}" ]]; then
      echo "bundle-unpack collection capped at ${max_jobs} references" \
        > "${root}/bundle-reference-cap.txt"
      break
    fi
    jobs_collected=$((jobs_collected + 1))
    timeout "${timeout_seconds}" oc -n "${catalog_namespace}" get jobs \
      -l "${job_label}=${bundle_ref}" -o json \
      > "${root}/${bundle_ref}-jobs.json" 2> "${root}/${bundle_ref}-jobs.err" || true
    timeout "${timeout_seconds}" oc -n "${catalog_namespace}" get pods \
      -l "${pod_job_label}=${bundle_ref}" -o json \
      > "${root}/${bundle_ref}-pods.json" 2> "${root}/${bundle_ref}-pods.err" || true
    while IFS= read -r job; do
      [[ -n "${job}" ]] || continue
      if [[ "${job_events_collected}" -ge "${max_jobs}" ]]; then
        echo "bundle-unpack event collection capped at ${max_jobs} Jobs" \
          > "${root}/job-event-cap.txt"
        break
      fi
      job_events_collected=$((job_events_collected + 1))
      timeout "${timeout_seconds}" oc -n "${catalog_namespace}" get events \
        --field-selector="involvedObject.name=${job}" --sort-by='.lastTimestamp' \
        >> "${root}/${bundle_ref}-job-events.txt" 2>&1 || true
    done < <(jq -r '.items[]?.metadata.name // empty' "${root}/${bundle_ref}-jobs.json" 2>/dev/null || true)

    while IFS= read -r pod; do
      [[ -n "${pod}" ]] || continue
      if [[ "${pods_collected}" -ge "${max_pods}" ]]; then
        echo "bundle-unpack log collection capped at ${max_pods} Pods" \
          > "${root}/pod-log-cap.txt"
        break
      fi
      pods_collected=$((pods_collected + 1))
      timeout "${timeout_seconds}" oc -n "${catalog_namespace}" get events \
        --field-selector="involvedObject.name=${pod}" --sort-by='.lastTimestamp' \
        > "${root}/${pod}_events.txt" 2>&1 || true
      containers="$(jq -r --arg pod "${pod}" '
          .items[]?
          | select(.metadata.name == $pod)
          | .spec
          | (.initContainers[]?.name, .containers[]?.name)
        ' "${root}/${bundle_ref}-pods.json" 2>/dev/null | sort -u || true)"
      local containers_collected=0
      while IFS= read -r container; do
        [[ -n "${container}" ]] || continue
        if [[ "${containers_collected}" -ge "${max_containers}" ]]; then
          echo "bundle-unpack log collection capped at ${max_containers} containers for ${pod}" \
            > "${root}/${pod}_container-cap.txt"
          break
        fi
        containers_collected=$((containers_collected + 1))
        timeout "${timeout_seconds}" oc -n "${catalog_namespace}" logs "${pod}" -c "${container}" \
          --tail=2000 > "${root}/${pod}_${container}.log" 2>&1 || true
      done <<< "${containers}"
    done < <(jq -r '.items[]?.metadata.name // empty' "${root}/${bundle_ref}-pods.json" 2>/dev/null || true)
  done < <(jq -r '.[]?.name // empty' "${root}/selected-bundle-configmaps.json" 2>/dev/null || true)

  if [[ "${jobs_collected}" -eq 0 ]]; then
    echo "no bundle ConfigMaps owned by CatalogSource ${QUAY_OPERATOR_SOURCE} were found" \
      > "${root}/no-selected-bundles.txt"
  fi

  return 0
}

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

# Create AWS S3 storage bucket. Names are globally unique; $RANDOM (0-32767)
# collides with leftover quay-tests buckets that use the same quayprowci prefix.
function new_s3_bucket_name() {
  local suffix
  suffix="${NAMESPACE:-ns}-${UNIQUE_HASH:-$(date +%s)}-${RANDOM}-$(date +%s)"
  suffix="$(printf '%s' "${suffix}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9-')"
  printf 'quayprowci-%s\n' "${suffix}"
}

#Create AWS S3 Storage Bucket
QUAY_OPERATOR_CHANNEL="$QUAY_OPERATOR_CHANNEL"
QUAY_OPERATOR_SOURCE="$QUAY_OPERATOR_SOURCE"

QUAY_AWS_ACCESS_KEY=$(cat /var/run/quay-qe-aws-secret/access_key)
QUAY_AWS_SECRET_KEY=$(cat /var/run/quay-qe-aws-secret/secret_key)

export AWS_ACCESS_KEY_ID="${QUAY_AWS_ACCESS_KEY}"
export AWS_SECRET_ACCESS_KEY="${QUAY_AWS_SECRET_KEY}"

mkdir -p /tmp/QUAY_AWS && cd /tmp/QUAY_AWS
cat >>variables.tf <<EOF
variable "region" {
  default = "us-east-2"
}

variable "aws_bucket" {
  default = "quayaws"
}
EOF

cat >>create_aws_bucket.tf <<EOF
provider "aws" {
  region = "us-east-2"
}

resource "aws_s3_bucket" "quayaws" {
  bucket = var.aws_bucket
  force_destroy = true
}

resource "aws_s3_bucket_ownership_controls" "quayaws" {
  bucket = aws_s3_bucket.quayaws.id
  rule {
    object_ownership = "BucketOwnerPreferred"
  }
}

resource "aws_s3_bucket_acl" "quayaws_bucket_acl" {
  depends_on = [aws_s3_bucket_ownership_controls.quayaws]

  bucket = aws_s3_bucket.quayaws.id
  acl    = "private"
}
EOF

terraform init
tf_apply_rc=1
for _ in 1 2 3 4 5; do
  QUAY_AWS_S3_BUCKET="$(new_s3_bucket_name)"
  echo "quay aws s3 bucket name is ${QUAY_AWS_S3_BUCKET}"
  export TF_VAR_aws_bucket="${QUAY_AWS_S3_BUCKET}"
  tf_apply_rc=0
  terraform apply -auto-approve || tf_apply_rc=$?
  if [[ "${tf_apply_rc}" -eq 0 ]]; then
    break
  fi
  echo "terraform apply failed with exit code ${tf_apply_rc}; retrying with a new bucket name" >&2
  terraform destroy -auto-approve || true
done

#Share Terraform Var and Terraform Directory for deprovision on success and failure
echo "${QUAY_AWS_S3_BUCKET}" > ${SHARED_DIR}/QUAY_AWS_S3_BUCKET
tar -cvzf terraform.tgz --exclude=".terraform" *
cp terraform.tgz ${SHARED_DIR}

if [[ "${tf_apply_rc}" -ne 0 ]]; then
  echo "terraform apply failed with exit code ${tf_apply_rc}" >&2
  exit "${tf_apply_rc}"
fi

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
  archive_olm_bundle_unpack_diagnostics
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
FEATURE_PROXY_STORAGE: true
FEATURE_SUPERUSER_CONFIGDUMP: true
FEATURE_UI_V2: true
FEATURE_SUPERUSERS_FULL_ACCESS: true
FEATURE_UI_MODELCARD: true
USERFILES_LOCATION: default
USERFILES_PATH: userfiles/
DISTRIBUTED_STORAGE_DEFAULT_LOCATIONS:
  - default
DISTRIBUTED_STORAGE_PREFERENCE:
  - default
DISTRIBUTED_STORAGE_CONFIG:
  default:
    - S3Storage
    - s3_bucket: $QUAY_AWS_S3_BUCKET
      storage_path: /quay
      s3_access_key: $QUAY_AWS_ACCESS_KEY
      s3_secret_key: $QUAY_AWS_SECRET_KEY
      host: s3.us-east-2.amazonaws.com
      s3_region: us-east-2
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

# Merge order: Mailpit -> OTel -> unmanaged database -> QUAY_EXTRA_CONFIG,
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

# Unmanaged DB fragments from quay-database-intg-* steps. At most one should
# exist; the first match wins.
DATABASE_CONFIG_FRAGMENT=""
for candidate in \
	"${SHARED_DIR}/quay-database-aws-rds-config.yaml" \
	"${SHARED_DIR}/quay-database-azure-postgres-config.yaml"
do
	if [[ -s "${candidate}" ]]; then
		DATABASE_CONFIG_FRAGMENT="${candidate}"
		break
	fi
done
POSTGRES_MANAGED="true"
if [[ -n "${DATABASE_CONFIG_FRAGMENT}" ]]; then
	echo "Merging unmanaged database config fragment ${DATABASE_CONFIG_FRAGMENT} into defaults..."
	merge_config_fragment "${DATABASE_CONFIG_FRAGMENT}"
	POSTGRES_MANAGED="false"
fi

if [[ -n "${QUAY_EXTRA_CONFIG:-}" ]]; then
	echo "Merging extra Quay config into defaults..."
	echo "${QUAY_EXTRA_CONFIG}" >extra_config.yaml
	merge_config_fragment extra_config.yaml
fi

# Strip field-group keys for components this CR keeps managed. The operator
# injects those values; leaving them in configBundleSecret blocks rollout.
# Keep DB_URI / DB_CONNECTION_ARGS when an unmanaged database fragment was
# merged above; otherwise strip them so the operator manages postgres.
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
		.SERVER_HOSTNAME,
		.PREFERRED_URL_SCHEME,
		.EXTERNAL_TLS_TERMINATION
	)
' config.yaml
if [[ "${POSTGRES_MANAGED}" == "true" ]]; then
	yq -i 'del(.DB_URI, .DB_CONNECTION_ARGS)' config.yaml
fi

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

  # The builder images are always the RELATED_IMAGE_COMPONENT_BUILDER{,_QEMU}
  # the Subscription's installed CSV ships, so the builder matches the installed
  # operator. quay-provisioning-builder leaves "from-csv" (kubernetesPodman) or
  # "from-csv-qemu" (kubernetes) for them. No fallback.
  if ! grep -qE '^ *(BUILDER_CONTAINER_IMAGE: from-csv|BUILDER_VM_CONTAINER_IMAGE: from-csv-qemu)$' config.yaml; then
    echo "ERROR: config_builder.yaml has no 'BUILDER_CONTAINER_IMAGE: from-csv' or 'BUILDER_VM_CONTAINER_IMAGE: from-csv-qemu' line to fill" >&2
    QL_INSTALL_STATUS="failed"
    QL_INSTALL_FAILURE="config_builder.yaml has no builder image placeholder"
    exit 1
  fi
  csv_json=$(oc -n quay-enterprise get csv "$CSV" -o json)
  # Prints the unique non-empty values the CSV's deployments set for env var $1.
  function csv_env_values() {
    jq -r --arg name "$1" '[.spec.install.spec.deployments[]?.spec.template.spec.containers[]?.env[]?
        | select(.name == $name) | .value // empty | select(. != "")]
        | unique | .[]' <<<"$csv_json"
  }
  mapfile -t builder_images < <(csv_env_values RELATED_IMAGE_COMPONENT_BUILDER)
  if [[ ${#builder_images[@]} -ne 1 ]]; then
    echo "ERROR: CSV ${CSV} must set exactly one non-empty RELATED_IMAGE_COMPONENT_BUILDER value; got: ${builder_images[*]:-none}" >&2
    QL_INSTALL_STATUS="failed"
    QL_INSTALL_FAILURE="Quay Operator CSV ${CSV} has no unique builder image"
    exit 1
  fi
  echo "Builder image from CSV ${CSV}: ${builder_images[0]}" >&2
  sed -i -E "s|^( *BUILDER_CONTAINER_IMAGE:) from-csv$|\1 ${builder_images[0]}|" config.yaml

  if grep -qE '^ *BUILDER_VM_CONTAINER_IMAGE: from-csv-qemu$' config.yaml; then
    mapfile -t qemu_images < <(csv_env_values RELATED_IMAGE_COMPONENT_BUILDER_QEMU)
    if [[ ${#qemu_images[@]} -ne 1 ]]; then
      echo "ERROR: CSV ${CSV} must set exactly one non-empty RELATED_IMAGE_COMPONENT_BUILDER_QEMU value; got: ${qemu_images[*]:-none}" >&2
      QL_INSTALL_STATUS="failed"
      QL_INSTALL_FAILURE="Quay Operator CSV ${CSV} has no unique builder VM image"
      exit 1
    fi
    QEMU_IMAGE="${qemu_images[0]}"
    echo "Builder VM image from CSV ${CSV}: ${QEMU_IMAGE}" >&2
    sed -i -E "s|^( *BUILDER_VM_CONTAINER_IMAGE:) from-csv-qemu$|\1 ${QEMU_IMAGE}|" config.yaml
  fi

  secret_args=(
    --from-file config.yaml=./config.yaml
    --from-file ssl.cert="${SHARED_DIR}/ssl.cert"
    --from-file ssl.key="${SHARED_DIR}/ssl.key"
    --from-file extra_ca_cert_build_cluster.crt="${SHARED_DIR}/build_cluster.crt"
  )
else
  secret_args=(--from-file config.yaml=./config.yaml)
fi

# configBundleSecret name. The GCP SQL handling (client certs in the bundle
# and the postgresql-client-certs name) returns with the GCP database lane.
CONFIG_BUNDLE_SECRET_NAME="config-bundle-secret"

oc create secret generic -n quay-enterprise "${CONFIG_BUNDLE_SECRET_NAME}" "${secret_args[@]}"

wait_operator_ci_image

echo "Creating Quay registry..." >&2
cat <<EOF | oc apply -f -
apiVersion: quay.redhat.com/v1
kind: QuayRegistry
metadata:
  name: quay
  namespace: quay-enterprise
spec:
  configBundleSecret: ${CONFIG_BUNDLE_SECRET_NAME}
  components:
  - kind: objectstorage
    managed: false
  - kind: monitoring
    managed: false
  - kind: postgres
    managed: ${POSTGRES_MANAGED}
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

# The kubernetes executor's VM has no cluster pull secret or mirror config. It
# logs in to the WORKER_IMAGE registry as QUAY_USERNAME and runs
# WORKER_IMAGE:WORKER_TAG, which quay-provisioning-builder points at a throwaway
# user of this Quay. Create that user, copy the CSV's builder image there, and
# pre-pull the VM image on every worker for IMAGE_PULL_POLICY IfNotPresent.
function prepare_qemu_worker() {
  [[ -n "${QEMU_IMAGE:-}" ]] || return 0
  local executor='.BUILD_MANAGER[1].EXECUTORS[0]' worker host user password
  local cookies response csrf code="" authfile arch src mirrored="" node
  worker="$(yq e "${executor}.WORKER_IMAGE" config.yaml):$(yq e "${executor}.WORKER_TAG" config.yaml)"
  user=$(yq e "${executor}.QUAY_USERNAME" config.yaml)
  password=$(yq e "${executor}.QUAY_PASSWORD" config.yaml)
  host=${worker%%/*}
  if [[ "https://${host}" != "$(cat "${SHARED_DIR}/quayroute")" ]]; then
    echo "ERROR: WORKER_IMAGE host ${host} is not the Quay route $(cat "${SHARED_DIR}/quayroute")" >&2
    return 1
  fi

  # Quay rejects session POSTs without a CSRF token. Retry while the route settles.
  cookies=$(mktemp)
  response=$(mktemp)
  for _ in $(seq 1 12); do
    csrf=$(curl -sk -c "${cookies}" "https://${host}/csrf_token" | jq -r '.csrf_token // empty' || true)
    code=$(jq -n --arg u "${user}" --arg p "${password}" '{username: $u, password: $p, email: ($u + "@example.com")}' |
      curl -sk -o "${response}" -w '%{http_code}' -X POST "https://${host}/api/v1/user/" \
        -b "${cookies}" -H "X-CSRF-Token: ${csrf}" -H 'Content-Type: application/json' --data @- || true)
    [[ "${code}" == "200" ]] && break
    sleep 10
  done
  if [[ "${code}" != "200" ]]; then
    echo "ERROR: creating Quay user ${user} returned HTTP ${code}: $(cat "${response}")" >&2
    return 1
  fi
  rm -f "${cookies}" "${response}"
  echo "Created Quay user ${user} for the builder VM" >&2

  # oc image mirror does not read the cluster's ImageDigestMirrorSets (a nightly
  # CSV's registry.redhat.io/quay digests live on registry.stage.redhat.io), so
  # try each mirror of the image before the image itself.
  authfile=$(mktemp)
  oc -n openshift-config get secret pull-secret -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d |
    jq --arg h "${host}" --arg a "$(printf '%s:%s' "${user}" "${password}" | base64 -w0)" \
      '.auths[$h] = {auth: $a}' >"${authfile}"
  arch=$(oc get nodes -l node-role.kubernetes.io/worker -o jsonpath='{.items[0].status.nodeInfo.architecture}')
  for src in $(oc get imagedigestmirrorset -o json | jq -r --arg img "${builder_images[0]}" '
      .items[].spec.imageDigestMirrors[]? | .source as $s
      | select(($img | startswith($s + "/")) or ($img | startswith($s + "@")))
      | .mirrors[]? + ($img | ltrimstr($s))') "${builder_images[0]}"; do
    if oc image mirror -a "${authfile}" --insecure=true --filter-by-os="linux/${arch}" "${src}" "${worker}"; then
      mirrored="${src}"
      break
    fi
  done
  rm -f "${authfile}"
  if [[ -z "${mirrored}" ]]; then
    echo "ERROR: could not copy ${builder_images[0]} to ${worker}" >&2
    return 1
  fi
  echo "Copied builder image ${mirrored} to ${worker}" >&2

  # The kubeconfig sets no namespace, so without -n oc debug looks up the CI
  # pod's own namespace, which does not exist on this cluster.
  for node in $(oc get nodes -l node-role.kubernetes.io/worker -o jsonpath='{.items[*].metadata.name}'); do
    echo "Pre-pulling ${QEMU_IMAGE} on ${node}" >&2
    oc debug -n default "node/${node}" -- chroot /host podman pull -q --authfile /var/lib/kubelet/config.json "${QEMU_IMAGE}" >&2
  done
}

echo "Waiting for Quay to become ready (timeout: 15m)..." >&2
for i in $(seq 1 90); do
  status="$(oc -n "${QUAY_NS}" get quayregistry quay -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)"
  if [[ "$status" == "True" ]]; then
    echo "Quay is ready (after $((i * 10))s)" >&2
    QL_INSTALL_STATUS="passed"
    oc -n "${QUAY_NS}" get quayregistries -o yaml >"$ARTIFACT_DIR/quayregistries.yaml"
    oc get quayregistry quay -n "${QUAY_NS}" -o jsonpath='{.status.registryEndpoint}' > "$SHARED_DIR"/quayroute || true
    verify_ci_image_deploy
    archive_pod_info
    prepare_qemu_worker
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

