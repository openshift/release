#!/bin/bash

set -eux

if [[ -n "${HYPERSHIFT_CLUSTER_ROLE:-}" ]]; then
  if [[ ! "${HYPERSHIFT_CLUSTER_ROLE}" =~ ^[a-z0-9-]+$ ]]; then
    echo "HYPERSHIFT_CLUSTER_ROLE must contain only lowercase letters, digits, or hyphens" >&2
    exit 1
  fi
  export KUBECONFIG="${SHARED_DIR}/management_cluster_kubeconfig_${HYPERSHIFT_CLUSTER_ROLE}"
  if [[ ! -s "${KUBECONFIG}" ]]; then
    echo "Management cluster kubeconfig ${KUBECONFIG} is missing or empty" >&2
    exit 1
  fi
fi

# Registry env defaults are literal strings, so resolve the Prow job ID marker
# here. Explicit owner IDs without the marker are left unchanged.
if [[ "${HYPERSHIFT_EXTERNAL_DNS_TXT_OWNER_ID:-}" == *'${PROW_JOB_ID}'* ]]; then
  : "${PROW_JOB_ID:?PROW_JOB_ID is required to resolve the ExternalDNS TXT owner ID}"
  HYPERSHIFT_EXTERNAL_DNS_TXT_OWNER_ID="${HYPERSHIFT_EXTERNAL_DNS_TXT_OWNER_ID//\$\{PROW_JOB_ID\}/${PROW_JOB_ID}}"
fi

EXTRA_ARGS=""
HCP_CLI="bin/hypershift"
OPERATOR_IMAGE=$HYPERSHIFT_RELEASE_LATEST

extract_hcp_cli() {
  local image=$1
  local cli_dir
  cli_dir="$(mktemp -d "${TMPDIR:-/tmp}/hs-cli.XXXXXX")"
  oc image extract "${image}" --path "/usr/bin/hypershift:${cli_dir}" \
    --registry-config=/etc/ci-pull-credentials/.dockerconfigjson \
    --filter-by-os="linux/amd64" --confirm
  chmod +x "${cli_dir}/hypershift"
  HCP_CLI="${cli_dir}/hypershift"
}

# Gangway does not strip the MULTISTAGE_PARAM_OVERRIDE_ prefix, so the HO release
# controller passes the image via the prefixed variable and we copy it here.
if [[ -n "${MULTISTAGE_PARAM_OVERRIDE_OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE:-}" ]]; then
  OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE="${MULTISTAGE_PARAM_OVERRIDE_OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE}"
fi

OVERRIDE_COUNT=0
if [[ -n "${OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE:-}" ]]; then
  OVERRIDE_COUNT=$((OVERRIDE_COUNT + 1))
fi
if [[ "${HO_MULTI}" == "true" ]]; then
  OVERRIDE_COUNT=$((OVERRIDE_COUNT + 1))
fi
if [[ "${INSTALL_FROM_LATEST}" == "true" ]]; then
  OVERRIDE_COUNT=$((OVERRIDE_COUNT + 1))
fi

if [[ ${OVERRIDE_COUNT} -gt 1 ]]; then
  echo "WARNING: Multiple image override flags are set. Precedence (highest to lowest):"
  echo "  1. OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE"
  echo "  2. HO_MULTI"
  echo "  3. INSTALL_FROM_LATEST"
fi

if [[ -n "${OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE:-}" ]]; then
  echo "WARNING: Overriding OPERATOR_IMAGE"
  echo "  Default: ${HYPERSHIFT_RELEASE_LATEST}"
  echo "  Override: ${OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE}"
  OPERATOR_IMAGE="${OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE}"
  extract_hcp_cli "${OPERATOR_IMAGE}"
elif [[ "${HO_MULTI}" == "true" ]]; then
  # extract_hcp_cli uses --filter-by-os=linux/amd64 because the step container is always amd64
  echo "WARNING: Using ACM downstream multi-arch operator image (CI pipeline builds amd64 only)"
  echo "  Default: ${HYPERSHIFT_RELEASE_LATEST}"
  echo "  Override: quay.io/acm-d/rhtap-hypershift-operator:latest"
  OPERATOR_IMAGE="quay.io/acm-d/rhtap-hypershift-operator:latest"
  extract_hcp_cli "${OPERATOR_IMAGE}"
elif [[ "${INSTALL_FROM_LATEST}" == "true" ]]; then
  # We should use the hypershift cli from the HYPERSHIFT_RELEASE_LATEST
  echo "WARNING: Extracting hcp CLI from dependency image instead of step container"
  echo "  Image: ${OPERATOR_IMAGE}"
  extract_hcp_cli "${OPERATOR_IMAGE}"
fi

# --- Helper functions for operator-image verification ---
# Defined before the install command so the operator-image artifact can be
# written early enough to survive an install failure under set -e.

# Extract a sha256 digest from an image reference or runtime imageID.
# Handles pullspec digests ("…@sha256:abc"), CRI-O runtime imageIDs
# ("docker://sha256:abc"), and returns "tag-only" or "unavailable" otherwise.
# Never emits a raw pullspec.
_safe_digest() {
  local ref="$1"
  if [[ "${ref}" == *@sha256:* ]]; then
    echo "${ref##*@}"
  elif [[ "${ref}" == docker://sha256:* ]]; then
    echo "${ref#docker://}"
  elif [[ "${ref}" == "unavailable" ]]; then
    echo "unavailable"
  else
    echo "tag-only"
  fi
}

# Extract a sha256 digest from a raw image reference for comparison.
_extract_digest() {
  local ref="$1"
  if [[ "${ref}" == *@sha256:* ]]; then
    echo "${ref##*@}"
  elif [[ "${ref}" == docker://sha256:* ]]; then
    echo "${ref#docker://}"
  else
    echo "${ref}"
  fi
}

# --- Record operator-image artifacts before the install command ---
# Writing here ensures the artifacts survive a set -e exit during install.
# SHARED_DIR is for downstream steps; ARTIFACT_DIR is the public Prow artifact.
echo "${OPERATOR_IMAGE}" > "${SHARED_DIR}/hypershift-operator-image"
# Suppress xtrace around _safe_digest so raw pullspec arguments are not logged.
{ set +x; } 2>/dev/null
_safe_digest "${OPERATOR_IMAGE}" > "${ARTIFACT_DIR}/hypershift-operator-image.txt"

# --- Verification artifact state (defaults for the EXIT trap) ---
_VERIFY_INTENDED=$(_safe_digest "${OPERATOR_IMAGE}")
_VERIFY_DEPLOYED="unavailable"
_VERIFY_POD="unavailable"
_VERIFY_OVERRIDE="false"
[[ -n "${OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE:-}" ]] && _VERIFY_OVERRIDE="true"
set -x

# EXIT trap: always emit the structured verification JSON, even on failure.
_write_verification_artifact() {
  { set +ex; } 2>/dev/null   # run to completion, suppress trace
  if [[ -n "${ARTIFACT_DIR:-}" ]]; then
    cat > "${ARTIFACT_DIR}/hypershift-operator-image-verification.json" <<TRAP_EOF
{
  "intended_digest": "${_VERIFY_INTENDED}",
  "deployed_digest": "${_VERIFY_DEPLOYED}",
  "pod_digest": "${_VERIFY_POD}",
  "override_supplied": ${_VERIFY_OVERRIDE}
}
TRAP_EOF
    echo "INFO: HyperShift Operator image verification artifact written"
    echo "  Intended: ${_VERIFY_INTENDED}"
    echo "  Deployed: ${_VERIFY_DEPLOYED}"
    echo "  Pod: ${_VERIFY_POD}"
  fi
}
trap _write_verification_artifact EXIT

INSTALL_HELP=$("${HCP_CLI}" install --help 2>&1 || true)

if [ "${TECH_PREVIEW_NO_UPGRADE}" = "true" ]; then
  EXTRA_ARGS="${EXTRA_ARGS} --tech-preview-no-upgrade"
fi

if [ "${ENABLE_STANDALONE_KARPENTER_OPERATOR}" = "true" ]; then
  EXTRA_ARGS="${EXTRA_ARGS} --enable-standalone-karpenter-operator"
fi

if [ "${ENABLE_HYPERSHIFT_OPERATOR_DEFAULTING_WEBHOOK}" = "true" ]; then
  EXTRA_ARGS="${EXTRA_ARGS} --enable-defaulting-webhook=true"
fi

if [ "${ENABLE_HYPERSHIFT_OPERATOR_VALIDATING_WEBHOOK}" = "true" ]; then
  EXTRA_ARGS="${EXTRA_ARGS} --enable-validating-webhook=true"
fi

if [ "${ENABLE_HYPERSHIFT_CERT_ROTATION_SCALE}" = "true" ]; then
  EXTRA_ARGS="${EXTRA_ARGS} --cert-rotation-scale=20m"
fi

AZURE_EXTERNAL_DNS_DOMAIN="service.hypershift.azure.devcluster.openshift.com"
if [ "${HYPERSHIFT_EXTERNAL_DNS_DOMAIN}" != "" ]; then
  AZURE_EXTERNAL_DNS_DOMAIN="${HYPERSHIFT_EXTERNAL_DNS_DOMAIN}"
fi

if [ "${AUTH_THROUGH_CERTS}" == "true" ]; then
  KEYVAULT_CLIENT_ID="$(<"${SHARED_DIR}/aks_keyvault_secrets_provider_client_id")"
  EXTRA_ARGS="${EXTRA_ARGS} --aro-hcp-key-vault-users-client-id ${KEYVAULT_CLIENT_ID}"
fi

if [ "${ENABLE_SIZE_TAGGING}" == "true" ]; then
  EXTRA_ARGS="${EXTRA_ARGS} --enable-size-tagging"
fi

if [ "${TEST_CPO_OVERRIDE}" == "1" ]; then
  EXTRA_ARGS="${EXTRA_ARGS} --enable-cpo-overrides"
fi

# Omni HyperShift: drive the CPO from the operator's own main build for the given
# MAJOR.MINOR releases. Overrides any ENABLE_OMNI_HYPERSHIFT/OMNI_HYPERSHIFT_VERSIONS
# baked into the operator image. A branch that does not set OMNI_HYPERSHIFT_VERSIONS is
# unaffected; a job that sets it against a CLI without the flag fails loud rather than
# skipping silently, which would leave the requested version untested.
if [ -n "${OMNI_HYPERSHIFT_VERSIONS:-}" ] && echo "${INSTALL_HELP}" | grep -q -- '--omni-hypershift-versions'; then
  EXTRA_ARGS="${EXTRA_ARGS} --omni-hypershift --omni-hypershift-versions=${OMNI_HYPERSHIFT_VERSIONS}"
elif [ -n "${OMNI_HYPERSHIFT_VERSIONS:-}" ]; then
  echo "OMNI_HYPERSHIFT_VERSIONS=${OMNI_HYPERSHIFT_VERSIONS} is set but the hypershift CLI does not support --omni-hypershift-versions" >&2
  exit 1
fi

# Registry overrides: a mirror step earlier in the workflow (for example
# hypershift-mirror-registry-setup) writes one source=mirror pair per line.
# Without the file nothing changes.
REGISTRY_OVERRIDES_FILE="${SHARED_DIR}/hypershift_operator_registry_overrides"
if [[ -f "${REGISTRY_OVERRIDES_FILE}" ]]; then
  if ! echo "${INSTALL_HELP}" | grep -q -- '--registry-overrides'; then
    echo "The hypershift CLI does not support --registry-overrides" >&2
    exit 1
  fi
  REGISTRY_OVERRIDES="$(grep -v '^[[:space:]]*$' "${REGISTRY_OVERRIDES_FILE}" | paste -sd, -)"
  if [[ -z "${REGISTRY_OVERRIDES}" ]]; then
    echo "${REGISTRY_OVERRIDES_FILE} has no registry override" >&2
    exit 1
  fi
  echo "Installing the HyperShift operator with --registry-overrides=${REGISTRY_OVERRIDES}"
  EXTRA_ARGS="${EXTRA_ARGS} --registry-overrides=${REGISTRY_OVERRIDES}"
fi

OCP_VERSION="$(oc adm release info "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" -a "${CLUSTER_PROFILE_DIR}/pull-secret" | grep -oP '(?<=^  Version:  ).*$' | grep -oE '^[0-9]+\.[0-9]+')"
if echo "${INSTALL_HELP}" | grep -q -- '--additional-operator-env-vars'; then
  EXTRA_ARGS="${EXTRA_ARGS} --additional-operator-env-vars=IMAGE_KUBEVIRT_CAPI_PROVIDER=quay-proxy.ci.openshift.org/openshift/ci:ocp_${OCP_VERSION}_cluster-api-provider-kubevirt"
fi

# The AWS branch appends to EXTRA_ARGS. Keep the pre-install value so a retry
# cannot duplicate those flags.
BASE_EXTRA_ARGS="${EXTRA_ARGS}"

# etcd_accepts_writes is the gate for retrying hypershift install. The failure
# mode on small management clusters is an etcd WAL stall (slow fdatasync, leader
# loss) while ODF/CNV are still reconciling. Re-applying CRDs into that stall
# times out again, so a retry has to wait until a real write succeeds.
# OpenShift clusters must also report etcd Available and not Degraded.
# Management clusters without clusteroperator/etcd (AKS) only take the write probe.
etcd_accepts_writes() {
  local co_status co_rc
  set +e
  co_status="$(oc get clusteroperator etcd --request-timeout=20s -o jsonpath='{.status.conditions[?(@.type=="Available")].status}{" "}{.status.conditions[?(@.type=="Degraded")].status}' 2>&1)"
  co_rc=$?
  set -e
  if [[ "${co_rc}" -ne 0 ]]; then
    if grep -Eq "doesn't have a resource type|no matches for kind|NotFound" <<<"${co_status}"; then
      :
    else
      echo "etcd clusteroperator check failed: ${co_status}"
      return 1
    fi
  elif [[ "${co_status}" != "True False" ]]; then
    echo "etcd clusteroperator is not healthy (${co_status})"
    return 1
  fi

  local manifest apply_rc
  manifest="$(mktemp)"
  cat > "${manifest}" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: hypershift-install-api-probe
  namespace: default
data:
  probe: "1"
EOF
  set +e
  oc apply --request-timeout=20s -f "${manifest}" >/dev/null 2>&1
  apply_rc=$?
  oc delete --request-timeout=20s -f "${manifest}" --ignore-not-found >/dev/null 2>&1
  set -e
  rm -f "${manifest}"
  return "${apply_rc}"
}

# wait_for_api_writes blocks until three consecutive write probes succeed, or
# until the caller-supplied budget in seconds is exhausted.
wait_for_api_writes() {
  local deadline=$((SECONDS + $1))
  local stable=0
  while (( SECONDS < deadline )); do
    if etcd_accepts_writes; then
      stable=$((stable + 1))
      echo "API write probe succeeded (${stable}/3)"
      if (( stable >= 3 )); then
        return 0
      fi
    else
      stable=0
    fi
    sleep 20
  done
  return 1
}

run_hypershift_install() {
  # The caller disables set -e around the pipeline. The pipeline runs in a
  # subshell, so turn it back on here and keep partial failures fatal.
  set -e
  EXTRA_ARGS="${BASE_EXTRA_ARGS}"
  case "${CLOUD_PROVIDER}" in
  AWS)
    if echo "${INSTALL_HELP}" | grep -q -- '--scale-from-zero-provider'; then
      EXTRA_ARGS="${EXTRA_ARGS} --scale-from-zero-provider aws --scale-from-zero-creds=/etc/hypershift-pool-aws-credentials/credentials"
    fi

    AWS_EXTERNAL_DNS_ARGS="--external-dns-provider=aws \
      --external-dns-credentials=/etc/hypershift-pool-aws-credentials/credentials \
      --external-dns-domain-filter=service.ci.hypershift.devcluster.openshift.com"
    if [[ -n "${HYPERSHIFT_EXTERNAL_DNS_TXT_OWNER_ID}" ]]; then
      if ! echo "${INSTALL_HELP}" | grep -q -- '--external-dns-txt-owner-id'; then
        echo "The hypershift CLI does not support --external-dns-txt-owner-id" >&2
        exit 1
      fi
      AWS_EXTERNAL_DNS_ARGS="${AWS_EXTERNAL_DNS_ARGS} --external-dns-txt-owner-id=${HYPERSHIFT_EXTERNAL_DNS_TXT_OWNER_ID}"
    fi

    "${HCP_CLI}" install --hypershift-image="${OPERATOR_IMAGE}" \
    --oidc-storage-provider-s3-credentials=/etc/hypershift-pool-aws-credentials/credentials \
    --oidc-storage-provider-s3-bucket-name=hypershift-ci-oidc \
    --oidc-storage-provider-s3-region=us-east-1 \
    --platform-monitoring=All \
    --enable-ci-debug-output \
    --private-platform=AWS \
    --aws-private-creds=/etc/hypershift-pool-aws-credentials/credentials \
    --aws-private-region="${HYPERSHIFT_AWS_REGION}" \
    ${AWS_EXTERNAL_DNS_ARGS} \
    --wait-until-available \
    ${EXTRA_ARGS}
    ;;

  Azure)
    # AKS-specific setup (AKS is always Azure)
    if [ "${AKS}" == "true" ]; then
      oc delete secret azure-config-file --namespace "default" --ignore-not-found=true
      oc create secret generic azure-config-file --namespace "default" --from-file=etc/hypershift-aks-e2e-dns-credentials/credentials.json
      oc apply -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_servicemonitors.yaml
      oc apply -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_prometheusrules.yaml
      oc apply -f https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_podmonitors.yaml
      oc apply -f https://raw.githubusercontent.com/openshift/api/6bababe9164ea6c78274fd79c94a3f951f8d5ab2/route/v1/zz_generated.crd-manifests/routes.crd.yaml
    fi

    AZURE_MANAGED_SERVICE_ARGS="--managed-service=ARO-HCP"
    AZURE_EXTERNAL_DNS_ARGS="--external-dns-provider=azure \
      --external-dns-credentials=/etc/hypershift-aks-e2e-dns-credentials/credentials.json \
      --external-dns-domain-filter=${AZURE_EXTERNAL_DNS_DOMAIN}"

    if [ "${AZURE_SELF_MANAGED}" == "true" ]; then
      AZURE_MANAGED_SERVICE_ARGS=""
      if [[ "${AZURE_EXTERNAL_DNS_DOMAIN}" != *"aks-e2e"* ]] && [ -f "/etc/hypershift-ci-jobs-self-managed-azure-e2e/dns-creds.json" ]; then
        AZURE_EXTERNAL_DNS_ARGS="--external-dns-provider=azure \
          --external-dns-credentials=/etc/hypershift-ci-jobs-self-managed-azure-e2e/dns-creds.json \
          --external-dns-domain-filter=${AZURE_EXTERNAL_DNS_DOMAIN}"
      fi

      # Enable Azure private platform support (Private Link Services) if credentials and resource group are provided.
      # Values can come from env vars or from SHARED_DIR files written by the
      # hypershift-azure-setup-private-link step.
      PLS_RG="${AZURE_PLS_RESOURCE_GROUP:-}"
      if [ -z "${PLS_RG}" ] && [ -f "${SHARED_DIR}/azure_pls_resource_group" ]; then
        PLS_RG="$(cat "${SHARED_DIR}/azure_pls_resource_group")"
      fi
      PRIVATE_CREDS="${AZURE_PRIVATE_CREDS_FILE:-}"
      if [ -z "${PRIVATE_CREDS}" ] && [ -f "${SHARED_DIR}/azure_private_link_creds_file" ]; then
        PRIVATE_CREDS="$(cat "${SHARED_DIR}/azure_private_link_creds_file")"
      fi
      if [ -n "${PRIVATE_CREDS}" ] && [ -f "${PRIVATE_CREDS}" ] && [ -n "${PLS_RG}" ]; then
        AZURE_MANAGED_SERVICE_ARGS="--private-platform=Azure \
          --azure-private-creds=${PRIVATE_CREDS} \
          --azure-pls-resource-group=${PLS_RG}"
      fi
    fi

    "${HCP_CLI}" install --hypershift-image="${OPERATOR_IMAGE}" \
    ${AZURE_MANAGED_SERVICE_ARGS} \
    ${AZURE_EXTERNAL_DNS_ARGS} \
    --platform-monitoring=All \
    --enable-ci-debug-output \
    --pull-secret=/etc/ci-pull-credentials/.dockerconfigjson \
    --wait-until-available \
    ${EXTRA_ARGS}
    ;;

  GCP)
  # The kubeconfig from hypershift-gcp-gke-provision uses a static access token,
  # so no gcloud/auth-plugin installation is needed here.

  # Read GCP environment variables from SHARED_DIR (saved by hypershift-gcp-gke-provision)
  # These are required by the operator's GCPPrivateServiceConnect controller
  GCP_PROJECT_ID="$(<"${SHARED_DIR}/control-plane-project-id")"
  GCP_REGION_VALUE="$(<"${SHARED_DIR}/gcp-region")"

  # CI DNS config (read from SHARED_DIR since hypershift-install is a shared step)
  HYPERSHIFT_CI_PROJECT="$(<"${SHARED_DIR}/hypershift-ci-project")"
  HYPERSHIFT_CI_DNS_DOMAIN="$(<"${SHARED_DIR}/hypershift-ci-dns-domain")"

  # Shared install flags, reused for both the feature-detection render below
  # and the real install so they can never drift apart.
  CMD_ARGS=(
    --hypershift-image="${OPERATOR_IMAGE}"
    --external-dns-provider=google
    --external-dns-domain-filter="${HYPERSHIFT_CI_DNS_DOMAIN}"
    --external-dns-google-project="${HYPERSHIFT_CI_PROJECT}"
    --private-platform=GCP
    --gcp-project="${GCP_PROJECT_ID}"
    --gcp-region="${GCP_REGION_VALUE}"
    --platform-monitoring=All
    --enable-ci-debug-output
    --pull-secret=/etc/ci-pull-credentials/.dockerconfigjson
  )

  # Older hypershift branches don't bundle the DNSEndpoint CRD (openshift/hypershift#9433).
  # Detect via the operator's own render output instead of branching on version,
  # so behavior always tracks what install would actually do.
  # Captured separately from the grep so a failed render (as opposed to a
  # successful render simply missing the CRD) surfaces as a hard failure
  # instead of silently falling through to the manual-apply branch.
  RENDERED_CRDS="$("${HCP_CLI}" install render --outputs=crds "${CMD_ARGS[@]}")"
  if ! echo "${RENDERED_CRDS}" | grep -q 'name: dnsendpoints.externaldns.k8s.io'; then
    echo "DNSEndpoint CRD not bundled by this hypershift version, installing manually..."
    # Pinned to the commit tagged v0.15.0 (immutable, unlike the mutable tag ref).
    oc apply -f https://raw.githubusercontent.com/kubernetes-sigs/external-dns/bf70e3f0acbfbf2fce0bc71a4ca2fd6850de4903/docs/contributing/crd-source/crd-manifest.yaml
  fi

  # Install HyperShift operator
  # The --pull-secret flag creates the pull-secret in the hypershift namespace
  "${HCP_CLI}" install "${CMD_ARGS[@]}" \
  --wait-until-available \
  ${EXTRA_ARGS}     ;;

  *)
    "${HCP_CLI}" install --hypershift-image="${OPERATOR_IMAGE}" \
    --platform-monitoring=All \
    --enable-ci-debug-output \
    --pull-secret=/etc/ci-pull-credentials/.dockerconfigjson \
    --wait-until-available \
    ${EXTRA_ARGS}
    ;;
  esac
}

# hypershift install is server-side apply, so re-running it after a partial CRD
# apply is safe. Retry only the etcd/apiserver timeouts seen when the management
# cluster loses its etcd leader mid-apply. Wait for writes to succeed first so
# the retry does not add another CRD burst to an already stalled etcd.
# The happy path is a single attempt. The 30m budget applies only after a
# transient failure, which on the kubevirt baremetal jobs is enough for etcd to
# recover from the ODF/CNV reconciliation stall.
INSTALL_LOG="$(mktemp)"
INSTALL_ATTEMPTS=3
INSTALL_RC=1
RETRY_DEADLINE=0
for attempt in $(seq 1 "${INSTALL_ATTEMPTS}"); do
  set +e
  run_hypershift_install 2>&1 | tee "${INSTALL_LOG}"
  INSTALL_RC=${PIPESTATUS[0]}
  set -e
  if [[ "${INSTALL_RC}" -eq 0 ]]; then
    break
  fi
  if ! grep -Eq 'etcdserver: request timed out|etcdserver: leader changed|context deadline exceeded|the server is currently unable to handle the request|etcdserver: too many requests|http2: client connection lost|connection reset by peer' "${INSTALL_LOG}"; then
    echo "HyperShift install failed with a non-retryable error"
    rm -f "${INSTALL_LOG}"
    exit "${INSTALL_RC}"
  fi
  if [[ "${attempt}" -eq "${INSTALL_ATTEMPTS}" ]]; then
    echo "HyperShift install failed after ${INSTALL_ATTEMPTS} attempts on a transient etcd/API error"
    rm -f "${INSTALL_LOG}"
    exit "${INSTALL_RC}"
  fi
  if [[ "${RETRY_DEADLINE}" -eq 0 ]]; then
    RETRY_DEADLINE=$((SECONDS + 1800))
  fi
  remaining=$((RETRY_DEADLINE - SECONDS))
  if (( remaining <= 0 )); then
    echo "HyperShift install retry budget exhausted"
    rm -f "${INSTALL_LOG}"
    exit "${INSTALL_RC}"
  fi
  echo "HyperShift install hit a transient etcd/API error (attempt ${attempt}/${INSTALL_ATTEMPTS}). Waiting up to ${remaining}s for etcd to accept writes before retrying."
  if ! wait_for_api_writes "${remaining}"; then
    echo "etcd did not accept writes before the retry budget elapsed"
    rm -f "${INSTALL_LOG}"
    exit "${INSTALL_RC}"
  fi
done
rm -f "${INSTALL_LOG}"

# --- Post-install operator image verification ---
# Update the verification state with data from the live deployment. The EXIT
# trap (registered before the install) writes the JSON artifact on any exit,
# so these values are captured even if a later command fails.
# Disable xtrace so raw pullspecs and imageIDs are never logged.
[[ $- == *x* ]] && _XTRACE_WAS_ON=true || _XTRACE_WAS_ON=false
set +x

# Query the actual deployed operator from the management cluster.
# Role-specific installs keep the management cluster kubeconfig selected above.
# Without a role, prefer the kubeconfig written by the nested-management-cluster
# setup chain and fall back to the default KUBECONFIG.
VERIFY_KUBECONFIG="${KUBECONFIG:-}"
if [[ -z "${HYPERSHIFT_CLUSTER_ROLE:-}" && -f "${SHARED_DIR}/management_cluster_kubeconfig" ]]; then
  VERIFY_KUBECONFIG="${SHARED_DIR}/management_cluster_kubeconfig"
fi

DEPLOYED_IMAGE="unavailable"
POD_IMAGE_ID="unavailable"

if [[ -n "${VERIFY_KUBECONFIG}" ]] && [[ -f "${VERIFY_KUBECONFIG}" ]]; then
  # Select the "operator" container by name (not positional index) to avoid reading
  # a sidecar when container ordering varies.
  DEPLOYED_IMAGE=$(oc --kubeconfig="${VERIFY_KUBECONFIG}" get deployment -n hypershift operator \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="operator")].image}' 2>/dev/null) || DEPLOYED_IMAGE="unavailable"
  # Select the newest Running operator pod by creation time and read the "operator"
  # container's imageID by name. During a deployment rollout the newest Running pod
  # belongs to the current ReplicaSet revision; sorting by creationTimestamp avoids
  # reading a stale imageID from an old-revision pod that has not yet terminated.
  # Pending, completed, or terminating pods are excluded by the phase filter.
  POD_IMAGE_ID=$(oc --kubeconfig="${VERIFY_KUBECONFIG}" get pods -n hypershift -l app=operator \
    --field-selector=status.phase=Running --sort-by=.metadata.creationTimestamp \
    -o jsonpath='{range .items[*]}{.status.containerStatuses[?(@.name=="operator")].imageID}{"\n"}{end}' 2>/dev/null \
    | tail -1) || POD_IMAGE_ID="unavailable"
  # Normalize empty oc output (exit 0 with no matching jsonpath result) to "unavailable".
  [[ -z "${DEPLOYED_IMAGE}" ]] && DEPLOYED_IMAGE="unavailable"
  [[ -z "${POD_IMAGE_ID}" ]] && POD_IMAGE_ID="unavailable"
fi

# Update the verification state for the EXIT trap.
_VERIFY_DEPLOYED=$(_safe_digest "${DEPLOYED_IMAGE}")
_VERIFY_POD=$(_safe_digest "${POD_IMAGE_ID}")

# When an explicit override was supplied, verify the deployment converged to the
# intended image. Digest-pinned overrides (image@sha256:…) require a matching
# deployed digest — exit non-zero when the deployed digest cannot be resolved or
# does not match. Tag-only overrides have no immutable digest to compare, so
# verification is explicitly skipped with an informational message. Ordinary e2e
# jobs that use the default pipeline image are unaffected.
if [[ "${_VERIFY_OVERRIDE}" == "true" ]]; then
  # Extract sha256 digest from the intended override image if it contains one.
  INTENDED_DIGEST=$(_extract_digest "${OVERRIDE_HYPERSHIFT_OPERATOR_IMAGE}")

  if [[ "${INTENDED_DIGEST}" == sha256:* ]]; then
    # Override is digest-pinned — deployed digest must be resolvable and matching.
    DEPLOYED_DIGEST=$(_extract_digest "${POD_IMAGE_ID}")
    if [[ "${DEPLOYED_DIGEST}" != sha256:* ]]; then
      echo "ERROR: HyperShift Operator image digest could not be verified"
      echo "  Intended digest: ${INTENDED_DIGEST}"
      echo "  Pod digest: $(_safe_digest "${POD_IMAGE_ID}")"
      # Restore xtrace before exiting so post-step cleanup is visible.
      ${_XTRACE_WAS_ON} && set -x || true
      exit 1
    elif [[ "${INTENDED_DIGEST}" != "${DEPLOYED_DIGEST}" ]]; then
      echo "ERROR: HyperShift Operator image digest mismatch"
      echo "  Intended digest: ${INTENDED_DIGEST}"
      echo "  Deployed digest: ${DEPLOYED_DIGEST}"
      # Restore xtrace before exiting so post-step cleanup is visible.
      ${_XTRACE_WAS_ON} && set -x || true
      exit 1
    else
      echo "INFO: HyperShift Operator image digest verified"
      echo "  Digest: ${DEPLOYED_DIGEST}"
    fi
  else
    # Override is tag-only — no immutable digest to compare.
    echo "INFO: digest verification skipped (tag-only override, no immutable digest to compare)"
  fi
fi

# Restore xtrace to its previous state.
${_XTRACE_WAS_ON} && set -x || true
