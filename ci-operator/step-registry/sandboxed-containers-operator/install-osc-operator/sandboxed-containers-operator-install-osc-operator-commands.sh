#!/usr/bin/env bash
#
# Install OSC (OpenShift Sandboxed Containers) Operator
#
# This script installs and configures the OSC operator and operands using
# helm charts cloned from OSC_CHARTS_REPO.
# Requires ci/rhdh-e2e-runner base image (provides helm, oc, git, jq).
#
# Environment Variables:
#   OSC_INSTALL                   - "true" to install, "false" to skip (default: false)
#   OSC_NAMESPACE                 - Namespace for operator (default: openshift-sandboxed-containers-operator)
#   CATALOG_SOURCE_IMAGE      - Custom catalog image (optional). A quay.io image
#                               tagged :latest is resolved at runtime to the
#                               newest <X.Y.Z>-<unix_epoch> build tag.
#   OSC_CHARTS_REPO               - Charts repo URL
#   OSC_CHARTS_REF                - Charts git ref (default: main)
#   CREDENTIALS_MODE                 - Credentials mode when peer-pods enabled (default: cco)
#   ENABLEPEERPODS                - "true" to enable peer-pods (default: false)
#   WORKLOAD_TO_TEST              - "kata", "peer-pods", or "coco" (default: kata)
#   RUST_RUNTIME                  - "true" to use the Rust runtime (default: false)
#
# Outputs:
#   Patches osc-config ConfigMap in default namespace to indicate installation complete.
#

set -euo pipefail

#========================================
# Configuration
#========================================

export SHARED_DIR=${SHARED_DIR:-/tmp}
export KUBECONFIG=${KUBECONFIG:-${SHARED_DIR}/kubeconfig}

OSC_INSTALL=${OSC_INSTALL:-false}
OSC_NAMESPACE=${OSC_NAMESPACE:-openshift-sandboxed-containers-operator}
CATALOG_SOURCE_IMAGE=${CATALOG_SOURCE_IMAGE:-}
if [[ -z "${CATALOG_SOURCE_IMAGE}" && -f "${SHARED_DIR}/catalog-source-image" ]]; then
  CATALOG_SOURCE_IMAGE=$(cat "${SHARED_DIR}/catalog-source-image")
fi
# Disconnected runs install from the CatalogSource created from the mirror by
# sandboxed-containers-operator-post-install-isolation-common-mirror-operator,
# which already mirrored the Pre-GA catalog when one was requested.
MIRROR_CATALOG_SOURCE=""
if [[ -f "${SHARED_DIR}/disconnected_catalog_source_name" ]]; then
  MIRROR_CATALOG_SOURCE=$(<"${SHARED_DIR}/disconnected_catalog_source_name")
  CATALOG_SOURCE_IMAGE=""
fi
OSC_CHARTS_REPO=${OSC_CHARTS_REPO:-https://github.com/confidential-devhub/charts.git}
OSC_CHARTS_REF=${OSC_CHARTS_REF:-main}
CREDENTIALS_MODE="${CREDENTIALS_MODE:-cco}"
ENABLEPEERPODS=${ENABLEPEERPODS:-false}
WORKLOAD_TO_TEST=${WORKLOAD_TO_TEST:-kata}
USE_OLMV1=${USE_OLMV1:-false}
OSC_DEV_CATALOG_NAME="osc-operator-dev-catalog"
# Marker that the Konflux mirror sets are applied and that the OLM catalogs
# have settled after the resulting rollout. It is written by
# sandboxed-containers-operator-mirror-konflux, which runs earlier in the pre
# chain, and also tells the helm chart not to recreate the mirror sets with its
# own narrower copy.
KONFLUX_MIRRORS_MARKER="${SHARED_DIR}/konflux-mirrors-applied"

OC_RETRY_COUNT=${OC_RETRY_COUNT:-3}
OC_RETRY_INTERVAL=${OC_RETRY_INTERVAL:-20}

# PodVM image build (peer-pods only). The operator builds the image with the
# osc-podvm-image-creation Job and deletes that Job as soon as it completes or
# fails, so the build logs are snapshotted in the background while KataConfig is
# reconciling.
PODVM_IMAGE_JOB="osc-podvm-image-creation"
PODVM_LOG_FILE="${ARTIFACT_DIR:-${SHARED_DIR}}/podvm-image-creation.log"
PODVM_CAPTURE_INTERVAL=${PODVM_CAPTURE_INTERVAL:-30}
PODVM_CAPTURE_PID=""


# Early exit if installation disabled
if [[ "${OSC_INSTALL}" != "true" ]]; then
  echo ">>> Skipping OSC operator installation (OSC_INSTALL=${OSC_INSTALL})"
  exit 0
fi

# Verify helm is available (pre-installed in base image)
if ! command -v helm &> /dev/null; then
  echo ">>> ERROR: helm not found in base image"
  exit 1
fi

# OLM v1 requires OpenShift 4.22+
if [[ "${USE_OLMV1}" == "true" ]]; then
  OCP_VERSION=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null || echo "")
  OCP_MAJOR=$(echo "${OCP_VERSION}" | cut -d. -f1)
  OCP_MINOR=$(echo "${OCP_VERSION}" | cut -d. -f2)
  if [[ -n "${OCP_MAJOR}" && -n "${OCP_MINOR}" ]] && \
     [[ ${OCP_MAJOR} -lt 4 || ( ${OCP_MAJOR} -eq 4 && ${OCP_MINOR} -lt 22 ) ]]; then
    echo ">>> ERROR: OLM v1 requires OpenShift 4.22 or newer (detected: ${OCP_VERSION})"
    exit 1
  fi
fi

# Show configuration
echo ">>> OSC charts: ${OSC_CHARTS_REPO} (ref: ${OSC_CHARTS_REF})"
echo ">>> Namespace: ${OSC_NAMESPACE}"
echo ">>> Workload: ${WORKLOAD_TO_TEST}"
echo ">>> Peer-pods: ${ENABLEPEERPODS}"
echo ">>> OLM v1: ${USE_OLMV1}"
if [[ -n "${CATALOG_SOURCE_IMAGE}" ]]; then
  echo ">>> Catalog source: ${OSC_DEV_CATALOG_NAME} (image: ${CATALOG_SOURCE_IMAGE})"
else
  echo ">>> Catalog source: redhat-operators (using existing catalog)"
fi
if [[ "${RUST_RUNTIME}" = "true" ]]; then
  echo ">>> Runtime: Rust"
else
  echo ">>> Runtime: Go"
fi

SCRATCH=$(mktemp -d)
cd "${SCRATCH}"

function exit_handler() {
  local exitcode=$?
  set +e
  stop_podvm_log_capture
  rm -rf "${SCRATCH}"

  if [[ ${exitcode} -ne 0 ]]; then
    echo ">>> ERROR: OSC operator installation failed"
    echo ">>> Namespace status:"
    oc get all -n "${OSC_NAMESPACE}" || true
    echo ">>> Operator logs:"
    oc logs -n "${OSC_NAMESPACE}" deployment/controller-manager --tail=50 || true
  fi
}
trap 'exit_handler' EXIT


function retry() {
  "$@" && return 0
  for (( i = 0; i < 9; i++ )); do
    sleep 30
    "$@" && return 0
  done
  return 1
}

function wait_until() {
  local description="$1"
  local timeout_seconds="$2"
  local check_interval="$3"
  local condition_command="$4"
  # Require the condition to hold for this many seconds before declaring
  # success. Protects against conditions that are only transiently true
  # (see wait_for_kataconfig). 0 keeps the check-when-polled behavior of
  # the short waits (existence checks, rollout complete, ...).
  local stability_seconds="${5:-0}"

  local max_iterations=$((timeout_seconds / check_interval))
  local progress_interval=$((60 / check_interval))
  [[ ${progress_interval} -lt 1 ]] && progress_interval=1

  echo ">>> Waiting for ${description} (timeout: ${timeout_seconds}s, interval: ${check_interval}s)..." >&2

  local stable_since=-1
  for (( i = 1; i <= max_iterations; i++ )); do
    if eval "${condition_command}" 2>/dev/null; then
      if (( stability_seconds == 0 )); then
        echo ">>> ${description} - SUCCESS (after $((i * check_interval))s)" >&2
        return 0
      fi
      if (( stable_since < 0 )); then
        stable_since=${SECONDS}
        echo ">>> ${description} - condition met, confirming it holds for ${stability_seconds}s..." >&2
      elif (( SECONDS - stable_since >= stability_seconds )); then
        echo ">>> ${description} - SUCCESS (condition held for ${stability_seconds}s)" >&2
        return 0
      fi
    elif (( stable_since >= 0 )); then
      # The condition was met and then lost: it was a passing window, not a
      # settled state. Start over.
      echo ">>> ${description} - condition was met but did not hold, waiting again..." >&2
      stable_since=-1
    fi

    if [[ $((i % progress_interval)) -eq 0 ]]; then
      if (( stable_since >= 0 )); then
        echo ">>> ${description} - condition holding, $((SECONDS - stable_since))s/${stability_seconds}s confirmed..." >&2
      else
        echo ">>> Still waiting for ${description} (${i}/${max_iterations}, $((i * check_interval))s elapsed)..." >&2
      fi
    fi

    [[ ${i} -lt ${max_iterations} ]] && sleep "${check_interval}"
  done

  echo ">>> ERROR: ${description} - TIMEOUT after ${timeout_seconds}s" >&2
  return 1
}

# Dump the cluster state needed to diagnose an OLM resolution stall, where a
# CatalogSource reports READY and its gRPC endpoint then refuses connections.
# Catalog pod age and restart counts show whether the pod was replaced; node and
# MachineConfigPool state shows whether a rollout drained it; the catalog-operator
# log shows what the resolver itself hit.
function dump_olm_diagnostics() {
  echo ">>> CatalogSources in openshift-marketplace:" >&2
  oc get catalogsource -n openshift-marketplace -o wide || true
  oc get catalogsource -n openshift-marketplace -o yaml || true
  echo ">>> Catalog pods in openshift-marketplace:" >&2
  oc get pods -n openshift-marketplace -o wide || true
  oc describe pods -n openshift-marketplace -l olm.catalogSource | tail -120 || true
  echo ">>> Recent events in openshift-marketplace:" >&2
  oc get events -n openshift-marketplace --sort-by=.lastTimestamp | tail -50 || true
  echo ">>> MachineConfigPools:" >&2
  oc get mcp || true
  echo ">>> Nodes:" >&2
  oc get nodes || true
  echo ">>> OLM catalog-operator log:" >&2
  oc logs -n openshift-operator-lifecycle-manager deploy/catalog-operator --tail=200 || true
}


# Usage: oc_with_retry [--retries N] [--interval S] command [args...]
function oc_with_retry() {
  local max_attempts=${OC_RETRY_COUNT}
  local interval=${OC_RETRY_INTERVAL}
  while [[ "$1" == --* ]]; do
    case "$1" in
      --retries)  max_attempts="$2"; shift 2 ;;
      --interval) interval="$2"; shift 2 ;;
      *) break ;;
    esac
  done
  local err_file
  err_file=$(mktemp)
  for (( attempt = 1; attempt <= max_attempts; attempt++ )); do
    if "$@" 2>"${err_file}"; then
      rm -f "${err_file}"
      return 0
    fi

    local err_output
    err_output=$(cat "${err_file}")

    if echo "${err_output}" | grep -qiE 'Unable to connect|connection refused|dial tcp|i/o timeout|EOF|network is unreachable|TLS handshake timeout'; then
      echo ">>> Connection error (attempt ${attempt}/${max_attempts}): ${err_output}" >&2
      [[ ${attempt} -lt ${max_attempts} ]] && sleep "${interval}" && continue
      rm -f "${err_file}"
      echo ">>> ERROR: Cannot reach cluster after ${max_attempts} attempts" >&2
      return 1
    fi

    rm -f "${err_file}"
    local safe_cmd
    safe_cmd=$(echo "$*" | sed -E 's/(--from-literal=[^ =]+=)[^ ]*/\1<REDACTED>/g')
    echo ">>> ERROR: Command failed: ${safe_cmd}" >&2
    echo "${err_output}" >&2
    return 1
  done
}

function mirror_konflux() {
  echo ">>> Create mirror for konflux images"
  oc_with_retry oc apply -f "https://raw.githubusercontent.com/openshift/sandboxed-containers-operator/refs/heads/devel/.tekton/images-mirror-set.yaml"
  oc_with_retry oc apply -f "https://raw.githubusercontent.com/openshift/trustee-fbc/refs/heads/main/.tekton/images-mirror-set.yaml"

  echo ">>> Waiting for MachineConfigPools to begin updating..."
  sleep 30

  if ! wait_until "all MachineConfigPools updated" 1800 30 \
    "oc wait mcp --all --for=condition=Updated --timeout=0s 2>/dev/null"; then
    echo ">>> ERROR: MachineConfigPools did not settle after 30 minutes"
    oc get mcp || true
    return 1
  fi

  touch "${KONFLUX_MIRRORS_MARKER}"
}

# Resolve the newest immutable "<X.Y.Z>-<unix_epoch>" release tag of a Quay
# repository. The Quay tag API lists tags newest-first, so the first regex
# match in page order is the newest release build.
# Args: $1 - repository path on quay.io (e.g. redhat-user-workloads/ose-osc-tenant/osc-test-fbc-v1-14)
# Echoes: the newest matching tag, or "latest" as a fallback when none is found.
function latest_catsrc_image_tag() {
    local quay_repo="$1"
    local api_url="https://quay.io/api/v1/repository/${quay_repo}/tag/"
    local page=1
    local max_pages=20

    while [ "$page" -le "$max_pages" ]; do
        local resp
        resp=$(curl -sf --max-time 30 "${api_url}?limit=100&page=${page}&onlyActiveTags=true") || resp=""

        if [ -z "$resp" ] || ! jq -e '.tags | length > 0' <<< "$resp" >/dev/null 2>&1; then
            break
        fi

        local first_match
        first_match=$(echo "$resp" | \
            jq -r '.tags[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+-[0-9]+$")) | .name' | head -1)

        if [ -n "$first_match" ]; then
            echo "$first_match"
            return 0
        fi

        ((page++))
    done

    if [ "$page" -gt "$max_pages" ]; then
        echo "ERROR: Hit max_pages ($max_pages) limit while searching for tags." >&2
    fi

    echo "WARNING: No X.Y.Z-unix_epoch tag found, using :latest" >&2
    echo "latest"
}

function setup_catalog_source() {
  if [[ -z "${CATALOG_SOURCE_IMAGE}" ]]; then
    echo ">>> No CATALOG_SOURCE_IMAGE set, using existing redhat-operators catalog"
    return 0
  fi

  echo ">>> Setting up catalog source image for Pre-GA install"

  # sandboxed-containers-operator-mirror-konflux applies the mirror sets and
  # waits for the rollout and for OLM to settle before this step runs. Applying
  # them here as well would roll the nodes a second time and put the
  # Subscription back in the cold-catalog window that step exists to avoid.
  if [[ -f "${KONFLUX_MIRRORS_MARKER}" ]]; then
    echo ">>> Konflux mirror sets already applied by sandboxed-containers-operator-mirror-konflux"
  else
    mirror_konflux
  fi

  # Resolve a floating :latest tag to the newest immutable <X.Y.Z>-<unix_epoch>
  # build tag of whatever quay.io repository is configured, so the exact catalog
  # tested is recorded (catalog-source-image.env) and reproducible. Works for
  # any quay.io repository (e.g. the per-release osc-test-fbc-vN-M catalogs).
  # Digest references, specific tags and non-quay.io images are used as-is.
  if [[ "${CATALOG_SOURCE_IMAGE}" =~ ^quay\.io/([^@]+):latest$ ]]; then
    local catsrc_repo_path="${BASH_REMATCH[1]}"
    local catsrc_image_tag
    catsrc_image_tag=$(latest_catsrc_image_tag "${catsrc_repo_path}")
    CATALOG_SOURCE_IMAGE="quay.io/${catsrc_repo_path}:${catsrc_image_tag}"
    echo ">>> Resolved :latest to tag: ${catsrc_image_tag}"
  else
    echo ">>> Using provided catalog image: ${CATALOG_SOURCE_IMAGE}"
  fi

  echo "CATALOG_SOURCE_IMAGE=${CATALOG_SOURCE_IMAGE}" > "${SHARED_DIR}/catalog-source-image.env"
  echo ">>> Saved resolved CATALOG_SOURCE_IMAGE to ${SHARED_DIR}/catalog-source-image.env"
  echo ">>> Helm chart will create CatalogSource ${OSC_DEV_CATALOG_NAME} with this image"

  # Update osc-config ConfigMap with the chart's catalog name
  if oc get configmap osc-config -n default &>/dev/null; then
    oc_with_retry oc patch configmap osc-config -n default --type merge \
      -p "{\"data\":{\"catalogsourcename\":\"${OSC_DEV_CATALOG_NAME}\"}}"
    echo ">>> Patched osc-config with catalogsourcename=${OSC_DEV_CATALOG_NAME}"
  fi
}

function fetch_osc_charts() {
  local charts_dir="${SCRATCH}/charts"

  echo ">>> Fetching OSC charts from: ${OSC_CHARTS_REPO} (ref: ${OSC_CHARTS_REF})" >&2

  rm -rf "${charts_dir}"
  git init --quiet "${charts_dir}"
  git -C "${charts_dir}" remote add origin "${OSC_CHARTS_REPO}"
  if ! git -C "${charts_dir}" fetch --depth 1 origin "${OSC_CHARTS_REF}"; then
    echo ">>> ERROR: Failed to fetch ${OSC_CHARTS_REF} from charts repository" >&2
    return 1
  fi
  git -C "${charts_dir}" checkout --quiet FETCH_HEAD

  echo ">>> Charts fetched" >&2
  local result_dir
  if [[ -d "${charts_dir}/charts" ]]; then
    result_dir="${charts_dir}/charts"
  else
    result_dir="${charts_dir}"
  fi

  echo "${result_dir}"
}

function get_cloud_provider() {
  local provider
  provider=$(oc_with_retry oc get infrastructure/cluster -o jsonpath='{.status.platformStatus.type}') || return 1
  provider=$(echo "${provider}" | tr '[:upper:]' '[:lower:]')
  if [[ -z "${provider}" ]]; then
    echo ">>> ERROR: could not determine cluster platform type" >&2
    return 1
  fi
  if [[ "${provider}" == "none" ]]; then
    provider="libvirt"
  fi
  echo "${provider}"
}

function render_osc_operator_chart() {
  local charts_dir="$1"
  local operator_chart="${charts_dir}/osc-operator"

  if [[ ! -d "${operator_chart}" ]]; then
    echo ">>> ERROR: Operator chart not found at ${operator_chart}" >&2
    return 1
  fi

  echo ">>> Rendering osc-operator chart from: ${operator_chart}" >&2

  local helm_args=(
    "osc-operator"
    "${operator_chart}"
    "--namespace" "${OSC_NAMESPACE}"
    "--set" "namespaceOverride=${OSC_NAMESPACE}"
  )

  # The chart ships an ImageTagMirrorSet/ImageDigestMirrorSet of its own, named
  # "osc-registry" just like the one mirror_konflux applied from the operator
  # repository. Letting the chart create it would overwrite the authoritative
  # set with a narrower copy that covers neither the per-release osc-*-vN-M
  # repositories nor every component, breaking digest pulls for the bundle and
  # operands. Keep the mirrors already on the cluster.
  if [[ -f "${KONFLUX_MIRRORS_MARKER}" ]]; then
    helm_args+=("--set" "dev.createMirrorSets=false")
    echo ">>> Helm: dev.createMirrorSets=false (konflux mirror sets already applied)" >&2
  fi

  if [[ "${CATALOG_SOURCE_NAME}" == "redhat-operators" ]]; then
    helm_args+=("--set" "dev.enabled=false")
    echo ">>> Helm: dev.enabled=false (GA redhat-operators catalog)" >&2
  elif [[ -n "${CATALOG_SOURCE_IMAGE}" ]]; then
    helm_args+=("--set" "dev.enabled=true" "--set" "dev.image=${CATALOG_SOURCE_IMAGE}")
    echo ">>> Helm: dev.enabled=true, dev.image=${CATALOG_SOURCE_IMAGE}" >&2
  else
    helm_args+=("--set" "dev.enabled=false")
  fi

  if [[ "${CREDENTIALS_MODE}" == "sts" ]]; then
    local provider
    provider=$(get_cloud_provider)

    case "${provider}" in
      azure)
        local client_id tenant_id subscription_id
        client_id=$(oc_with_retry oc get configmap osc-identity -n default -o jsonpath='{.data.clientId}')
        tenant_id=$(oc_with_retry oc get configmap osc-identity -n default -o jsonpath='{.data.tenantId}')
        subscription_id=$(oc_with_retry oc get configmap osc-identity -n default -o jsonpath='{.data.subscriptionId}')

        if [[ -z "${client_id}" || -z "${tenant_id}" || -z "${subscription_id}" ]]; then
          echo ">>> ERROR: osc-identity ConfigMap missing required fields" >&2
          return 1
        fi

        helm_args+=("--set-json" "subscription.config.env=[{\"name\":\"CLIENTID\",\"value\":\"${client_id}\"},{\"name\":\"TENANTID\",\"value\":\"${tenant_id}\"},{\"name\":\"SUBSCRIPTIONID\",\"value\":\"${subscription_id}\"}]")
        echo ">>> Helm: STS/Azure subscription env vars injected (CLIENTID=${client_id})" >&2
        ;;
      aws)
        if [[ ! -s "${SHARED_DIR}/osc-irsa-role-arn" ]]; then
          echo ">>> ERROR: ${SHARED_DIR}/osc-irsa-role-arn not found" >&2
          return 1
        fi

        local role_arn
        role_arn=$(cat "${SHARED_DIR}/osc-irsa-role-arn")

        helm_args+=("--set-json" "subscription.config.env=[{\"name\":\"ROLEARN\",\"value\":\"${role_arn}\"}]")
        echo ">>> Helm: STS/AWS subscription env vars injected (ROLEARN=${role_arn})" >&2
        ;;
      *)
        echo ">>> WARNING: STS mode not implemented for provider: ${provider}" >&2
        ;;
    esac
  fi

  if [[ "${USE_OLMV1}" == "true" ]]; then
    if [[ -z "${CATALOG_SOURCE_IMAGE}" ]]; then
      echo ">>> ERROR: USE_OLMV1=true requires CATALOG_SOURCE_IMAGE to be set" >&2
      return 1
    fi
    helm_args+=("--set" "olmv1.enabled=true" "--set" "dev.enabled=true" "--set" "dev.image=${CATALOG_SOURCE_IMAGE}")
    helm_args+=("--api-versions" "olm.operatorframework.io/v1/ClusterExtension" "--api-versions" "olm.operatorframework.io/v1/ClusterCatalog")
    echo ">>> Helm: olmv1.enabled=true, dev.image=${CATALOG_SOURCE_IMAGE}" >&2
  fi

  local helm_output
  if ! helm_output=$(helm template "${helm_args[@]}"); then
    echo ">>> ERROR: helm template failed" >&2
    return 1
  fi

  echo "$helm_output"
}

function render_osc_operands_chart() {
  local charts_dir="$1"
  local operands_chart="${charts_dir}/osc-operands"

  if [[ ! -d "${operands_chart}" ]]; then
    echo ">>> ERROR: Operands chart not found at ${operands_chart}" >&2
    return 1
  fi

  echo ">>> Rendering osc-operands chart from: ${operands_chart}" >&2

  local helm_args=(
    "osc-operands"
    "${operands_chart}"
    "--namespace" "${OSC_NAMESPACE}"
    "--set" "namespaceOverride=${OSC_NAMESPACE}"
  )

  # openshift-tests-private expects kataconfig named "example-kataconfig"
  helm_args+=("--set" "kataconfig.name=example-kataconfig")

  # Workload-specific settings
  if [[ "${WORKLOAD_TO_TEST}" == "coco" ]]; then
    helm_args+=("--set" "confidential.enabled=true")
    echo ">>> Helm: confidential.enabled=true" >&2
  else
    helm_args+=("--set" "confidential.enabled=false")
  fi

  if [[ "${ENABLEPEERPODS}" == "true" ]]; then
    helm_args+=("--set" "peerpods.enabled=true")

    local provider
    provider=$(get_cloud_provider)
    helm_args+=("--set" "peerpods.provider=${provider}")
    echo ">>> Helm: peerpods.enabled=true, provider=${provider}" >&2

    # Generate SSH keys via the chart's Makefile (ed25519, into files/ for .Files.Get)
    make -C "${operands_chart}" ssh-keys >&2

    # Read cloud config from peerpods-param-cm (created by peerpods-param-cm step)
    local cm_data
    cm_data=$(oc get configmap peerpods-param-cm -n default -o json 2>/dev/null || echo "")
    if [[ -n "${cm_data}" ]]; then
      echo ">>> Reading cloud config from peerpods-param-cm" >&2

      # Extract common values
      local vxlan_port proxy_timeout
      vxlan_port=$(echo "${cm_data}" | jq -r '.data.VXLAN_PORT // ""')
      proxy_timeout=$(echo "${cm_data}" | jq -r '.data.PROXY_TIMEOUT // ""')
      [[ -n "${vxlan_port}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.all.VXLAN_PORT=${vxlan_port}")
      [[ -n "${proxy_timeout}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.all.PROXY_TIMEOUT=${proxy_timeout}")

      case "${provider}" in
        azure)
          local azure_subnet_id azure_nsg_id azure_resource_group azure_region azure_instance_size azure_instance_sizes
          azure_subnet_id=$(echo "${cm_data}" | jq -r '.data.AZURE_SUBNET_ID // ""')
          azure_nsg_id=$(echo "${cm_data}" | jq -r '.data.AZURE_NSG_ID // ""')
          azure_resource_group=$(echo "${cm_data}" | jq -r '.data.AZURE_RESOURCE_GROUP // ""')
          azure_region=$(echo "${cm_data}" | jq -r '.data.AZURE_REGION // ""')
          azure_instance_size=$(echo "${cm_data}" | jq -r '.data.AZURE_INSTANCE_SIZE // ""')
          azure_instance_sizes=$(echo "${cm_data}" | jq -r '.data.AZURE_INSTANCE_SIZES // ""')
          [[ -n "${azure_subnet_id}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.azure.AZURE_SUBNET_ID=${azure_subnet_id}")
          [[ -n "${azure_nsg_id}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.azure.AZURE_NSG_ID=${azure_nsg_id}")
          [[ -n "${azure_resource_group}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.azure.AZURE_RESOURCE_GROUP=${azure_resource_group}")
          [[ -n "${azure_region}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.azure.AZURE_REGION=${azure_region}")
          [[ -n "${azure_instance_size}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.azure.AZURE_INSTANCE_SIZE=${azure_instance_size}")
          # Escape commas so helm --set-string treats the list as one value.
          [[ -n "${azure_instance_sizes}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.azure.AZURE_INSTANCE_SIZES=${azure_instance_sizes//,/\\,}") || true
          ;;
        aws)
          local aws_region aws_subnet_id aws_vpc_id aws_sg_ids podvm_instance_type podvm_instance_types
          aws_region=$(echo "${cm_data}" | jq -r '.data.AWS_REGION // ""')
          aws_subnet_id=$(echo "${cm_data}" | jq -r '.data.AWS_SUBNET_ID // ""')
          aws_vpc_id=$(echo "${cm_data}" | jq -r '.data.AWS_VPC_ID // ""')
          aws_sg_ids=$(echo "${cm_data}" | jq -r '.data.AWS_SG_IDS // ""')
          podvm_instance_type=$(echo "${cm_data}" | jq -r '.data.PODVM_INSTANCE_TYPE // ""')
          podvm_instance_types=$(echo "${cm_data}" | jq -r '.data.PODVM_INSTANCE_TYPES // ""')
          [[ -n "${aws_region}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.aws.AWS_REGION=${aws_region}")
          [[ -n "${aws_subnet_id}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.aws.AWS_SUBNET_ID=${aws_subnet_id}")
          [[ -n "${aws_vpc_id}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.aws.AWS_VPC_ID=${aws_vpc_id}")
          # Escape commas so helm --set-string treats multiple SG IDs as one value.
          [[ -n "${aws_sg_ids}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.aws.AWS_SG_IDS=${aws_sg_ids//,/\\,}") || true
          [[ -n "${podvm_instance_type}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.aws.PODVM_INSTANCE_TYPE=${podvm_instance_type}")
          # Escape commas so helm --set-string treats the list as one value.
          [[ -n "${podvm_instance_types}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.aws.PODVM_INSTANCE_TYPES=${podvm_instance_types//,/\\,}") || true
          ;;
        gcp)
          local gcp_project_id gcp_zone gcp_network gcp_machine_type
          gcp_project_id=$(echo "${cm_data}" | jq -r '.data.GCP_PROJECT_ID // ""')
          gcp_zone=$(echo "${cm_data}" | jq -r '.data.GCP_ZONE // ""')
          gcp_network=$(echo "${cm_data}" | jq -r '.data.GCP_NETWORK // ""')
          gcp_machine_type=$(echo "${cm_data}" | jq -r '.data.GCP_MACHINE_TYPE // ""')
          [[ -n "${gcp_project_id}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.gcp.GCP_PROJECT_ID=${gcp_project_id}")
          [[ -n "${gcp_zone}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.gcp.GCP_ZONE=${gcp_zone}")
          [[ -n "${gcp_network}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.gcp.GCP_NETWORK=${gcp_network}")
          [[ -n "${gcp_machine_type}" ]] && helm_args+=("--set-string" "peerpods.providersConfigs.gcp.GCP_MACHINE_TYPE=${gcp_machine_type}") || true
          ;;
      esac
    else
      echo ">>> WARNING: peerpods-param-cm not found in default namespace" >&2
    fi
  else
    helm_args+=("--set" "peerpods.enabled=false")
  fi

  local helm_output
  if ! helm_output=$(helm template "${helm_args[@]}"); then
    echo ">>> ERROR: helm template failed" >&2
    return 1
  fi

  echo "$helm_output"
}

function setup_sts_secrets() {
  if [[ "${CREDENTIALS_MODE}" != "sts" ]]; then
    return 0
  fi

  local provider
  provider=$(get_cloud_provider)

  if [[ "${provider}" == "aws" ]] && [[ -s "${SHARED_DIR}/osc-irsa-role-arn" ]]; then
    local role_arn
    role_arn=$(cat "${SHARED_DIR}/osc-irsa-role-arn")

    echo ">>> Creating peer-pods-image-creation-secret with IRSA credentials"
    oc_with_retry oc create secret generic peer-pods-image-creation-secret \
      --from-literal=AWS_ROLE_ARN="${role_arn}" \
      --from-literal=AWS_WEB_IDENTITY_TOKEN_FILE="/var/run/secrets/openshift/serviceaccount/token" \
      -n "${OSC_NAMESPACE}"
  fi
}

function install_osc_operator() {
  local charts_dir="$1"

  echo ">>> Installing OSC operator"

  echo ">>> Creating namespace ${OSC_NAMESPACE}"
  oc create namespace "${OSC_NAMESPACE}" 2>/dev/null || true

  setup_sts_secrets

  local operator_yaml="${SCRATCH}/operator-manifests.yaml"
  if ! render_osc_operator_chart "${charts_dir}" > "${operator_yaml}"; then
    echo ">>> ERROR: Failed to render operator chart"
    return 1
  fi

  if [[ -n "${MIRROR_CATALOG_SOURCE}" ]]; then
    echo ">>> Disconnected: subscribing from CatalogSource ${MIRROR_CATALOG_SOURCE}"
    sed -i "s/^\(\s*source:\s*\)redhat-operators\s*$/\1${MIRROR_CATALOG_SOURCE}/" "${operator_yaml}"
  fi

  echo ">>> Rendered operator objects:"
  oc apply -f "${operator_yaml}" --dry-run=client -o name || true

  oc_with_retry oc apply -f "${operator_yaml}"

  # The helm chart creates osc-operator-dev-catalog unconditionally regardless of dev.enabled
  # (helm chart bug). Delete the invalid dev catalog when using a GA or mirrored catalog.
  if [[ "${CATALOG_SOURCE_NAME}" == "redhat-operators" || -n "${MIRROR_CATALOG_SOURCE}" ]]; then
    echo ">>> redhat-operators catalog in use; deleting spurious ${OSC_DEV_CATALOG_NAME} CatalogSource (helm chart bug)"
    oc delete catalogsource "${OSC_DEV_CATALOG_NAME}" -n openshift-marketplace --ignore-not-found=true || true
  fi
}

function wait_for_operator_olmv0() {
  # Wait only for the dev CatalogSource created by this step. GA and disconnected
  # installs use existing catalogs; the mirror step waits for its own catalog.
  if [[ -n "${CATALOG_SOURCE_IMAGE}" && "${CATALOG_SOURCE_NAME}" != "redhat-operators" && -z "${MIRROR_CATALOG_SOURCE}" ]]; then
    if ! wait_until "CatalogSource ${OSC_DEV_CATALOG_NAME} READY" 600 5 \
      "[[ \"\$(oc get catalogsource -n openshift-marketplace '${OSC_DEV_CATALOG_NAME}' -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null)\" == \"READY\" ]]"; then
      oc describe catalogsource -n openshift-marketplace "${OSC_DEV_CATALOG_NAME}" || true
      dump_olm_diagnostics
      return 1
    fi
  fi

  # Stage 2: Wait for Subscription to reference an InstallPlan (300s)
  if ! wait_until "Subscription to reference InstallPlan" 300 5 \
    "oc get subscription -n '${OSC_NAMESPACE}' sandboxed-containers-operator -o jsonpath='{.status.installplan.name}' 2>/dev/null | grep -q '^install-'"; then
    echo ">>> ERROR: Subscription has no InstallPlan reference" >&2
    oc get subscription -n "${OSC_NAMESPACE}" sandboxed-containers-operator -o yaml || true
    dump_olm_diagnostics
    return 1
  fi

  local installplan_ref
  installplan_ref=$(oc get subscription -n "${OSC_NAMESPACE}" sandboxed-containers-operator -o jsonpath='{.status.installplan.name}' 2>/dev/null || echo "")
  echo ">>> InstallPlan: ${installplan_ref}"

  # Stage 3: Wait for InstallPlan to be Complete (300s)
  if ! wait_until "InstallPlan ${installplan_ref} Complete" 300 5 \
    "[[ \"\$(oc get installplan -n '${OSC_NAMESPACE}' '${installplan_ref}' -o jsonpath='{.status.phase}' 2>/dev/null)\" == \"Complete\" ]]"; then
    oc get installplan -n "${OSC_NAMESPACE}" "${installplan_ref}" -o yaml || true
    return 1
  fi

  # Stage 4: Wait for CSV to be Succeeded (600s)
  if ! wait_until "CSV Succeeded" 600 5 \
    "[[ \"\$(oc get csv -n '${OSC_NAMESPACE}' -o jsonpath='{.items[0].status.phase}' 2>/dev/null)\" == \"Succeeded\" ]]"; then
    oc get csv -n "${OSC_NAMESPACE}" -o yaml || true
    return 1
  fi

  local csv_name
  csv_name=$(oc get csv -n "${OSC_NAMESPACE}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  echo ">>> CSV ${csv_name} is Succeeded"
}

function wait_for_operator_olmv1() {
  # Stage 1: Wait for ClusterCatalog to be Serving (300s)
  if ! wait_until "ClusterCatalog ${OSC_DEV_CATALOG_NAME} Serving" 300 10 \
    "[[ \"\$(oc get clustercatalog '${OSC_DEV_CATALOG_NAME}' -o jsonpath='{.status.conditions[?(@.type==\"Serving\")].status}' 2>/dev/null)\" == \"True\" ]]"; then
    echo ">>> ERROR: ClusterCatalog ${OSC_DEV_CATALOG_NAME} not ready" >&2
    oc get clustercatalog "${OSC_DEV_CATALOG_NAME}" -o yaml || true
    return 1
  fi

  # Stage 2: Wait for ClusterExtension Installed (600s)
  if ! wait_until "ClusterExtension sandboxed-containers Installed" 600 10 \
    "[[ \"\$(oc get clusterextension sandboxed-containers -o jsonpath='{.status.conditions[?(@.type==\"Installed\")].status}' 2>/dev/null)\" == \"True\" ]]"; then
    echo ">>> ERROR: ClusterExtension not installed" >&2
    oc get clusterextension sandboxed-containers -o yaml || true
    return 1
  fi
}

function wait_for_operator() {
  if [[ "${USE_OLMV1}" == "true" ]]; then
    wait_for_operator_olmv1
  else
    wait_for_operator_olmv0
  fi

  # Stage 5: Wait for controller-manager Deployment to be Available (900s)
  if ! wait_until "controller-manager deployment Available" 900 5 \
    "oc get deployment -n '${OSC_NAMESPACE}' controller-manager -o jsonpath='{.status.conditions[?(@.type==\"Available\")].status}' 2>/dev/null | grep -q 'True'"; then
    oc get deployment -n "${OSC_NAMESPACE}" || true
    oc get pods -n "${OSC_NAMESPACE}" || true
    return 1
  fi

  # Stage 6: Wait for controller-manager rollout to complete (900s)
  if ! wait_until "controller-manager rollout complete" 900 5 \
    "oc rollout status deployment/controller-manager -n '${OSC_NAMESPACE}' --timeout=0 2>/dev/null | grep -q 'successfully rolled out'"; then
    oc get pods -n "${OSC_NAMESPACE}" || true
    oc describe deployment -n "${OSC_NAMESPACE}" controller-manager | tail -30 || true
    return 1
  fi

  oc get pods -n "${OSC_NAMESPACE}" || true
  echo ">>> OSC operator installation complete"
}

function install_osc_operands() {
  local charts_dir="$1"

  echo ">>> Installing OSC operands (workload: ${WORKLOAD_TO_TEST}, peerpods: ${ENABLEPEERPODS})"

  local operands_yaml="${SCRATCH}/operands-manifests.yaml"
  if ! render_osc_operands_chart "${charts_dir}" > "${operands_yaml}"; then
    echo ">>> ERROR: Failed to render operands chart"
    return 1
  fi

  echo ">>> Rendered operands objects:"
  oc apply -f "${operands_yaml}" --dry-run=client -o name || true

  oc_with_retry oc apply -f "${operands_yaml}"
}

function create_peer_pods_secret() {
  echo ">>> Creating peer-pods-secret in ${OSC_NAMESPACE}"

  # Check if secret already exists
  if oc get secret peer-pods-secret -n "${OSC_NAMESPACE}" &>/dev/null; then
    echo ">>> peer-pods-secret already exists, skipping"
    return 0
  fi

  case "${CREDENTIALS_MODE}" in
    cco)
      echo ">>> Identity mode: cco (Cloud Credential Operator handles credentials)"
      return 0
      ;;
    sts)
      echo ">>> Identity mode: sts (workload identity - peer-pods-secret not needed)"
      return 0
      ;;
    manual|*)
      echo ">>> Identity mode: manual (copying credentials from peerpods-param-secret)"
      ;;
  esac

  # Read peerpods-param-secret from default namespace
  if ! oc get secret peerpods-param-secret -n default &>/dev/null; then
    echo ">>> WARNING: peerpods-param-secret not found in default namespace"
    return 0
  fi

  local provider
  provider=$(get_cloud_provider)

  case "${provider}" in
    azure)
      # Extract Azure service principal credentials
      local sp_json
      sp_json=$(oc get secret peerpods-param-secret -n default -o jsonpath='{.data.osServicePrincipal\.json}' 2>/dev/null || echo "")
      if [[ -z "${sp_json}" ]]; then
        # Try auth.json format
        sp_json=$(oc get secret peerpods-param-secret -n default -o jsonpath='{.data.auth\.json}' 2>/dev/null || echo "")
      fi

      if [[ -n "${sp_json}" ]]; then
        local decoded
        decoded=$(echo "${sp_json}" | base64 -d)
        local client_id client_secret tenant_id
        client_id=$(echo "${decoded}" | jq -r '.clientId // .azure.azure_client_id // ""')
        client_secret=$(echo "${decoded}" | jq -r '.clientSecret // .azure.azure_client_secret // ""')
        tenant_id=$(echo "${decoded}" | jq -r '.tenantId // .azure.azure_tenant_id // ""')

        local subscription_id
        subscription_id=$(oc get secret azure-credentials -n kube-system -o jsonpath='{.data.azure_subscription_id}' 2>/dev/null | base64 -d || echo "")

        set +x
        oc_with_retry oc create secret generic peer-pods-secret \
          -n "${OSC_NAMESPACE}" \
          --from-literal="AZURE_CLIENT_ID=${client_id}" \
          --from-literal="AZURE_CLIENT_SECRET=${client_secret}" \
          --from-literal="AZURE_TENANT_ID=${tenant_id}" \
          --from-literal="AZURE_SUBSCRIPTION_ID=${subscription_id}"
      else
        echo ">>> WARNING: Could not extract Azure credentials from peerpods-param-secret"
      fi
      ;;
    aws)
      # Extract AWS credentials
      local auth_json
      auth_json=$(oc get secret peerpods-param-secret -n default -o jsonpath='{.data.auth\.json}' 2>/dev/null || echo "")
      if [[ -n "${auth_json}" ]]; then
        echo "${auth_json}" | base64 -d > "${SCRATCH}/auth.json"
        oc_with_retry oc create secret generic peer-pods-secret \
          -n "${OSC_NAMESPACE}" \
          --from-file="${SCRATCH}/auth.json"
        rm -f "${SCRATCH}/auth.json"
      else
        echo ">>> WARNING: Could not extract AWS credentials from peerpods-param-secret"
      fi
      ;;
    *)
      echo ">>> WARNING: peer-pods-secret creation not implemented for provider: ${provider}"
      ;;
  esac
}

#========================================
# PodVM Image Build Logs (peer-pods)
#========================================

# Keep a copy of the image build logs: the operator deletes the Job (and with it
# the pod and its logs) as soon as the build completes or fails.
function capture_podvm_logs() {
  oc get job "${PODVM_IMAGE_JOB}" -n "${OSC_NAMESPACE}" &>/dev/null || return 0

  if oc logs "job/${PODVM_IMAGE_JOB}" -n "${OSC_NAMESPACE}" --all-containers --timestamps \
      > "${PODVM_LOG_FILE}.tmp" 2>/dev/null; then
    mv "${PODVM_LOG_FILE}.tmp" "${PODVM_LOG_FILE}"
  else
    rm -f "${PODVM_LOG_FILE}.tmp"
  fi
}

# Snapshot the image build logs in the background while KataConfig reconciles.
function start_podvm_log_capture() {
  [[ "${ENABLEPEERPODS}" == "true" ]] || return 0

  (
    set +e
    while true; do
      capture_podvm_logs
      sleep "${PODVM_CAPTURE_INTERVAL}"
    done
  ) &
  PODVM_CAPTURE_PID=$!
}

function stop_podvm_log_capture() {
  [[ -n "${PODVM_CAPTURE_PID}" ]] || return 0

  kill "${PODVM_CAPTURE_PID}" 2>/dev/null || true
  wait "${PODVM_CAPTURE_PID}" 2>/dev/null || true
  PODVM_CAPTURE_PID=""

  capture_podvm_logs
  if [[ -s "${PODVM_LOG_FILE}" ]]; then
    echo ">>> PodVM image build logs: $(basename "${PODVM_LOG_FILE}") in the job artifacts"
  else
    echo ">>> No podvm image build logs captured (job ${PODVM_IMAGE_JOB} produced none)"
  fi
}

function wait_for_kataconfig() {
  echo ">>> Waiting for KataConfig to be ready (this may take up to 2 hours for node reboots)"

  # Wait for KataConfig CR to exist
  if ! wait_until "KataConfig CR to exist" 60 5 \
    "oc get kataconfig -o name 2>/dev/null | grep -q 'kataconfig'"; then
    echo ">>> ERROR: KataConfig not found"
    return 1
  fi

  local kataconfig_name
  kataconfig_name=$(oc get kataconfig -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  echo ">>> KataConfig name: ${kataconfig_name}"

  # Wait for the KataConfig InProgress condition to be False, and to stay
  # False (7200s / 2h timeout, 300s stability window). The condition is not
  # monotonic: when the podvm image creation job fails, the operator resets
  # InProgress at the end of that reconcile, and the next reconcile
  # (retriggered by the deleted job and the crash-looping cloud-api-adaptor
  # pods) recreates the job and sets InProgress back to True. A single False
  # reading can therefore be a passing window in a failing loop rather than
  # the final state, so the condition must hold before the KataConfig is
  # called ready.
  if ! wait_until "KataConfig ready (InProgress=False)" 7200 30 \
    "[[ \"\$(oc get kataconfig '${kataconfig_name}' -o jsonpath='{.status.conditions[?(@.type==\"InProgress\")].status}' 2>/dev/null)\" == \"False\" ]]" \
    300; then
    echo ">>> ERROR: KataConfig not ready after 2 hours"
    oc get kataconfig "${kataconfig_name}" -o yaml || true
    oc get nodes || true
    oc get mcp || true
    return 1
  fi

  # Check for Failed condition
  local failed_status
  failed_status=$(oc get kataconfig "${kataconfig_name}" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || echo "")
  if [[ "${failed_status}" == "True" ]]; then
    echo ">>> ERROR: KataConfig has Failed condition"
    oc get kataconfig "${kataconfig_name}" -o yaml || true
    oc get nodes || true
    oc get mcp || true
    return 1
  fi

  # Verify at least one node is ready
  local ready_nodes
  ready_nodes=$(oc get kataconfig "${kataconfig_name}" -o jsonpath='{.status.kataNodes.readyNodeCount}' 2>/dev/null || echo "0")
  if [[ "${ready_nodes}" -lt 1 ]]; then
    echo ">>> ERROR: KataConfig has no ready nodes (readyNodeCount=${ready_nodes})"
    oc get kataconfig "${kataconfig_name}" -o yaml || true
    oc get nodes || true
    return 1
  fi

  echo ">>> KataConfig is ready (readyNodeCount=${ready_nodes})"
  oc get kataconfig "${kataconfig_name}" -o jsonpath='{.status}' 2>/dev/null | jq . || true
}

#========================================
# Update Shared State
#========================================

function update_osc_config() {
  echo ">>> Patching osc-config ConfigMap to indicate operator is installed"

  if ! oc get configmap osc-config -n default &>/dev/null; then
    echo ">>> WARNING: osc-config ConfigMap not found in default namespace"
    return 0
  fi

  oc_with_retry oc patch configmap osc-config -n default --type merge \
    -p '{"data":{"oscInstalled":"true"}}'

  echo ">>> osc-config patched with oscInstalled=true"
}

function switch_to_rust_runtime() {
  echo ">>> Telling OSC to use the Rust runtime"

  # Tell OSC to switch to rust. This will restart the controller.
  oc set env -n "${OSC_NAMESPACE}" deployment/controller-manager RUST_RUNTIME="true"

  if ! wait_until "controller-manager rollout after Rust runtime switch" 900 5 \
    "oc rollout status deployment/controller-manager -n '${OSC_NAMESPACE}' --timeout=0 2>/dev/null | grep -q 'successfully rolled out'"; then
    oc get pods -n "${OSC_NAMESPACE}" || true
    oc describe deployment -n "${OSC_NAMESPACE}" controller-manager | tail -30 || true
    return 1
  fi

  echo ">>> OSC now configured to use the Rust runtime"
}

function check_rust_runtime() {
  echo ">>> Checking if Rust runtime is active"

  if ! wait_until "kata RuntimeClass with rs-kata handler" 300 5 \
    "oc get runtimeclass kata -o jsonpath='{.handler}' 2>/dev/null | grep -q '^rs-kata$'"; then
    echo ">>> ERROR: kata RuntimeClass with rs-kata handler not found"
    oc get runtimeclass -o custom-columns=NAME:.metadata.name,HANDLER:.handler || true
    return 1
  fi

  echo ">>> Rust runtime is active (kata RuntimeClass handler=rs-kata)"
}

#========================================
# Main Execution
#========================================

echo "========================================="
echo ">>> OSC Operator Installation"
echo ">>> Workload: ${WORKLOAD_TO_TEST}"
echo ">>> Peer-pods: ${ENABLEPEERPODS}"
echo ">>> OLM v1: ${USE_OLMV1}"
echo "========================================="

# Phase 1: Set up CatalogSource (if Pre-GA)
setup_catalog_source

# Phase 2: Fetch charts
CHARTS_DIR=$(fetch_osc_charts)
echo ">>> Charts directory: ${CHARTS_DIR}"

# Phase 3: Install operator
install_osc_operator "${CHARTS_DIR}"
wait_for_operator

# Phase 4: Install operands
if [[ "${ENABLEPEERPODS}" == "true" ]]; then
  create_peer_pods_secret
fi

if [[ "${RUST_RUNTIME}" == "true" ]]; then
  switch_to_rust_runtime
fi

install_osc_operands "${CHARTS_DIR}"
start_podvm_log_capture
wait_for_kataconfig
stop_podvm_log_capture

if [[ "${RUST_RUNTIME}" == "true" ]]; then
  check_rust_runtime
fi

# Phase 5: Update shared state
update_osc_config

echo "========================================="
echo ">>> OSC operator installation complete"
echo ">>> Workload: ${WORKLOAD_TO_TEST}"
echo ">>> Namespace: ${OSC_NAMESPACE}"
echo "========================================="
