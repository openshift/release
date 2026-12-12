#!/usr/bin/env bash
#
# Install Trustee Operator for Confidential Containers (CoCo)
#
# This script installs and configures the Trustee operator and operands using
# helm charts cloned from TRUSTEE_CHARTS_REPO
# Requires ci/rhdh-e2e-runner base image (provides helm, oc, git, jq).
#
# Environment Variables:
#   TRUSTEE_INSTALL               - "true" to install, "false" to skip (default: false)
#   TRUSTEE_NAMESPACE             - Namespace for operator (default: trustee-operator-system)
#   TRUSTEE_CATALOG_SOURCE_IMAGE  - Custom catalog image (optional)
#                                   NOTE: CatalogSource name is hardcoded to "trustee-operator-dev-catalog"
#                                   in the helm chart and cannot be overridden

#   TRUSTEE_CHARTS_REPO           - Charts repo URL
#   TRUSTEE_CHARTS_REF            - Charts git ref (default: main)
#   KBS_CLIENT_TAG                - kbs-client version override (optional)
#
# Outputs to SHARED_DIR:
#   TRUSTEE_URL       - KBS service URL for CoCo workloads
#   TRUSTEE_HOST      - KBS hostname
#   TRUSTEE_PORT      - KBS port
#   INITDATA          - Base64-encoded gzipped initdata.toml
#   initdata.toml     - Plain text initdata configuration
#

set -euo pipefail

#========================================
# Configuration
#========================================

export SHARED_DIR=${SHARED_DIR:-/tmp}
export KUBECONFIG=${KUBECONFIG:-${SHARED_DIR}/kubeconfig}

TRUSTEE_INSTALL=${TRUSTEE_INSTALL:-false}
TRUSTEE_NAMESPACE=${TRUSTEE_NAMESPACE:-trustee-operator-system}
TRUSTEE_CATALOG_SOURCE_IMAGE=${TRUSTEE_CATALOG_SOURCE_IMAGE:-}
TRUSTEE_CHARTS_REPO=${TRUSTEE_CHARTS_REPO:-https://github.com/confidential-devhub/charts.git}
TRUSTEE_CHARTS_REF=${TRUSTEE_CHARTS_REF:-main}

# On disconnected clusters the mirror step copies the catalog (and the operator
# images it references) into the local registry and records the local catalog
# reference here. Prefer it over the upstream image so the CatalogSource pulls
# from the mirror registry.
if [[ -f "${SHARED_DIR}/trustee_catalog_source_image" ]]; then
  TRUSTEE_CATALOG_SOURCE_IMAGE=$(<"${SHARED_DIR}/trustee_catalog_source_image")
fi

# Early exit if installation disabled
if [[ "${TRUSTEE_INSTALL}" != "true" ]]; then
  echo ">>> Skipping trustee operator installation (TRUSTEE_INSTALL=${TRUSTEE_INSTALL})"
  exit 0
fi

# Verify helm is available (pre-installed in base image)
if ! command -v helm &> /dev/null; then
  echo ">>> ERROR: helm not found in base image"
  exit 1
fi

# Show configuration
echo ">>> Trustee charts: ${TRUSTEE_CHARTS_REPO} (ref: ${TRUSTEE_CHARTS_REF})"
if [[ -n "${TRUSTEE_CATALOG_SOURCE_IMAGE}" ]]; then
  echo ">>> Trustee catalog source: trustee-operator-dev-catalog (image: ${TRUSTEE_CATALOG_SOURCE_IMAGE})"
else
  echo ">>> Trustee catalog source: redhat-operators (using existing catalog)"
fi

#========================================
# Cleanup Handler
#========================================

SCRATCH=$(mktemp -d)
cd "${SCRATCH}"

function exit_handler() {
  local exitcode=$?
  set +e
  rm -rf "${SCRATCH}"

  if [[ ${exitcode} -ne 0 ]]; then
    echo ">>> ERROR: Trustee operator installation failed"
    echo ">>> Namespace status:"
    oc get all -n "${TRUSTEE_NAMESPACE}" || true
    echo ">>> Operator logs:"
    oc logs -n "${TRUSTEE_NAMESPACE}" -l control-plane=controller-manager --tail=50 || true
    echo ">>> Trustee deployment pod logs (last 100 lines):"
    oc logs -n "${TRUSTEE_NAMESPACE}" -l app=kbs --tail=100 --prefix 2>/dev/null || true
    echo ">>> Trustee deployment pod events:"
    oc describe pods -n "${TRUSTEE_NAMESPACE}" -l app=kbs 2>/dev/null | grep -A 20 "^Events:" | tail -25 || true
  fi
}
trap 'exit_handler' EXIT

#========================================
# Helper Functions
#========================================

# Retry command up to 10 times with 30s delay between attempts
function retry() {
  "$@" && return 0
  for (( i = 0; i < 9; i++ )); do
    sleep 30
    "$@" && return 0
  done
  return 1
}

# Generic wait loop with condition checking
# Usage: wait_until <description> <timeout_seconds> <check_interval> <condition_command>
# Returns: 0 on success, 1 on timeout
# Example: wait_until "pod to be ready" 300 5 'oc get pod mypod -o jsonpath="{.status.phase}" | grep -q Running'
function wait_until() {
  local description="$1"
  local timeout_seconds="$2"
  local check_interval="$3"
  local condition_command="$4"

  local max_iterations=$((timeout_seconds / check_interval))
  local progress_interval=$((60 / check_interval))  # Show progress every 60 seconds
  [[ ${progress_interval} -lt 1 ]] && progress_interval=1

  echo ">>> Waiting for ${description} (timeout: ${timeout_seconds}s, interval: ${check_interval}s)..." >&2

  for (( i = 1; i <= max_iterations; i++ )); do
    if eval "${condition_command}" 2>/dev/null; then
      echo ">>> ${description} - SUCCESS (after $((i * check_interval))s)" >&2
      return 0
    fi

    # Show progress at regular intervals
    if [[ $((i % progress_interval)) -eq 0 ]]; then
      echo ">>> Still waiting for ${description} (${i}/${max_iterations}, $((i * check_interval))s elapsed)..." >&2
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

# Fetch trustee helm charts (from git repository)
function fetch_trustee_charts() {
  local charts_dir="${SCRATCH}/charts"

  echo ">>> Fetching trustee charts from: ${TRUSTEE_CHARTS_REPO} (ref: ${TRUSTEE_CHARTS_REF})" >&2

  echo ">>> Cloning charts via git" >&2
  git clone --depth 1 --branch "${TRUSTEE_CHARTS_REF}" "${TRUSTEE_CHARTS_REPO}" "${charts_dir}"

  if [[ ! -d "${charts_dir}" ]]; then
    echo ">>> ERROR: Failed to clone charts repository" >&2
    exit 1
  fi

  echo ">>> Charts fetched" >&2
  # charts are under charts/ subdirectory
  if [[ -d "${charts_dir}/charts" ]]; then
    echo "${charts_dir}/charts"
  else
    echo "${charts_dir}"
  fi
  return 0

}

# Get cluster domain from ingress config, console route, or console URL
function get_cluster_domain() {
  local cluster_domain=""

  # Try ingress config, console route, then console URL
  cluster_domain=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)

  if [[ -z "${cluster_domain}" ]]; then
    cluster_domain=$(oc get route -n openshift-console console -o jsonpath='{.spec.host}' 2>/dev/null | sed 's/^console-openshift-console\.//' || true)
  fi

  if [[ -z "${cluster_domain}" ]]; then
    local console_url
    console_url=$(oc whoami --show-console 2>/dev/null || true)
    if [[ -n "${console_url}" ]]; then
      cluster_domain=$(echo "${console_url}" | sed 's|https://console-openshift-console\.||' | sed 's|/.*||')
    fi
  fi

  if [[ -z "${cluster_domain}" ]]; then
    echo ">>> ERROR: Failed to derive cluster domain" >&2
    return 1
  fi

  echo ">>> Cluster domain: ${cluster_domain}" >&2
  echo "${cluster_domain}"
}

#========================================
# Helm Chart Functions
#========================================

# Render trustee operator chart using helm template
function render_trustee_operator_chart() {
  local charts_dir="$1"
  local operator_chart="${charts_dir}/trustee-operator"

  if [[ ! -d "${operator_chart}" ]]; then
    echo ">>> ERROR: Operator chart not found at ${operator_chart}" >&2
    return 1
  fi

  echo ">>> Rendering trustee-operator chart from: ${operator_chart}" >&2
  echo ">>> Chart files:" >&2
  ls -la "${operator_chart}" >&2

  # Build helm command with --set parameters
  local helm_args=(
    "trustee-operator"
    "${operator_chart}"
    "--set" "namespaceOverride=${TRUSTEE_NAMESPACE}"
  )

  # The chart ships an ImageTagMirrorSet/ImageDigestMirrorSet named
  # "trustee-registry", the same name used by the mirror set the OSC install
  # step applies from the trustee-fbc repository. Letting the chart create it
  # would overwrite that authoritative set with its own copy, so skip it
  # whenever those mirrors are already on the cluster.
  if [[ -f "${SHARED_DIR}/konflux-mirrors-applied" ]] || \
     [[ -f "${SHARED_DIR}/trustee-catalog-mirrored" ]]; then
    helm_args+=("--set" "dev.createMirrorSets=false")
    echo ">>> Helm parameters: dev.createMirrorSets=false (mirror sets already applied)" >&2
  fi

  # Add catalog source configuration if custom image provided
  if [[ -n "${TRUSTEE_CATALOG_SOURCE_IMAGE}" ]]; then
    helm_args+=(
      "--set" "dev.enabled=true"
      "--set" "dev.image=${TRUSTEE_CATALOG_SOURCE_IMAGE}"
    )
    echo ">>> Helm parameters: namespaceOverride=${TRUSTEE_NAMESPACE}, dev.enabled=true, dev.image=${TRUSTEE_CATALOG_SOURCE_IMAGE}" >&2
    echo ">>> Note: CatalogSource name is hardcoded to 'trustee-operator-dev-catalog' in helm chart" >&2
  else
    helm_args+=(
      "--set" "dev.enabled=false"
    )
    echo ">>> Helm parameters: namespaceOverride=${TRUSTEE_NAMESPACE}, dev.enabled=false" >&2
    echo ">>> Note: Using existing 'redhat-operators' CatalogSource" >&2
  fi

  # Render the chart and capture output for debugging
  local helm_output
  if ! helm_output=$(helm template "${helm_args[@]}" 2>&1); then
    echo ">>> ERROR: helm template failed" >&2
    echo "$helm_output" >&2
    return 1
  fi

  echo "$helm_output"
}

# Render trustee operands chart using helm template
function render_trustee_operands_chart() {
  local charts_dir="$1"
  local operands_chart="${charts_dir}/trustee-operands"

  if [[ ! -d "${operands_chart}" ]]; then
    echo ">>> ERROR: Operands chart not found at ${operands_chart}" >&2
    return 1
  fi

  echo ">>> Rendering trustee-operands chart from: ${operands_chart}" >&2
  echo ">>> Chart files:" >&2
  ls -la "${operands_chart}" >&2
  echo ">>> Helm parameters: namespaceOverride=${TRUSTEE_NAMESPACE}, clusterDomain=${CLUSTER_DOMAIN}" >&2

  # Render the chart and capture output for debugging
  local helm_output
  if ! helm_output=$(helm template trustee-operands "${operands_chart}" \
    --set "namespaceOverride=${TRUSTEE_NAMESPACE}" \
    --set "clusterDomain=${CLUSTER_DOMAIN}" 2>&1); then
    echo ">>> ERROR: helm template failed" >&2
    echo "$helm_output" >&2
    return 1
  fi

  echo "$helm_output"
}

#========================================
# Installation Functions
#========================================

# Apply the chart's mirror sets on their own and let the rollout finish before
# anything subscribes.
#
# A mirror set is a change to /etc/containers/registries.conf, which the MCO
# rolls out by draining and rebooting every node. Applying it in the same pass
# as the Subscription loses that race: OLM creates the bundle-unpack pod within
# seconds, it lands on a node still carrying the old config, and the pre-GA
# bundle is pulled straight from registry.redhat.io, where Konflux builds are
# never published ("manifest unknown"). OLM gives that unpack job 10 minutes and
# does not retry it unless the OperatorGroup carries
# operatorframework.io/bundle-unpack-min-retry-interval, which the chart does
# not set, so the Subscription then stays wedged until the job is deleted by
# hand. Whether the install survives comes down to which node the unpack pod
# happens to land on, which is why this fails often but not always.
#
# The full chart applied afterwards re-renders these same objects; re-applying
# identical content is a no-op and triggers no second rollout.
function apply_trustee_mirror_sets() {
  local charts_dir="$1"
  local operator_chart="${charts_dir}/trustee-operator"
  local mirrors_yaml="${SCRATCH}/mirrorsets.yaml"

  echo ">>> Rendering trustee mirror sets ahead of the Subscription" >&2
  if ! helm template trustee-operator "${operator_chart}" \
    --set "namespaceOverride=${TRUSTEE_NAMESPACE}" \
    --set "dev.enabled=true" \
    --set "dev.image=${TRUSTEE_CATALOG_SOURCE_IMAGE}" \
    --show-only templates/mirrorsets.yaml > "${mirrors_yaml}" 2>/dev/null; then
    # Keep going rather than fail: without this phase the install is just back
    # to racing the rollout, which is the pre-existing behaviour.
    echo ">>> WARN: could not render mirrorsets.yaml from the chart — skipping the" >&2
    echo ">>>       pre-apply; the install will race the mirror rollout" >&2
    return 0
  fi

  # Checked explicitly: this function is called from a "|| return 1" list, which
  # suppresses errexit inside it.
  echo ">>> Applying trustee mirror sets" >&2
  if ! oc apply -f "${mirrors_yaml}"; then
    echo ">>> ERROR: failed to apply trustee mirror sets" >&2
    return 1
  fi

  # Give the MCO time to observe the new registries.conf; the pools still report
  # Updated=True for a moment after the apply and the wait would pass on it.
  sleep 30

  if ! wait_until "all MachineConfigPools updated" 1800 30 \
    "oc wait mcp --all --for=condition=Updated --timeout=0s 2>/dev/null"; then
    echo ">>> ERROR: MachineConfigPools did not settle after 30 minutes" >&2
    oc get mcp || true
    oc get nodes || true
    return 1
  fi

  echo ">>> Trustee mirrors are live on all nodes" >&2
}

# Install trustee operator via OLM using helm-rendered manifests
function install_trustee_operator() {
  local charts_dir="$1"

  echo ">>> Installing Trustee operator"

  # Only the dev-catalog path pulls pre-GA images that need mirroring. GA jobs
  # do not render mirror sets. The konflux-mirrors-applied marker means
  # mirror_konflux already applied the authoritative sets and waited; the
  # trustee-catalog-mirrored marker means the mirror step pushed the images to
  # the local registry and its IDMS redirects are authoritative instead, so the
  # chart's quay.io-pointing sets must not be applied over them.
  if [[ -n "${TRUSTEE_CATALOG_SOURCE_IMAGE}" ]] && \
     [[ ! -f "${SHARED_DIR}/konflux-mirrors-applied" ]] && \
     [[ ! -f "${SHARED_DIR}/trustee-catalog-mirrored" ]]; then
    apply_trustee_mirror_sets "${charts_dir}" || return 1
  fi

  # Render operator chart
  local operator_yaml="${SCRATCH}/operator-manifests.yaml"
  if ! render_trustee_operator_chart "${charts_dir}" > "${operator_yaml}"; then
    echo ">>> ERROR: Failed to render operator chart"
    return 1
  fi

  echo ">>> Rendered operator YAML:"
  cat "${operator_yaml}"
  echo ">>> Total YAML lines: $(wc -l < "${operator_yaml}")"

  # Apply operator chart
  local apply_output
  if ! apply_output=$(oc apply -f "${operator_yaml}" 2>&1); then
    echo ">>> ERROR: Failed to apply operator manifests"
    echo "$apply_output"
    echo ">>> Full operator YAML:"
    cat "${operator_yaml}"
    return 1
  fi

  echo ">>> Apply output:"
  echo "$apply_output"
}

# Wait for operator installation through all OLM stages
# Stages: Trustee CatalogSource READY → Subscription → InstallPlan → CSV → Deployment
function wait_for_operator() {
  # Wait only for the dev CatalogSource created by this step, not the existing GA catalog.
  if [[ -n "${TRUSTEE_CATALOG_SOURCE_IMAGE}" ]]; then
    # Helm chart hardcodes the CatalogSource name to trustee-operator-dev-catalog
    local actual_catalog_name="trustee-operator-dev-catalog"

    if ! wait_until "Trustee CatalogSource ${actual_catalog_name} READY" 600 5 \
      "[[ \"\$(oc get catalogsource -n openshift-marketplace '${actual_catalog_name}' -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null)\" == \"READY\" ]]"; then
      dump_olm_diagnostics
      return 1
    fi
  else
    echo ">>> Using existing CatalogSource redhat-operators"
  fi

  # Stage 2: Wait for Subscription to reference an InstallPlan (300s)
  local installplan_ref=""
  if ! wait_until "Subscription to reference InstallPlan" 300 5 \
    "installplan_ref=\$(oc get subscription -n '${TRUSTEE_NAMESPACE}' trustee-operator -o jsonpath='{.status.installplan.name}' 2>/dev/null); [[ -n \"\${installplan_ref}\" ]]"; then
    echo ">>> ERROR: Subscription has no InstallPlan reference" >&2
    oc get subscription -n "${TRUSTEE_NAMESPACE}" trustee-operator -o yaml || true
    dump_olm_diagnostics
    return 1
  fi

  # Capture the installplan ref for next stage
  installplan_ref=$(oc get subscription -n "${TRUSTEE_NAMESPACE}" trustee-operator -o jsonpath='{.status.installplan.name}' 2>/dev/null || echo "")
  echo ">>> Subscription references InstallPlan: ${installplan_ref}" >&2

  # Stage 3: Wait for InstallPlan to be Complete (300s)
  if ! wait_until "InstallPlan ${installplan_ref} Complete" 300 5 \
    "[[ \"\$(oc get installplan -n '${TRUSTEE_NAMESPACE}' '${installplan_ref}' -o jsonpath='{.status.phase}' 2>/dev/null)\" == \"Complete\" ]]"; then
    echo ">>> ERROR: InstallPlan not Complete" >&2
    oc get installplan -n "${TRUSTEE_NAMESPACE}" "${installplan_ref}" -o yaml || true
    return 1
  fi

  # Stage 4: Wait for CSV to be Succeeded (600s / 10 minutes)
  if ! wait_until "CSV Succeeded" 600 5 \
    "[[ \"\$(oc get csv -n '${TRUSTEE_NAMESPACE}' -o jsonpath='{.items[0].status.phase}' 2>/dev/null)\" == \"Succeeded\" ]]"; then
    echo ">>> ERROR: CSV not Succeeded" >&2
    oc get csv -n "${TRUSTEE_NAMESPACE}" -o yaml || true
    return 1
  fi

  # Export CSV name for kbs-client version mapping
  local csv_name
  csv_name=$(oc get csv -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  export TRUSTEE_CSV_NAME="${csv_name}"
  echo ">>> CSV ${csv_name} is Succeeded" >&2

  # Stage 5: Wait for Deployment to be Available (600s / 10 minutes)
  if ! wait_until "operator deployment Available" 600 5 \
    "oc get deployment -n '${TRUSTEE_NAMESPACE}' -l control-plane=controller-manager -o jsonpath='{.items[0].status.conditions[?(@.type==\"Available\")].status}' 2>/dev/null | grep -q 'True'"; then
    echo ">>> ERROR: Operator deployment not Available" >&2
    oc get deployment -n "${TRUSTEE_NAMESPACE}" || true
    oc get pods -n "${TRUSTEE_NAMESPACE}" || true
    oc describe pods -n "${TRUSTEE_NAMESPACE}" -l control-plane=controller-manager || true
    return 1
  fi

  # Stage 6: Wait for pods to be Ready (600s / 10 minutes for readiness probes)
  if ! wait_until "operator pods Ready (1/1)" 600 5 \
    "ready_count=\$(oc get pods -n '${TRUSTEE_NAMESPACE}' -l control-plane=controller-manager -o jsonpath='{.items[*].status.containerStatuses[0].ready}' 2>/dev/null | tr ' ' '\\\n' | grep -c 'true' || echo '0'); total_count=\$(oc get pods -n '${TRUSTEE_NAMESPACE}' -l control-plane=controller-manager --no-headers 2>/dev/null | wc -l); [[ \${ready_count} -gt 0 ]] && [[ \${ready_count} -eq \${total_count} ]]"; then
    echo ">>> ERROR: Operator pods not Ready" >&2
    echo ">>> Pods:" >&2
    oc get pods -n "${TRUSTEE_NAMESPACE}" -l control-plane=controller-manager || true
    echo ">>> Pod details:" >&2
    oc describe pods -n "${TRUSTEE_NAMESPACE}" -l control-plane=controller-manager | tail -100 || true
    echo ">>> Pod logs:" >&2
    oc logs -n "${TRUSTEE_NAMESPACE}" -l control-plane=controller-manager --tail=50 || true
    return 1
  fi

  # Show final pod status
  oc get pods -n "${TRUSTEE_NAMESPACE}" -l control-plane=controller-manager || true
  echo ">>> Operator installation complete" >&2
}

# Install Trustee operands using helm-rendered manifests
function install_trustee_operands() {
  local charts_dir="$1"

  echo ">>> Installing Trustee operands (cluster domain: ${CLUSTER_DOMAIN})"

  # Render operands chart
  local operands_yaml="${SCRATCH}/operands-manifests.yaml"
  if ! render_trustee_operands_chart "${charts_dir}" > "${operands_yaml}"; then
    echo ">>> ERROR: Failed to render operands chart"
    return 1
  fi

  echo ">>> Rendered operands YAML (first 30 lines):"
  head -30 "${operands_yaml}"
  echo ">>> Total YAML lines: $(wc -l < "${operands_yaml}")"

  # Apply operands chart
  local apply_output
  if ! apply_output=$(oc apply -f "${operands_yaml}" 2>&1); then
    echo ">>> ERROR: Failed to apply operands manifests"
    echo "$apply_output"
    echo ">>> Full operands YAML:"
    cat "${operands_yaml}"
    return 1
  fi

  echo ">>> Apply output:"
  echo "$apply_output"
}

# Create the kbsres1 secret required by the KbsConfig controller.
# The trustee-operands chart references kbsres1 in kbsSecretResources;
# without it the controller refuses to create the trustee-deployment.
function register_kbs_secret() {
  local secret_name="kbsres1"

  cat > "${SCRATCH}/cosign.pub" <<'PUBKEY'
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEWT07eR1HNK3D2iqHotE0c389aSTh
Lj0B39PXTBcJzJpkXPO82lLGQdc47V5HPWaPZ2Fc3DWyRoz1oWbnLlvQ5Q==
-----END PUBLIC KEY-----
PUBKEY

  echo ">>> Creating secret ${secret_name} in ${TRUSTEE_NAMESPACE}"
  oc create secret generic "${secret_name}" \
    -n "${TRUSTEE_NAMESPACE}" \
    --from-file=key1="${SCRATCH}/cosign.pub"

  local cr_name
  cr_name=$(oc get kbsconfig -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [[ -z "${cr_name}" ]]; then
    echo ">>> WARN: No KbsConfig found — secret created but not patched into CR"
    return 0
  fi

  # Check whether kbsres1 is already listed in kbsSecretResources
  local existing
  existing=$(oc get kbsconfig -n "${TRUSTEE_NAMESPACE}" "${cr_name}" \
    -o jsonpath='{.spec.kbsSecretResources}' 2>/dev/null || echo "")

  if echo "${existing}" | grep -q "${secret_name}"; then
    echo ">>> ${secret_name} already in kbsSecretResources — skipping patch"
  else
    echo ">>> Patching KbsConfig ${cr_name} to register ${secret_name}"
    oc patch kbsconfig -n "${TRUSTEE_NAMESPACE}" "${cr_name}" --type=json \
      -p="[{\"op\":\"add\",\"path\":\"/spec/kbsSecretResources/-\",\"value\":\"${secret_name}\"}]"
  fi
}

# Wait for operand deployments to become available
function wait_for_operands() {
  sleep 10

  local operand_deployments
  operand_deployments=$(oc get deployment -n "${TRUSTEE_NAMESPACE}" -o name 2>/dev/null | grep -v controller-manager || true)

  if [[ -n "${operand_deployments}" ]]; then
    for deployment in ${operand_deployments}; do
      if ! wait_until "${deployment} Available" 150 15 \
        "oc get '${deployment}' -n '${TRUSTEE_NAMESPACE}' -o jsonpath='{.status.conditions[?(@.type==\"Available\")].status}' 2>/dev/null | grep -q 'True'"; then
        echo ">>> ERROR: ${deployment} not ready after timeout" >&2
        oc get "${deployment}" -n "${TRUSTEE_NAMESPACE}" || true
        oc describe "${deployment}" -n "${TRUSTEE_NAMESPACE}" || true
        exit 1
      fi

      # Verify pods are actually Ready — the Available condition can pass transiently
      # before a CrashLoopBackOff pod crashes again.
      if ! oc wait pods -n "${TRUSTEE_NAMESPACE}" -l app=kbs \
        --for=condition=Ready --timeout=150s; then
        echo ">>> ERROR: ${deployment} pods not Ready" >&2
        oc get pods -n "${TRUSTEE_NAMESPACE}" || true
        oc logs -n "${TRUSTEE_NAMESPACE}" -l app=kbs --tail=50 --prefix 2>/dev/null || true
        exit 1
      fi

      # Wait for the rollout to fully complete. The TrusteeConfig reconciler can
      # update the deployment (smart-merge) shortly after the initial pods become
      # Ready, which triggers a second rollout. Without this wait the connectivity
      # test races the new pod startup and gets ECONNREFUSED.
      echo ">>> Waiting for ${deployment} rollout to complete..." >&2
      if ! oc rollout status "${deployment}" -n "${TRUSTEE_NAMESPACE}" --timeout=150s; then
        echo ">>> ERROR: ${deployment} rollout did not complete" >&2
        oc get "${deployment}" -n "${TRUSTEE_NAMESPACE}" || true
        exit 1
      fi
    done
  fi
}

#========================================
# Configuration Functions
#========================================

# Get TLS certificate for cluster ingress (tries multiple sources)
function get_tls_certificate() {
  local cert_data=""

  # Try router-ca, ingress-operator secrets, openssl, then any ingress secret
  if oc get secret -n openshift-ingress-operator router-ca &>/dev/null; then
    cert_data=$(oc get secret router-ca -n openshift-ingress-operator -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d || echo "")
  fi

  if [[ -z "${cert_data}" ]]; then
    local cert_secret
    cert_secret=$(oc get secret -n openshift-ingress-operator -o name 2>/dev/null | grep -E 'router-certs|ingress-operator' | head -1)
    if [[ -n "${cert_secret}" ]]; then
      cert_data=$(oc get "${cert_secret}" -n openshift-ingress-operator -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d || echo "")
    fi
  fi

  if [[ -z "${cert_data}" ]] && [[ -n "${TRUSTEE_HOST}" ]]; then
    cert_data=$(echo | timeout 5 openssl s_client -connect "${TRUSTEE_HOST}:443" -servername "${TRUSTEE_HOST}" 2>/dev/null | openssl x509 2>/dev/null || echo "")
  fi

  if [[ -z "${cert_data}" ]]; then
    local cert_info
    cert_info=$(oc get secret -A -o json 2>/dev/null | jq -r '.items[] | select(.metadata.name | contains("ingress")) | select(.data."tls.crt" != null) | "\(.metadata.namespace)/\(.metadata.name)"' | head -1 || echo "")
    if [[ -n "${cert_info}" ]]; then
      local ns name
      ns=$(echo "${cert_info}" | cut -d/ -f1)
      name=$(echo "${cert_info}" | cut -d/ -f2)
      cert_data=$(oc get secret "${name}" -n "${ns}" -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d || echo "")
    fi
  fi

  [[ -z "${cert_data}" ]] && echo ">>> WARN: No TLS certificate found" >&2

  echo "${cert_data}"
}

# Get Trustee KBS service URL and save to SHARED_DIR
function get_trustee_url() {
  local kbs_service="kbs-service"
  local trustee_url=""
  local trustee_host=""
  local trustee_port=""

  trustee_port=$(oc get svc "${kbs_service}" -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || echo "8080")

  # Try OpenShift route, LoadBalancer, then ClusterIP
  if oc get route -n "${TRUSTEE_NAMESPACE}" &>/dev/null; then
    trustee_host=$(oc get route "${kbs_service}" -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
    if [[ -n "${trustee_host}" ]]; then
      trustee_url="https://${trustee_host}"
      echo ">>> Trustee URL: ${trustee_url}"
    fi
  fi

  if [[ -z "${trustee_url}" ]]; then
    local trustee_ip
    trustee_ip=$(oc get svc "${kbs_service}" -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")
    [[ -z "${trustee_ip}" ]] && trustee_ip=$(oc get svc "${kbs_service}" -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || echo "")
    if [[ -n "${trustee_ip}" ]]; then
      trustee_url="https://${trustee_ip}:${trustee_port}"
      trustee_host="${trustee_ip}"
    fi
  fi

  if [[ -z "${trustee_url}" ]]; then
    local trustee_ip
    trustee_ip=$(oc get svc "${kbs_service}" -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
    if [[ -n "${trustee_ip}" ]]; then
      echo ">>> WARN: Trustee using ClusterIP only (not externally accessible)"
      trustee_url="https://${trustee_ip}:${trustee_port}"
      trustee_host="${trustee_ip}"
    else
      echo ">>> ERROR: Cannot find Trustee KBS service in namespace ${TRUSTEE_NAMESPACE}"
      return 1
    fi
  fi

  echo "${trustee_url}" > "${SHARED_DIR}/TRUSTEE_URL"
  echo "${trustee_host}" > "${SHARED_DIR}/TRUSTEE_HOST"
  echo "${trustee_port}" > "${SHARED_DIR}/TRUSTEE_PORT"

  export TRUSTEE_URL="${trustee_url}"
  export TRUSTEE_HOST="${trustee_host}"
  export TRUSTEE_PORT="${trustee_port}"
}

# Every repository mirrored for this cluster, as the pod spec will name it: the
# image policy matches the repository written there, not the resolved manifest.
#
# The mirror step records what it copied, so that list is the set of images the
# cluster can pull at all, and admitting it needs no agreement with whichever
# test happens to run. Naming the images individually here instead would mean a
# variable per image, declared both by the test step that uses it and by this
# one, and a forgotten declaration leaves the policy rejecting the workload at
# pull time inside the pod VM, hours after this step reported success.
#
# A connected cluster mirrors nothing and keeps its policy untouched.
function workload_image_repositories() {
  local m_src m_dest m_state

  [[ -s "${SHARED_DIR}/mirrored_images" ]] || return 0

  while read -r m_src m_dest m_state; do
    [[ -n "${m_dest}" ]] && printf '%s\n' "${m_dest}"
  done < "${SHARED_DIR}/mirrored_images"
}

# The rule admitting one workload image repository, as a JSON array.
#
# A repository the mirror step copied a cosign signature for keeps its signature
# requirement: sigstoreSigned, with the identity pinned to the repository the
# signature was issued for. image-rs accepts only matchRepository and
# exactRepository for cosign signatures (see check_reference_rule_types in
# image-rs/src/signature/policy/cosign/mod.rs), and matchRepository would reject
# a mirrored image outright, as the signature claims the original registry while
# the pull names the mirror. exactRepository states that original explicitly, so
# the signature is still verified and still bound to the image digest.
#
# Anything else is accepted unverified: there is no signature to check against.
function workload_image_rule() {
  local repo="$1" policy="$2"
  local src="" state="unsigned" key_path

  if [[ -s "${SHARED_DIR}/mirrored_images" ]]; then
    local m_src m_dest m_state
    while read -r m_src m_dest m_state; do
      if [[ "${m_dest}" == "${repo}" ]]; then
        src="${m_src}"
        state="${m_state}"
        break
      fi
    done < "${SHARED_DIR}/mirrored_images"
  fi

  if [[ "${state}" != "signed" || -z "${src}" ]]; then
    printf '%s' '[{"type":"insecureAcceptAnything"}]'
    return 0
  fi

  # Reuse the key the policy already trusts, so a cluster configured with a
  # different one does not end up with two.
  key_path=$(printf '%s' "${policy}" | jq -r '
    [.transports.docker // {} | .[] | .[]
     | select(.type == "sigstoreSigned") | .keyPath // empty] | first // empty')
  [[ -z "${key_path}" ]] && key_path="kbs:///default/cosign-keys/key-0"

  jq -n -c --arg key "${key_path}" --arg src "${src}" '
    [{"type": "sigstoreSigned",
      "keyPath": $key,
      "signedIdentity": {"type": "exactRepository", "dockerRepository": $src}}]'
}

# Admit the workload images the tests pull. An image the policy does not list is
# rejected by the default rule, which is what kept the mirrored workload image
# out of the pod VM ("Denied by policy: Policy `reject` rejects image").
#
# Entries that already exist are left untouched on purpose: the signed image the
# connected CoCo jobs use has a sigstoreSigned rule, and replacing it with an
# insecure one would silently drop signature verification.
function admit_workload_images() {
  local policy="$1"
  local repos=()
  local repo rule

  mapfile -t repos < <(workload_image_repositories | sort -u)

  if [[ ${#repos[@]} -eq 0 ]]; then
    echo ">>> No mirrored images to admit; image policy left as it is" >&2
    printf '%s\n' "${policy}"
    return 0
  fi

  if ! command -v jq &> /dev/null; then
    echo ">>> WARN: jq not available, leaving the image policy unchanged" >&2
    printf '%s\n' "${policy}"
    return 0
  fi

  if ! printf '%s' "${policy}" | jq -e . >/dev/null 2>&1; then
    echo ">>> WARN: image policy is not valid JSON, leaving it unchanged" >&2
    printf '%s\n' "${policy}"
    return 0
  fi

  for repo in "${repos[@]}"; do
    if printf '%s' "${policy}" | jq -e --arg repo "${repo}" '.transports.docker[$repo] != null' >/dev/null 2>&1; then
      echo ">>> Image policy already lists ${repo}, leaving it unchanged" >&2
      continue
    fi
    rule=$(workload_image_rule "${repo}" "${policy}")
    if printf '%s' "${rule}" | jq -e '.[0].type == "sigstoreSigned"' >/dev/null 2>&1; then
      echo ">>> Admitting workload image ${repo} (signature required)" >&2
    else
      echo ">>> Admitting workload image ${repo} (unverified: no mirrored signature)" >&2
    fi
    policy=$(printf '%s' "${policy}" | jq -c --arg repo "${repo}" --argjson rule "${rule}" '
      .transports //= {} |
      .transports.docker //= {} |
      .transports.docker[$repo] = $rule')
  done

  printf '%s\n' "${policy}"
}

# Create INITDATA for confidential containers (includes aa.toml, cdh.toml, policy.rego)
function create_initdata() {
  local tls_cert
  tls_cert=$(get_tls_certificate)

  local policy_data
  policy_data=$(oc get secret containers-policy -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.data.signed}' 2>/dev/null | base64 -d || echo "")

  if [[ -z "${policy_data}" ]]; then
    echo ">>> WARN: containers-policy secret not found, using default reject policy"
    policy_data='{
  "default": [
    {
      "type": "reject"
    }
  ],
  "transports": {
    "docker": {
      "ghcr.io/confidential-containers/test-container-image-rs": [
        {
          "type": "sigstoreSigned",
          "keyPath": "kbs:///default/cosign-keys/key-0",
          "signedIdentity": {
            "type": "matchRepository"
          }
        },
        {
          "type": "insecureAcceptAnything"
        }
      ]
    }
  }
}'
  fi

  policy_data=$(admit_workload_images "${policy_data}")

  local policy_json
  if command -v jq &> /dev/null; then
    policy_json=$(echo "${policy_data}" | jq -c '.')
  else
    policy_json=$(echo "${policy_data}" | python3 -c 'import sys, json; print(json.dumps(json.load(sys.stdin), separators=(",", ":")))' 2>/dev/null || echo "${policy_data}")
  fi

  local initdata_file="${SCRATCH}/initdata.toml"

  cat > "${initdata_file}" <<EOF
algorithm = "sha256"
version = "0.1.0"

[data]
"aa.toml" = '''
[token_configs]
[token_configs.coco_as]
url = "${TRUSTEE_URL}"

[token_configs.kbs]
url = "${TRUSTEE_URL}"
cert = """${tls_cert}"""
'''

"cdh.toml"  = '''
socket = 'unix:///run/confidential-containers/cdh.sock'
credentials = []

[kbc]
name = "cc_kbc"
url = "${TRUSTEE_URL}"
kbs_cert = """${tls_cert}"""

[image]
image_security_policy = '${policy_json}'
'''

"policy.rego" = '''
package agent_policy

import future.keywords.in
import future.keywords.if
import future.keywords.every

default AddARPNeighborsRequest := true
default AddSwapRequest := true
default CloseStdinRequest := true
default CopyFileRequest := true
default CreateContainerRequest := true
default CreateSandboxRequest := true
default DestroySandboxRequest := true
default GetMetricsRequest := true
default GetOOMEventRequest := true
default GuestDetailsRequest := true
default ListInterfacesRequest := true
default ListRoutesRequest := true
default MemHotplugByProbeRequest := true
default OnlineCPUMemRequest := true
default PauseContainerRequest := true
default PullImageRequest := true
default ReadStreamRequest := false
default RemoveContainerRequest := true
default RemoveStaleVirtiofsShareMountsRequest := true
default ReseedRandomDevRequest := true
default ResumeContainerRequest := true
default SetGuestDateTimeRequest := true
default SignalProcessRequest := true
default StartContainerRequest := true
default StartTracingRequest := true
default StatsContainerRequest := true
default StopTracingRequest := true
default TtyWinResizeRequest := true
default UpdateContainerRequest := true
default UpdateEphemeralMountsRequest := true
default UpdateInterfaceRequest := true
default UpdateRoutesRequest := true
default WaitProcessRequest := true
default ExecProcessRequest := true
default SetPolicyRequest := true
default WriteStreamRequest := false

ExecProcessRequest if {
    input_command = concat(" ", input.process.Args)
    some allowed_command in policy_data.allowed_commands
    input_command == allowed_command
}

policy_data := {
  "allowed_commands": [
        "curl http://127.0.0.1:8006/cdh/resource/default/attestation-status/status",
        "curl http://127.0.0.1:8006/cdh/resource/default/attestation-status/random"
  ]
}
'''
EOF

  local encoded_initdata
  encoded_initdata=$(gzip -c "${initdata_file}" | base64 -w 0)

  echo "${encoded_initdata}" > "${SHARED_DIR}/INITDATA"
  cp "${initdata_file}" "${SHARED_DIR}/initdata.toml"

  export INITDATA="${encoded_initdata}"
}

# Update osc-config ConfigMap with Trustee URL and INITDATA
function update_env_configmap() {
  if ! oc get configmap osc-config -n default &>/dev/null; then
    echo ">>> WARN: osc-config ConfigMap not found normal if env-cm step hasn't run yet)"
    exit 1
  fi

  oc patch configmap osc-config -n default --type=json -p="[
    {\"op\": \"replace\", \"path\": \"/data/trusteeUrl\", \"value\": \"${TRUSTEE_URL}\"},
    {\"op\": \"replace\", \"path\": \"/data/INITDATA\", \"value\": \"${INITDATA}\"}
  ]"
}

#========================================
# Verification Functions
#========================================

# Generate kbs-client test pod manifest
function get_kbs_client_manifest() {
  cat << 'MANIFEST_EOF'
---
apiVersion: v1
kind: Pod
metadata:
  name: KBS_CLIENT_POD_PLACEHOLDER
  namespace: KBS_CLIENT_NAMESPACE_PLACEHOLDER
spec:
  containers:
  - name: kbs-client
    image: KBS_CLIENT_IMAGE_PLACEHOLDER
    command: ["sleep", "infinity"]
    securityContext:
      allowPrivilegeEscalation: false
      runAsNonRoot: true
      seccompProfile:
        type: RuntimeDefault
      capabilities:
        drop:
        - ALL
  restartPolicy: Never
MANIFEST_EOF
}

# Map trustee operator version to compatible kbs-client version
function map_trustee_to_kbs_client_version() {
  local trustee_version="$1"
  case "${trustee_version}" in
    1.1.*|1.1)   echo "v0.17.0" ;;
    1.11.*|1.11) echo "v0.19.0" ;;
    *)           echo "" ;;  # No mapping exists
  esac
}

# Verify Trustee KBS connectivity using kbs-client test pod
function verify_trustee_connectivity() {
  local kbs_client_pod="kbs-client-test"
  local kbs_client_namespace="${TRUSTEE_NAMESPACE}"
  local kbs_client_image="quay.io/confidential-containers/kbs-client:${KBS_CLIENT_TAG}"

  echo ">>> Creating kbs-client test pod (image: ${kbs_client_image})"
  get_kbs_client_manifest | \
    sed "s@KBS_CLIENT_POD_PLACEHOLDER@${kbs_client_pod}@g" | \
    sed "s@KBS_CLIENT_NAMESPACE_PLACEHOLDER@${kbs_client_namespace}@g" | \
    sed "s@KBS_CLIENT_IMAGE_PLACEHOLDER@${kbs_client_image}@g" | \
    oc apply -f -

  # Wait for pod to become ready
  if ! wait_until "kbs-client pod Ready" 150 15 \
    "oc get pod/${kbs_client_pod} -n ${kbs_client_namespace} -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' 2>/dev/null | grep -q 'True'"; then
    local wait_reason
    wait_reason=$(oc get "pod/${kbs_client_pod}" -n "${kbs_client_namespace}" \
      -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || echo "")
    if [[ "${wait_reason}" == "ErrImagePull" || "${wait_reason}" == "ImagePullBackOff" || "${wait_reason}" == "InvalidImageName" ]]; then
      echo ">>> ERROR: kbs-client image not found: ${kbs_client_image}" >&2
    else
      echo ">>> ERROR: kbs-client pod not ready" >&2
    fi
    oc describe "pod/${kbs_client_pod}" -n "${kbs_client_namespace}" || true
    oc logs "pod/${kbs_client_pod}" -n "${kbs_client_namespace}" || true
    oc delete "pod/${kbs_client_pod}" -n "${kbs_client_namespace}" --ignore-not-found=true
    return 1
  fi

  # Get expected resource value from Secrets
  local expected_value=""
  expected_value=$(oc get secret/kbsres1 -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.data.key1}' 2>/dev/null || echo "")

  # TODO: Trustee <= 1.12 has the resources specified in either kbsconfig or
  # kbsconfig configmap. This code is kept for backward compatibility and
  # should be removed once older versions get supported.
  if [[ -z "${expected_value}" ]]; then
    echo "WARN: Could not determine expected resource value from kbsres1 secret. Falling back to get from KbsConfig ConfigMap"
    local configmap_name
    configmap_name=$(oc get kbsconfig -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.items[0].spec.kbsConfigMapName}' 2>/dev/null || echo "")

    if [[ -n "${configmap_name}" ]]; then
      expected_value=$(oc get configmap "${configmap_name}" -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.data.kbsres1}' 2>/dev/null || echo "")
    else
      echo ">>> WARN: Could not determine the KbsConfig ConfigMap" >&2
    fi

    if [[ -z "${expected_value}" ]]; then
      echo ">>> WARN: Could not determine expected resource value from KbsConfig ConfigMap. Falling back to check the KbsConfig resource data directly" >&2
      expected_value=$(oc get kbsconfig -n "${TRUSTEE_NAMESPACE}" -o jsonpath='{.items[0].spec.resourceData.default.kbsres1.key1}' 2>/dev/null || echo "")
      if [[ -z "${expected_value}" ]]; then
        echo ">>> ERROR: Failed to determine the expected resource value. Cannot proceed with kbs-client connectivity test" >&2
        return 1
      fi
    fi
  fi

  # Test KBS connectivity using RCA protocol
  # The kbs-client performs Remote Attestation Protocol (RCA):
  #   1. GET resource → 401 (no token)
  #   2. POST /auth + POST /attest (get attestation token)
  #   3. GET resource → 200 (with token)
  # Use HTTP via in-cluster service DNS — the test pod is in the same namespace,
  # so it can reach kbs-service directly without TLS.
  local kbs_test_url="http://kbs-service.${kbs_client_namespace}.svc:${TRUSTEE_PORT}"
  local kbs_test_failed=false
  echo ">>> Testing KBS connectivity: ${kbs_test_url}/default/kbsres1/key1"
  echo ">>> Expected resource value: ${expected_value}"

  if oc exec "${kbs_client_pod}" -n "${kbs_client_namespace}" -- \
    kbs-client --url "${kbs_test_url}" get-resource --path default/kbsres1/key1 \
    > /tmp/kbs-resource.txt 2> /tmp/kbs-stderr.txt; then

    # Success - verify the retrieved value
    echo ">>> Successfully retrieved default/kbsres1/key1"
    local resource_value
    resource_value=$(cat /tmp/kbs-resource.txt 2>/dev/null || echo "")
    echo ">>> Retrieved resource value: ${resource_value}"

    # Validate the retrieved value matches what was configured
    if [[ "${resource_value}" != "${expected_value}" ]]; then
      echo ">>> ERROR: Resource value mismatch!"
      echo ">>>   Expected: ${expected_value}"
      echo ">>>   Retrieved: ${resource_value}"
      kbs_test_failed=true
    else
      echo ">>> ✓ Resource value matches expected value"
      kbs_test_failed=false
    fi
  else
    # Failure - show diagnostics
    echo ">>> ERROR: Failed to retrieve resource from Trustee KBS at ${kbs_test_url}"

    # Show stderr (has the actual error)
    if [[ -s /tmp/kbs-stderr.txt ]]; then
      echo ">>> Error output:"
      cat /tmp/kbs-stderr.txt
    fi

    # Show stdout (might have partial data)
    if [[ -s /tmp/kbs-resource.txt ]]; then
      echo ">>> Partial output:"
      cat /tmp/kbs-resource.txt
    fi

    # Check for specific error patterns in both stdout and stderr
    local all_output
    all_output="$(cat /tmp/kbs-resource.txt /tmp/kbs-stderr.txt 2>/dev/null || true)"

    if echo "${all_output}" | grep -q "404\|not found\|NotFound"; then
      echo ">>> ERROR: Resource not found (404) - KbsConfig may not have published secrets correctly"
    fi
    if echo "${all_output}" | grep -q "Connection refused\|Connection timed out\|timed out"; then
      echo ">>> ERROR: Cannot connect to KBS service"
    fi
    if echo "${all_output}" | grep -q "certificate verify failed\|SSL\|TLS"; then
      echo ">>> ERROR: SSL/TLS error for: ${kbs_test_url}"
    fi

    kbs_test_failed=true
  fi

  # Capture KBS logs for debugging (shows RCA protocol flow)
  local kbs_pod
  kbs_pod=$(oc get pod -n "${TRUSTEE_NAMESPACE}" -l app=kbs -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")

  if [[ -n "${kbs_pod}" ]]; then
    local log_file="${ARTIFACT_DIR:-${SHARED_DIR}}/kbs-attestation-logs.txt"
    # Strip ANSI color codes from logs for cleaner output
    oc logs "${kbs_pod}" -n "${TRUSTEE_NAMESPACE}" --since=5m 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > "${log_file}" || true

    if [[ -n "${ARTIFACT_DIR}" && "${ARTIFACT_DIR}" != "${SHARED_DIR}" ]]; then
      cp "${log_file}" "${SHARED_DIR}/kbs-attestation-logs.txt" 2>/dev/null || true
    fi

    # Show attestation patterns (RCA protocol flow)
    echo ">>> Attestation patterns (RCA protocol):"
    if grep -q "POST.*attest" "${log_file}" 2>/dev/null; then
      echo "✓ Attestation (POST /auth, POST /attest):"
      grep -E "POST.*/auth|POST.*attest" "${log_file}" | tail -4
    else
      echo "⚠ No attestation POST requests"
    fi

    if grep -q "GET.*resource" "${log_file}" 2>/dev/null; then
      echo "✓ Resource access (GET → 401 → attest → GET → 200):"
      grep "GET.*resource" "${log_file}" | tail -5
    else
      echo "⚠ No resource GET requests"
    fi
  else
    echo ">>> WARN: Could not find KBS pod"
    oc get pods -n "${TRUSTEE_NAMESPACE}" || true
  fi

  oc delete "pod/${kbs_client_pod}" -n "${kbs_client_namespace}" --ignore-not-found=true

  if [[ "${kbs_test_failed}" == "true" ]]; then
    echo ">>> ERROR: kbs-client connectivity test failed"
    return 1
  fi

  return 0
}

#========================================
# Main Execution
#========================================

echo ">>> Starting Trustee operator installation"

# Fetch helm and charts from image (function runs in subshell via $(), so
# the PATH export inside it doesn't propagate — set it here)
CHARTS_DIR=$(fetch_trustee_charts)
export CHARTS_DIR
export PATH="${SCRATCH}/bin:${PATH}"
export LD_LIBRARY_PATH="${SCRATCH}/lib:${LD_LIBRARY_PATH:-}"

# Get cluster domain
CLUSTER_DOMAIN=$(get_cluster_domain)
export CLUSTER_DOMAIN

# Install operator and operands
install_trustee_operator "${CHARTS_DIR}"
wait_for_operator
install_trustee_operands "${CHARTS_DIR}"
register_kbs_secret
wait_for_operands

# Configure and verify
get_trustee_url
create_initdata
update_env_configmap
verify_trustee_connectivity

echo ">>> Trustee operator installation complete"
echo ">>> KBS URL: ${TRUSTEE_URL}"
echo ">>> INITDATA saved to: ${SHARED_DIR}/INITDATA"
