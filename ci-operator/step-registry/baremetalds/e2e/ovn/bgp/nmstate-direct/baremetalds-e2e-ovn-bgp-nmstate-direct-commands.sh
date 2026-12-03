#!/bin/bash
#
# Deploy kubernetes-nmstate directly from pinned openshift/kubernetes-nmstate
# sources, without an OLM catalog. No CatalogSource, Subscription,
# OperatorGroup or ClusterServiceVersion is created. See the ref documentation
# for how the pinned inputs below were verified.
#
set -o nounset
set -o errexit
set -o pipefail

# ---------------------------------------------------------------------------
# Pinned inputs. They form one verified tuple and must be updated together:
# the chart render embedded below and the CRD come from NMSTATE_SOURCE_COMMIT,
# and the operator and handler images were built from that same commit and
# promoted by a single CI run.
# ---------------------------------------------------------------------------
readonly NMSTATE_SOURCE_REPO="openshift/kubernetes-nmstate"
readonly NMSTATE_SOURCE_COMMIT="e45cc7a233e0f67fd0e5b0cf8f6996fbe280828e"
readonly NMSTATE_CRD_PATH="deploy/crds/nmstate.io_nmstates.yaml"
readonly NMSTATE_CRD_SHA256="c5ec62e75fed99d023a9747256675aa2da8511dd81eed072932c5e38dabec291"
# Built from main@e45cc7a2 and promoted by
# branch-ci-openshift-kubernetes-nmstate-main-images build 2128249950616686592.
# The *_AMD64 values are the linux/amd64 entries of the manifest lists.
readonly NMSTATE_OPERATOR_IMAGE="quay-proxy.ci.openshift.org/openshift/ci@sha256:1e3c01448c2ffa018f1e22940d400a5ad08672fa6e99e24eb2d593d918ffde89"
readonly NMSTATE_OPERATOR_IMAGE_AMD64="sha256:0e30eeb3214234b15c14493c2c72d49e567fa20e5d45bb927a6912b52ebaba9b"
readonly NMSTATE_HANDLER_IMAGE="quay-proxy.ci.openshift.org/openshift/ci@sha256:9a9ac0d7394350833f0e40c7c80213c5e0bf54e136b666813a022f5c44026eca"
readonly NMSTATE_HANDLER_IMAGE_AMD64="sha256:cbf70112c578a0d412c02ae2945618d284d0920a7831552883e4f05ebe2c2287"
# Console plugin that the operator deploys on OpenShift (PLUGIN_IMAGE). Built
# from openshift/nmstate-console-plugin main@65ef0a68 and promoted by
# branch-ci-openshift-nmstate-console-plugin-main-images build 2128236985553260544.
readonly NMSTATE_PLUGIN_IMAGE="quay-proxy.ci.openshift.org/openshift/ci@sha256:49372f4d6f78eae8cbf834ca716b6156ff786d9dd1b28e9e763a17dc1f6bbb2e"
readonly NMSTATE_PLUGIN_IMAGE_AMD64="sha256:4bb735fca60396285a9466229b4161a83fbf1a203080d5f9cc66778ef0c17b6a"

readonly NMSTATE_NAMESPACE="openshift-nmstate"
readonly FIELD_MANAGER="nmstate-direct-deploy"

# Time bounds in seconds. Every wait is capped both by its own bound and by
# the time left before an overall deadline of STEP_BUDGET seconds, measured
# from the start of the script. A single API call is bounded by
# API_CALL_TIMEOUT (killed 10s later at most) and retried at most
# API_CALL_ATTEMPTS times while the deadline allows. Past the deadline, a
# polling loop can still run one sleep and one call (80s), and the diagnostics
# take at most 6 calls of DIAGNOSTIC_CALL_TIMEOUT plus a 5s kill grace (120s).
# The worst case of about 46 minutes stays below the 50 minute step timeout,
# so a failure is reported by this script with diagnostics rather than by a
# kill.
readonly STEP_BUDGET=2520
readonly CRD_ESTABLISHED_TIMEOUT=120
readonly OPERATOR_ROLLOUT_TIMEOUT=300
readonly OBJECT_CREATION_TIMEOUT=180
readonly HANDLER_ROLLOUT_TIMEOUT=600
readonly WEBHOOK_ROLLOUT_TIMEOUT=300
readonly NMSTATE_AVAILABLE_TIMEOUT=300
readonly NODE_NETWORK_STATE_TIMEOUT=180
readonly API_CALL_TIMEOUT=60
readonly API_CALL_ATTEMPTS=3
readonly DIAGNOSTIC_CALL_TIMEOUT=15

readonly OUT_DIR="${ARTIFACT_DIR:?ARTIFACT_DIR must be set}/nmstate-direct"
readonly MANIFEST_DIR="${OUT_DIR}/manifests"
readonly DEADLINE=$((SECONDS + STEP_BUDGET))
WORK_DIR=""
CLUSTER_REACHED=false
COMPLETED=false
BOUND=0

ts() {
    date -u +'%Y-%m-%dT%H:%M:%SZ'
}

log() {
    echo "[$(ts)] $*"
}

fail() {
    echo "[$(ts)] ERROR: $*" >&2
    exit 1
}

# Keep API endpoints, host names and addresses out of the publicly retained
# logs: oc errors can contain the API URL and the kubeconfig proxy address.
redact_stream() {
    sed -E -e 's#[a-zA-Z][a-zA-Z0-9+.-]*://[^[:space:]"]+#<url>#g' \
        -e 's#\[[0-9a-fA-F:.]+\](:[0-9]+)?#<address>#g' \
        -e 's#([0-9]{1,3}\.){3}[0-9]{1,3}(:[0-9]+)?#<address>#g' \
        -e 's#(lookup|dial tcp|dial udp) [^[:space:]<]+#\1 <host>#g'
}

# Redact a captured error and keep its last line.
redact() {
    redact_stream <<< "$1" | tail -n 1
}

# Set BOUND to the smaller of $1 and the time left before the deadline.
bound() {
    local remaining=$((DEADLINE - SECONDS))
    (( remaining > 0 )) || fail "the overall budget of ${STEP_BUDGET}s is exhausted"
    BOUND=$(( $1 < remaining ? $1 : remaining ))
}

# Run a command and print its stderr redacted, after it finishes.
run_redacted() {
    local rc=0 stderr_file
    stderr_file=$(mktemp "${WORK_DIR}/stderr.XXXXXX")
    "$@" 2> "${stderr_file}" || rc=$?
    redact_stream < "${stderr_file}" >&2
    rm -f "${stderr_file}"
    return "${rc}"
}

oc_call() {
    run_redacted timeout -k 10 "${API_CALL_TIMEOUT}" oc "$@"
}

# Idempotent API call (a read or a server-side apply), retried to ride out
# transient API errors. Prints the output of the successful attempt.
oc_retry() {
    local attempt output
    for (( attempt = 1; attempt <= API_CALL_ATTEMPTS; attempt++ )); do
        (( SECONDS < DEADLINE )) || return 1
        if output=$(oc_call "$@"); then
            printf '%s\n' "${output}"
            return 0
        fi
        (( attempt == API_CALL_ATTEMPTS )) || sleep 10
    done
    return 1
}

collect_state() {
    local dir="${OUT_DIR}/state"
    mkdir -p "${dir}"
    timeout -k 5 "${DIAGNOSTIC_CALL_TIMEOUT}" oc get nmstates.nmstate.io -o yaml > "${dir}/nmstates.yaml" 2>&1
    timeout -k 5 "${DIAGNOSTIC_CALL_TIMEOUT}" oc get deployments.apps,daemonsets.apps,pods -n "${NMSTATE_NAMESPACE}" -o wide > "${dir}/workloads.txt" 2>&1
    timeout -k 5 "${DIAGNOSTIC_CALL_TIMEOUT}" oc get deployments.apps,daemonsets.apps -n "${NMSTATE_NAMESPACE}" -o yaml > "${dir}/workloads.yaml" 2>&1
    timeout -k 5 "${DIAGNOSTIC_CALL_TIMEOUT}" oc get events -n "${NMSTATE_NAMESPACE}" --sort-by=.lastTimestamp > "${dir}/events.txt" 2>&1
    timeout -k 5 "${DIAGNOSTIC_CALL_TIMEOUT}" oc get nodenetworkstates.nmstate.io -o custom-columns=NAME:.metadata.name,UPDATED:.status.lastSuccessfulUpdateTime > "${dir}/nodenetworkstates.txt" 2>&1
    timeout -k 5 "${DIAGNOSTIC_CALL_TIMEOUT}" oc logs -n "${NMSTATE_NAMESPACE}" deployment/nmstate-operator --tail=1000 > "${dir}/nmstate-operator.log" 2>&1
}

on_exit() {
    local rc=$?
    set +e
    trap - EXIT
    # A signal can end the script with status 0 inside this trap.
    if (( rc == 0 )) && [[ "${COMPLETED}" != "true" ]]; then
        rc=1
    fi
    if [[ "${CLUSTER_REACHED}" == "true" ]]; then
        collect_state
    fi
    if [[ -n "${WORK_DIR}" ]]; then
        rm -rf "${WORK_DIR}"
    fi
    if (( rc != 0 )); then
        echo "[$(ts)] NMState direct deployment failed (exit ${rc}); artifacts are in ${OUT_DIR}" >&2
    fi
    exit "${rc}"
}

require_tools() {
    local tool
    for tool in oc curl sha256sum timeout awk grep sed sort tail mktemp; do
        command -v "${tool}" > /dev/null || fail "required tool '${tool}' is not available in the step image"
    done
    # Without a kubeconfig oc would fall back to the CI pod's own service account.
    [[ -r "${KUBECONFIG:-}" ]] || fail "KUBECONFIG must point to a readable kubeconfig of the cluster under test"
}

# Fail before any cluster access when a pin is missing, mutable or malformed.
validate_pins() {
    local image_re='^quay-proxy\.ci\.openshift\.org/openshift/ci@sha256:[0-9a-f]{64}$'
    local digest_re='^sha256:[0-9a-f]{64}$'
    local value
    [[ "${NMSTATE_SOURCE_COMMIT}" =~ ^[0-9a-f]{40}$ ]] || fail "NMSTATE_SOURCE_COMMIT must be a full 40-character commit SHA"
    [[ "${NMSTATE_CRD_SHA256}" =~ ^[0-9a-f]{64}$ ]] || fail "NMSTATE_CRD_SHA256 must be a sha256 hex digest"
    for value in "${NMSTATE_OPERATOR_IMAGE}" "${NMSTATE_HANDLER_IMAGE}" "${NMSTATE_PLUGIN_IMAGE}"; do
        [[ "${value}" =~ ${image_re} ]] || fail "image '${value}' is not an immutable digest pullspec"
    done
    for value in "${NMSTATE_OPERATOR_IMAGE_AMD64}" "${NMSTATE_HANDLER_IMAGE_AMD64}" "${NMSTATE_PLUGIN_IMAGE_AMD64}"; do
        [[ "${value}" =~ ${digest_re} ]] || fail "'${value}' is not a sha256 digest"
    done
}

# Output of the openshift/kubernetes-nmstate chart (charts/kubernetes-nmstate)
# at NMSTATE_SOURCE_COMMIT, rendered with helm v3.16.2:
#   helm template nmstate charts/kubernetes-nmstate \
#     --namespace openshift-nmstate --set createNamespace=true \
#     --set nmstate.enabled=false \
#     --set-string operator.image=<NMSTATE_OPERATOR_IMAGE> \
#     --set-string operator.pullPolicy=IfNotPresent \
#     --set-string handler.image=<NMSTATE_HANDLER_IMAGE> \
#     --set-string handler.imageEnvVar=HANDLER_IMAGE \
#     --set-string handler.pullPolicy=IfNotPresent \
#     --set-string handler.namespace=openshift-nmstate \
#     --set-string handler.prefix= \
#     --set-string plugin.image=<NMSTATE_PLUGIN_IMAGE> \
#     --set-string monitoring.namespace=openshift-monitoring
# handler.imageEnvVar=HANDLER_IMAGE is the downstream setting from the
# repository's Makefile.overrides; the operator at this commit reads
# HANDLER_IMAGE. Do not edit by hand: re-render from the pinned commit.
write_operator_manifests() {
    cat > "$1" << 'EOF_NMSTATE_OPERATOR_MANIFESTS'
---
# Source: kubernetes-nmstate/templates/namespace.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: "openshift-nmstate"
  labels:
    name: "openshift-nmstate"
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: privileged
    pod-security.kubernetes.io/warn: privileged
---
# Source: kubernetes-nmstate/templates/service_account.yaml
kind: ServiceAccount
apiVersion: v1
metadata:
  name: nmstate-operator
  namespace: "openshift-nmstate"
  labels:
    nmstate.io: ""
---
# Source: kubernetes-nmstate/templates/role.yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: nmstate-operator
rules:
- apiGroups:
  - ""
  resources:
  - configmaps
  - endpoints
  - events
  - serviceaccounts
  - services
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - ""
  resources:
  - namespaces
  verbs:
  - create
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - ""
  resources:
  - nodes
  verbs:
  - get
  - list
- apiGroups:
  - ""
  resources:
  - pods
  verbs:
  - get
  - list
  - watch
- apiGroups:
  - ""
  resources:
  - secrets
  verbs:
  - delete
  - get
  - list
  - watch
- apiGroups:
  - admissionregistration.k8s.io
  resources:
  - mutatingwebhookconfigurations
  - validatingadmissionpolicies
  - validatingadmissionpolicybindings
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - apiextensions.k8s.io
  resources:
  - customresourcedefinitions
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - apps
  resources:
  - daemonsets
  - deployments
  - replicasets
  - statefulsets
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - config.openshift.io
  resources:
  - apiservers
  verbs:
  - get
  - list
  - watch
- apiGroups:
  - console.openshift.io
  resources:
  - consoleplugins
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - monitoring.coreos.com
  resources:
  - prometheusrules
  - servicemonitors
  verbs:
  - create
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - networking.k8s.io
  resources:
  - networkpolicies
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - nmstate.io
  resources:
  - nmstates
  - nodenetworkconfigurationenactments
  - nodenetworkconfigurationpolicies
  - nodenetworkstates
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - nmstate.io
  resources:
  - nmstates/finalizers
  verbs:
  - update
- apiGroups:
  - nmstate.io
  resources:
  - nmstates/status
  - nodenetworkconfigurationenactments/status
  - nodenetworkconfigurationpolicies/status
  - nodenetworkstates/status
  verbs:
  - get
  - patch
  - update
- apiGroups:
  - operator.openshift.io
  resources:
  - consoles
  verbs:
  - get
  - list
  - update
  - watch
- apiGroups:
  - policy
  resources:
  - poddisruptionbudgets
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - rbac.authorization.k8s.io
  resources:
  - clusterrolebindings
  - rolebindings
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
- apiGroups:
  - rbac.authorization.k8s.io
  resources:
  - clusterroles
  - roles
  verbs:
  - bind
  - create
  - delete
  - escalate
  - get
  - list
  - patch
  - update
  - watch
---
# Source: kubernetes-nmstate/templates/role_binding.yaml
kind: ClusterRoleBinding
apiVersion: rbac.authorization.k8s.io/v1
metadata:
  name: nmstate-operator
subjects:
- kind: ServiceAccount
  name: nmstate-operator
  namespace: "openshift-nmstate"
roleRef:
  kind: ClusterRole
  name: nmstate-operator
  apiGroup: rbac.authorization.k8s.io
---
# Source: kubernetes-nmstate/templates/operator.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nmstate-operator
  namespace: "openshift-nmstate"
  labels:
    app: kubernetes-nmstate-operator
spec:
  replicas: 1
  selector:
    matchLabels:
      name: kubernetes-nmstate-operator
  template:
    metadata:
      annotations:
        target.workload.openshift.io/management: |
          {"effect": "PreferredDuringScheduling"}
      labels:
        app: kubernetes-nmstate-operator
        name: kubernetes-nmstate-operator
    spec:
      serviceAccountName: nmstate-operator
      tolerations:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
          effect: NoSchedule
        - key: node-role.kubernetes.io/master
          operator: Exists
          effect: NoSchedule
      affinity:
        nodeAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
          - weight: 10
            preference:
              matchExpressions:
              - key: node-role.kubernetes.io/control-plane
                operator: Exists
      priorityClassName: system-cluster-critical
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: nmstate-operator
          args:
          - --zap-time-encoding=iso8601
          image: "quay-proxy.ci.openshift.org/openshift/ci@sha256:1e3c01448c2ffa018f1e22940d400a5ad08672fa6e99e24eb2d593d918ffde89"
          imagePullPolicy: "IfNotPresent"
          command:
          - manager
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop:
              - ALL
          readinessProbe:
            httpGet:
              path: /readyz
              port: healthprobe
            initialDelaySeconds: 10
            periodSeconds: 10
            timeoutSeconds: 1
            successThreshold: 1
            failureThreshold: 3
          livenessProbe:
            httpGet:
              path: /healthz
              port: healthprobe
            initialDelaySeconds: 10
            periodSeconds: 10
            timeoutSeconds: 1
            successThreshold: 1
            failureThreshold: 3
          ports:
            - containerPort: 8081
              name: healthprobe
          resources:
            requests:
              cpu: "60m"
              memory: "30Mi"
            limits:
              cpu: "500m"
              memory: "1Gi"
          terminationMessagePolicy: FallbackToLogsOnError
          env:
            - name: WATCH_NAMESPACE
              value: ""
            - name: OPERATOR_NAME
              value: "kubernetes-nmstate-operator"
            - name: ENABLE_PROFILER
              value: "False"
            - name: PROFILER_PORT
              value: "6060"
            - name: RUN_OPERATOR
              value: ""
            - name: HANDLER_IMAGE
              value: "quay-proxy.ci.openshift.org/openshift/ci@sha256:9a9ac0d7394350833f0e40c7c80213c5e0bf54e136b666813a022f5c44026eca"
            - name: HANDLER_IMAGE_PULL_POLICY
              value: "IfNotPresent"
            - name: HANDLER_NAMESPACE
              value: "openshift-nmstate"
            - name: PLUGIN_IMAGE
              value: "quay-proxy.ci.openshift.org/openshift/ci@sha256:49372f4d6f78eae8cbf834ca716b6156ff786d9dd1b28e9e763a17dc1f6bbb2e"
            - name: MONITORING_NAMESPACE
              value: "openshift-monitoring"
            - name: OPERATOR_NAMESPACE
              value: "openshift-nmstate"
EOF_NMSTATE_OPERATOR_MANIFESTS
}

# The same chart with nmstate.enabled=true and
# --show-only templates/nmstate.yaml: the single NMState instance named
# "nmstate" that makes the operator deploy the handler.
write_nmstate_cr() {
    cat > "$1" << 'EOF_NMSTATE_CR'
---
# Source: kubernetes-nmstate/templates/nmstate.yaml
apiVersion: nmstate.io/v1
kind: NMState
metadata:
  name: nmstate
EOF_NMSTATE_CR
}

# Print the value of the env entry named $2 from rendered manifest $1.
rendered_env_value() {
    awk -v name="$2" '
        $0 ~ "^[[:space:]]*- name: " name "$" {
            getline
            sub(/^[[:space:]]*value: /, "")
            gsub(/"/, "")
            print
            exit
        }' "$1"
}

verify_rendered_manifests() {
    local operator_manifests=$1 nmstate_cr=$2 images rc=0
    images=$(awk '$1 == "image:" { gsub(/"/, "", $2); print $2 }' "${operator_manifests}" | sort -u)
    [[ "${images}" == "${NMSTATE_OPERATOR_IMAGE}" ]] || fail "rendered operator manifests reference unexpected images: ${images}"
    [[ "$(rendered_env_value "${operator_manifests}" HANDLER_IMAGE)" == "${NMSTATE_HANDLER_IMAGE}" ]] || fail "rendered HANDLER_IMAGE does not match the pinned handler image"
    [[ "$(rendered_env_value "${operator_manifests}" PLUGIN_IMAGE)" == "${NMSTATE_PLUGIN_IMAGE}" ]] || fail "rendered PLUGIN_IMAGE does not match the pinned plugin image"
    [[ "$(rendered_env_value "${operator_manifests}" HANDLER_NAMESPACE)" == "${NMSTATE_NAMESPACE}" ]] || fail "rendered HANDLER_NAMESPACE is not ${NMSTATE_NAMESPACE}"
    grep -Eq '^kind: (CatalogSource|Subscription|OperatorGroup|ClusterServiceVersion|InstallPlan)$' "${operator_manifests}" "${nmstate_cr}" || rc=$?
    case "${rc}" in
        0) fail "rendered manifests contain OLM objects, but this step must not use a catalog" ;;
        1) ;;
        *) fail "cannot scan the rendered manifests" ;;
    esac
}

fetch_crd() {
    local destination=$1 download actual
    local url="https://raw.githubusercontent.com/${NMSTATE_SOURCE_REPO}/${NMSTATE_SOURCE_COMMIT}/${NMSTATE_CRD_PATH}"
    download="${WORK_DIR}/crd.yaml"
    log "Fetching the NMState CRD from ${url}"
    curl --fail --silent --show-error --location --proto '=https' \
        --retry 3 --retry-delay 5 --retry-all-errors \
        --connect-timeout 20 --max-time 60 \
        --output "${download}" "${url}" || fail "could not download ${url}"
    actual=$(sha256sum "${download}" | awk '{print $1}')
    if [[ "${actual}" != "${NMSTATE_CRD_SHA256}" ]]; then
        mv "${download}" "${OUT_DIR}/rejected-nmstate.io_nmstates.yaml"
        fail "NMState CRD checksum mismatch: expected ${NMSTATE_CRD_SHA256}, got ${actual} (kept as rejected-nmstate.io_nmstates.yaml)"
    fi
    mv "${download}" "${destination}"
    log "NMState CRD checksum verified (sha256 ${actual})"
}

write_provenance() {
    cat > "${OUT_DIR}/provenance.env" << EOF
NMSTATE_INSTALL_METHOD=direct-manifests
NMSTATE_OLM_CATALOG=none
NMSTATE_SOURCE_REPO=${NMSTATE_SOURCE_REPO}
NMSTATE_SOURCE_COMMIT=${NMSTATE_SOURCE_COMMIT}
NMSTATE_CRD_PATH=${NMSTATE_CRD_PATH}
NMSTATE_CRD_SHA256=${NMSTATE_CRD_SHA256}
NMSTATE_OPERATOR_IMAGE=${NMSTATE_OPERATOR_IMAGE}
NMSTATE_HANDLER_IMAGE=${NMSTATE_HANDLER_IMAGE}
NMSTATE_PLUGIN_IMAGE=${NMSTATE_PLUGIN_IMAGE}
NMSTATE_NAMESPACE=${NMSTATE_NAMESPACE}
EOF
}

# This step only deploys onto a cluster without NMState. Refuse to run next to
# another installation or its leftovers instead of adopting or fighting them.
preflight_cluster() {
    local version error existing crd
    if ! version=$(oc_retry get clusterversion version -o jsonpath='{.status.desired.version}' 2> "${WORK_DIR}/preflight.err"); then
        fail "cannot reach the cluster API: $(redact "$(cat "${WORK_DIR}/preflight.err")")"
    fi
    log "Cluster version: ${version}"
    CLUSTER_REACHED=true

    existing=$(oc_retry get deployments.apps --all-namespaces \
        -o jsonpath='{range .items[?(@.metadata.name=="nmstate-operator")]}{.metadata.namespace}{" "}{end}') || fail "cannot list Deployments"
    [[ -z "${existing}" ]] || fail "an nmstate-operator Deployment already exists in namespace(s): ${existing}"

    existing=$(oc_retry get crd nmstates.nmstate.io --ignore-not-found -o name) || fail "cannot query the NMState CRD"
    [[ -z "${existing}" ]] || fail "the NMState CRD already exists; refusing to adopt another installation or its leftovers"
    existing=$(oc_retry get namespace "${NMSTATE_NAMESPACE}" --ignore-not-found -o name) || fail "cannot query namespace ${NMSTATE_NAMESPACE}"
    [[ -z "${existing}" ]] || fail "namespace ${NMSTATE_NAMESPACE} already exists; refusing to adopt another installation or its leftovers"

    crd=$(oc_retry get crd subscriptions.operators.coreos.com --ignore-not-found -o name) || fail "cannot query the OLM Subscription CRD"
    if [[ -n "${crd}" ]]; then
        existing=$(oc_retry get subscriptions.operators.coreos.com --all-namespaces \
            -o jsonpath='{range .items[?(@.spec.name=="kubernetes-nmstate-operator")]}{.metadata.namespace}/{.metadata.name}{" "}{end}') || fail "cannot list OLM Subscriptions"
        [[ -z "${existing}" ]] || fail "OLM Subscription(s) for kubernetes-nmstate-operator exist: ${existing}"
    fi

    crd=$(oc_retry get crd clusterserviceversions.operators.coreos.com --ignore-not-found -o name) || fail "cannot query the OLM ClusterServiceVersion CRD"
    if [[ -n "${crd}" ]]; then
        existing=$(oc_retry get clusterserviceversions.operators.coreos.com --all-namespaces \
            -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name --no-headers) || fail "cannot list OLM ClusterServiceVersions"
        error=$(awk '$2 ~ /^kubernetes-nmstate-operator\./ { printf "%s/%s ", $1, $2 }' <<< "${existing}")
        [[ -z "${error}" ]] || fail "OLM ClusterServiceVersion(s) for kubernetes-nmstate-operator exist: ${error}"
    fi
    log "No existing NMState installation found"
}

apply_manifest() {
    oc_retry apply --server-side --field-manager="${FIELD_MANAGER}" -f "$1" || fail "failed to apply $1"
}

wait_for_object() {
    local resource=$1 deadline error=""
    bound "$2"
    deadline=$((SECONDS + BOUND))
    until error=$(oc_call get -n "${NMSTATE_NAMESPACE}" "${resource}" -o name 2>&1 > /dev/null); do
        (( SECONDS < deadline )) || fail "timed out after ${BOUND}s waiting for ${resource} in ${NMSTATE_NAMESPACE} to be created (last error: $(redact "${error}"))"
        sleep 10
    done
}

wait_for_rollout() {
    local resource=$1
    bound "$2"
    log "Waiting up to ${BOUND}s for ${resource} to roll out"
    run_redacted timeout -k 10 $((BOUND + 30)) oc rollout status -n "${NMSTATE_NAMESPACE}" "${resource}" --timeout="${BOUND}s" \
        || fail "${resource} did not roll out within ${BOUND}s"
}

wait_for_condition() {
    local condition=$1 resource=$2
    bound "$3"
    log "Waiting up to ${BOUND}s for ${resource} to be ${condition}"
    run_redacted timeout -k 10 $((BOUND + 30)) oc wait --for="condition=${condition}" "${resource}" --timeout="${BOUND}s" \
        || fail "${resource} did not become ${condition} within ${BOUND}s"
}

# The handler creates each NodeNetworkState first and reports the node's state
# in a later status update, so only objects with a successful update count.
wait_for_node_network_states() {
    local desired count deadline names error=""
    desired=$(oc_retry get daemonset/nmstate-handler -n "${NMSTATE_NAMESPACE}" -o jsonpath='{.status.desiredNumberScheduled}') || fail "cannot read the handler DaemonSet"
    [[ "${desired}" =~ ^[1-9][0-9]*$ ]] || fail "the handler DaemonSet schedules no pods (desiredNumberScheduled=${desired:-unset})"
    bound "$1"
    deadline=$((SECONDS + BOUND))
    while :; do
        names=""
        if ! names=$(oc_call get nodenetworkstates.nmstate.io \
            -o jsonpath='{range .items[?(@.status.lastSuccessfulUpdateTime)]}{.metadata.name}{"\n"}{end}' 2> "${WORK_DIR}/nns.err"); then
            error=$(redact "$(cat "${WORK_DIR}/nns.err")")
        fi
        count=$(grep -c . <<< "${names}" || true)
        (( count >= desired )) && break
        (( SECONDS < deadline )) || fail "timed out after ${BOUND}s: ${count} of ${desired} NodeNetworkState objects report the node state (last error: ${error:-none})"
        sleep 10
    done
    log "${count} NodeNetworkState object(s) report the node state for ${desired} handler pod(s)"
}

verify_operator_deployment() {
    local values
    local -a fields
    local container='.spec.template.spec.containers[?(@.name=="nmstate-operator")]'
    values=$(oc_retry get -n "${NMSTATE_NAMESPACE}" deployment/nmstate-operator \
        -o jsonpath="{${container}.image}{\"\n\"}{${container}.env[?(@.name==\"HANDLER_IMAGE\")].value}{\"\n\"}{${container}.env[?(@.name==\"PLUGIN_IMAGE\")].value}") \
        || fail "cannot read the operator Deployment"
    mapfile -t fields <<< "${values}"
    [[ "${fields[0]:-}" == "${NMSTATE_OPERATOR_IMAGE}" ]] || fail "operator Deployment image is '${fields[0]:-}', expected ${NMSTATE_OPERATOR_IMAGE}"
    [[ "${fields[1]:-}" == "${NMSTATE_HANDLER_IMAGE}" ]] || fail "operator HANDLER_IMAGE is '${fields[1]:-}', expected ${NMSTATE_HANDLER_IMAGE}"
    [[ "${fields[2]:-}" == "${NMSTATE_PLUGIN_IMAGE}" ]] || fail "operator PLUGIN_IMAGE is '${fields[2]:-}', expected ${NMSTATE_PLUGIN_IMAGE}"
    log "Operator Deployment uses the pinned operator, handler and plugin images"
}

# Every container of every Deployment and DaemonSet in the namespace must use
# one of the pinned digests, and the workloads the tests rely on must use the
# expected one.
verify_workload_images() {
    local rows workload images image expected
    local -a image_list
    rows=$(oc_retry get deployments.apps,daemonsets.apps -n "${NMSTATE_NAMESPACE}" \
        -o jsonpath='{range .items[*]}{.kind}/{.metadata.name}{"="}{range .spec.template.spec.initContainers[*]}{.image}{" "}{end}{range .spec.template.spec.containers[*]}{.image}{" "}{end}{"\n"}{end}') \
        || fail "cannot list workloads in ${NMSTATE_NAMESPACE}"
    printf '%s\n' "${rows}" > "${OUT_DIR}/workload-images.txt"
    while IFS='=' read -r workload images; do
        [[ -n "${workload}" ]] || continue
        case "${workload}" in
            Deployment/nmstate-operator) expected="${NMSTATE_OPERATOR_IMAGE}" ;;
            Deployment/nmstate-console-plugin) expected="${NMSTATE_PLUGIN_IMAGE}" ;;
            *) expected="${NMSTATE_HANDLER_IMAGE}" ;;
        esac
        read -r -a image_list <<< "${images}"
        (( ${#image_list[@]} > 0 )) || fail "${workload} has no container images"
        for image in "${image_list[@]}"; do
            [[ "${image}" == "${expected}" ]] || fail "${workload} uses image '${image}', expected ${expected}"
        done
    done <<< "${rows}"
    for workload in Deployment/nmstate-operator DaemonSet/nmstate-handler Deployment/nmstate-webhook; do
        grep -q "^${workload}=" <<< "${rows}" || fail "${workload} was not found in ${NMSTATE_NAMESPACE}"
    done
    log "All NMState workloads reference the pinned image digests"
}

# The image IDs reported for running containers must resolve to the pinned
# manifest list or to its linux/amd64 entry.
verify_pod_image_ids() {
    local rows pod image image_id digest allowed checked=0
    # shellcheck disable=SC2016 # Go template variables, not shell expansions
    local template='{{range .items}}{{$pod := .}}{{range .status.containerStatuses}}{{$name := .name}}{{$id := .imageID}}{{range $pod.spec.containers}}{{if eq .name $name}}{{$pod.metadata.name}} {{.image}} {{$id}}{{"\n"}}{{end}}{{end}}{{end}}{{range .status.initContainerStatuses}}{{$name := .name}}{{$id := .imageID}}{{range $pod.spec.initContainers}}{{if eq .name $name}}{{$pod.metadata.name}} {{.image}} {{$id}}{{"\n"}}{{end}}{{end}}{{end}}{{end}}'
    rows=$(oc_retry get pods -n "${NMSTATE_NAMESPACE}" --field-selector=status.phase=Running -o go-template="${template}") \
        || fail "cannot list pods in ${NMSTATE_NAMESPACE}"
    printf '%s\n' "${rows}" > "${OUT_DIR}/pod-image-ids.txt"
    while read -r pod image image_id; do
        [[ -n "${pod}" ]] || continue
        case "${image}" in
            "${NMSTATE_OPERATOR_IMAGE}") allowed="${NMSTATE_OPERATOR_IMAGE##*@} ${NMSTATE_OPERATOR_IMAGE_AMD64}" ;;
            "${NMSTATE_HANDLER_IMAGE}") allowed="${NMSTATE_HANDLER_IMAGE##*@} ${NMSTATE_HANDLER_IMAGE_AMD64}" ;;
            "${NMSTATE_PLUGIN_IMAGE}") allowed="${NMSTATE_PLUGIN_IMAGE##*@} ${NMSTATE_PLUGIN_IMAGE_AMD64}" ;;
            *) fail "pod ${pod} runs image '${image}', which is not one of the pinned images" ;;
        esac
        digest="${image_id##*@}"
        [[ " ${allowed} " == *" ${digest} "* ]] || fail "pod ${pod} runs image ID '${image_id:-<empty>}', expected one of: ${allowed}"
        checked=$((checked + 1))
    done <<< "${rows}"
    (( checked > 0 )) || fail "no running containers found in ${NMSTATE_NAMESPACE}"
    log "Verified the image IDs of ${checked} running container(s)"
}

main() {
    trap on_exit EXIT
    log "Deploying kubernetes-nmstate ${NMSTATE_SOURCE_REPO}@${NMSTATE_SOURCE_COMMIT} directly."
    log "No OLM catalog is used: no CatalogSource, Subscription, OperatorGroup or ClusterServiceVersion is created."

    require_tools
    validate_pins
    WORK_DIR=$(mktemp -d)
    mkdir -p "${MANIFEST_DIR}"

    # Render and verify everything locally before touching the cluster.
    write_operator_manifests "${MANIFEST_DIR}/10-operator.yaml"
    write_nmstate_cr "${MANIFEST_DIR}/20-nmstate-cr.yaml"
    verify_rendered_manifests "${MANIFEST_DIR}/10-operator.yaml" "${MANIFEST_DIR}/20-nmstate-cr.yaml"
    fetch_crd "${MANIFEST_DIR}/00-nmstate.io_nmstates.yaml"
    write_provenance

    preflight_cluster

    log "Applying the NMState CRD"
    apply_manifest "${MANIFEST_DIR}/00-nmstate.io_nmstates.yaml"
    wait_for_condition Established crd/nmstates.nmstate.io "${CRD_ESTABLISHED_TIMEOUT}"

    log "Applying the operator Namespace, RBAC and Deployment"
    apply_manifest "${MANIFEST_DIR}/10-operator.yaml"
    wait_for_rollout deployment/nmstate-operator "${OPERATOR_ROLLOUT_TIMEOUT}"
    verify_operator_deployment

    log "Creating the NMState instance"
    apply_manifest "${MANIFEST_DIR}/20-nmstate-cr.yaml"
    wait_for_object daemonset/nmstate-handler "${OBJECT_CREATION_TIMEOUT}"
    wait_for_rollout daemonset/nmstate-handler "${HANDLER_ROLLOUT_TIMEOUT}"
    wait_for_object deployment/nmstate-webhook "${OBJECT_CREATION_TIMEOUT}"
    wait_for_rollout deployment/nmstate-webhook "${WEBHOOK_ROLLOUT_TIMEOUT}"
    wait_for_condition Available nmstates.nmstate.io/nmstate "${NMSTATE_AVAILABLE_TIMEOUT}"
    wait_for_node_network_states "${NODE_NETWORK_STATE_TIMEOUT}"

    verify_workload_images
    verify_pod_image_ids
    COMPLETED=true
    log "kubernetes-nmstate is deployed and ready"
}

main
