#!/bin/bash
set -euo pipefail

export GOLANG_VER="1.27.0"
# `GOBIN` is optional in the build environment; default to Go's install bin.
if [[ -z "${GOBIN:-}" ]]; then
    GOBIN="$(go env GOPATH)/bin"
fi
export GOBIN
export KUBECONFIG="${SHARED_DIR}/kubeconfig"
export MCP_EVAL_KUBECONFIG="${KUBECONFIG}"

# Source credentials written by the preceding setup step
if [[ -f "${SHARED_DIR}/mcpchecker-creds.env" ]]; then
    # shellcheck disable=SC1091
    source "${SHARED_DIR}/mcpchecker-creds.env"
fi

# The ipi-aws workflow provides oc; eval setup scripts expect kubectl
if ! command -v kubectl >/dev/null 2>&1; then
    mkdir -p /tmp/bin
    ln -s "$(command -v oc)" /tmp/bin/kubectl
    export PATH="/tmp/bin:${PATH}"
fi

PATH="${PATH}:$(pwd)/_output/tools/bin"
export PATH
export MCP_CONFIG_DIR=dev/config/mcp-configs

netobserv_mock=false
netobserv_port_forward=false
kiali_port_forward=false
kiali_suite=false

# RH Kiali operator rejects Kiali CRs outside openshift-operators unless
# KIALI_CR_ALLOWED_NAMESPACES is set. OSSM installs the CR in istio-system.
# install_kiali_operator in openshift-mcp-server does not set this yet (see
# hack/kiali/func-kiali.sh); patch after install-operators, before install-istio.
#
# oc rollout status fails immediately with NotFound if the Deployment is
# missing. After a Subscription env patch, OLM often deletes and recreates
# the Deployment, so wait for it to exist before checking rollout.
ossm_wait_for_kiali_operator_deployment() {
    local op_ns="$1"
    local timeout_s="${2:-300}"
    local waited=0
    local deploy=""
    echo "Waiting for kiali-operator Deployment in ${op_ns} (up to ${timeout_s}s)..." >&2
    while true; do
        deploy="$(oc get deployment -n "${op_ns}" -o name 2>/dev/null | grep -E 'kiali-operator' | head -n1 || true)"
        if [[ -n "${deploy}" ]]; then
            echo "Found ${deploy} in ${op_ns}" >&2
            # Only the resource name goes to stdout (captured by callers).
            echo "${deploy}"
            return 0
        fi
        if (( waited >= timeout_s )); then
            echo "ERROR: timed out after ${timeout_s}s waiting for kiali-operator Deployment in ${op_ns}" >&2
            oc get subscription my-kiali -n "${op_ns}" -o yaml >&2 || true
            oc get csv -n "${op_ns}" 2>&1 | grep -i kiali >&2 || true
            oc get deployment -n "${op_ns}" -o name >&2 || true
            return 1
        fi
        sleep 5
        waited=$((waited + 5))
    done
}

ossm_allow_kiali_cr_in_control_plane() {
    local op_ns="${OSSM_OPERATORS_NAMESPACE:-openshift-operators}"
    local deploy=""
    if ! oc get subscription my-kiali -n "${op_ns}" >/dev/null 2>&1; then
        echo "WARNING: subscription my-kiali not found in ${op_ns}; skipping KIALI_CR_ALLOWED_NAMESPACES patch" >&2
        return 0
    fi
    # install-operators only waits for the Kiali CRD; ensure the operator
    # Deployment exists before patching so OLM has a live CSV to update.
    if ! deploy="$(ossm_wait_for_kiali_operator_deployment "${op_ns}" 300)"; then
        exit 1
    fi
    echo "Patching Kiali operator subscription to allow Kiali CR in control-plane namespace"
    oc patch subscription my-kiali -n "${op_ns}" --type=merge -p '{
        "spec": {
            "config": {
                "env": [
                    {"name": "KIALI_CR_ALLOWED_NAMESPACES", "value": "**"},
                    {"name": "ALLOW_ALL_ACCESSIBLE_NAMESPACES", "value": "true"},
                    {"name": "ACCESSIBLE_NAMESPACES_LABEL", "value": ""}
                ]
            }
        }
    }'
    # Patch may recreate the Deployment; wait again then for rollout.
    if ! deploy="$(ossm_wait_for_kiali_operator_deployment "${op_ns}" 300)"; then
        exit 1
    fi
    if ! oc rollout status "${deploy}" -n "${op_ns}" --timeout=300s; then
        echo "ERROR: ${deploy} did not roll out after KIALI_CR_ALLOWED_NAMESPACES patch" >&2
        exit 1
    fi
}

# Kiali master install-bookinfo-demo.sh calls this script, but openshift-mcp-server
# release fetch-bookinfo-hack does not download it yet. Fetch it alongside the
# other bookinfo hack files before make install-bookinfo-openshift.
ossm_ensure_bookinfo_podmonitor_script() {
    local demo_dir="${BOOKINFO_DEMO_DIR:-$(pwd)/hack/kiali/bookinfo-hack}"
    local ref="${KIALI_BOOKINFO_REF:-master}"
    local script="${demo_dir}/ensure-openshift-istio-proxies-podmonitor.sh"
    local url="https://raw.githubusercontent.com/kiali/kiali/${ref}/hack/istio/ensure-openshift-istio-proxies-podmonitor.sh"
    if [[ -x "${script}" ]]; then
        return 0
    fi
    echo "Fetching ${script} from kiali/kiali@${ref} (missing from mcp-server fetch-bookinfo-hack)"
    mkdir -p "${demo_dir}"
    curl -fsSL --connect-timeout 10 --max-time 120 "${url}" -o "${script}"
    chmod a+x "${script}"
}

mcpchecker_bookinfo_has_envsubst() {
    command -v envsubst >/dev/null 2>&1
}

# Eval pods use `from: src` under the restricted SCC (non-root): rpm/microdnf installs
# do not work. Pin a static envsubst binary (same approach as sandboxed-containers sanity).
mcpchecker_install_verified_binary() {
    local url="$1"
    local dest="$2"
    local sha256="$3"
    echo "Installing $(basename "${dest}") from ${url}" >&2
    curl -fsSL --connect-timeout 10 --max-time 120 "${url}" -o "${dest}"
    echo "${sha256}  ${dest}" | sha256sum -c -
    chmod +x "${dest}"
}

mcpchecker_ensure_envsubst() {
    if mcpchecker_bookinfo_has_envsubst; then
        return 0
    fi
    local bindir
    bindir="$(pwd)/_output/tools/bin"
    mkdir -p "${bindir}"
    if ! mcpchecker_install_verified_binary \
        "https://github.com/a8m/envsubst/releases/download/v1.4.2/envsubst-Linux-x86_64" \
        "${bindir}/envsubst" \
        "a216fad03fb21a5459f57b3e8e02598679229d52e4b24d0c6ed0c46d90d5af3b"; then
        return 1
    fi
    command -v envsubst >/dev/null 2>&1
}

ossm_prepare_bookinfo_namespace() {
    local ns="$1"
    local rev="$2"
    if ! oc get namespace "${ns}" >/dev/null 2>&1; then
        oc new-project "${ns}" --display-name=bookinfo 2>/dev/null || oc create namespace "${ns}"
    fi
    oc label namespace "${ns}" istio-injection- 2>/dev/null || true
    oc label namespace "${ns}" istio-discovery=enabled "istio.io/rev=${rev}" --overwrite
}

ossm_kiali_bearer_token() {
    local cp_ns="$1"
    local token=""
    token="$(oc whoami -t 2>/dev/null || true)"
    if [[ -n "${token}" ]]; then
        printf '%s' "${token}"
        return 0
    fi
    local sa="mcpchecker-kiali-api"
    echo "oc whoami -t unavailable; minting SA token ${cp_ns}/${sa} for Kiali API" >&2
    oc get sa "${sa}" -n "${cp_ns}" >/dev/null 2>&1 || oc create sa "${sa}" -n "${cp_ns}"
    if ! oc get clusterrolebinding "${sa}" >/dev/null 2>&1; then
        oc create clusterrolebinding "${sa}" \
            --clusterrole=cluster-admin \
            --serviceaccount="${cp_ns}:${sa}"
    fi
    oc create token "${sa}" -n "${cp_ns}" --duration=2h
}

mcpchecker_kiali_health_pf_pid=""

ossm_kiali_service_port() {
    local cp_ns="$1"
    local port=""
    port="$(oc get svc kiali -n "${cp_ns}" -o jsonpath='{.spec.ports[?(@.port==20001)].port}' 2>/dev/null || true)"
    if [[ -z "${port}" ]]; then
        port="$(oc get svc kiali -n "${cp_ns}" -o jsonpath='{.spec.ports[?(@.name=="http")].port}' 2>/dev/null || true)"
    fi
    if [[ -z "${port}" ]]; then
        port="$(oc get svc kiali -n "${cp_ns}" -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || true)"
    fi
    printf '%s' "${port:-20001}"
}

ossm_kiali_health_pf_start() {
    local cp_ns="$1"
    local local_port="${KIALI_HEALTH_PF_PORT:-20001}"
    local svc_port attempt pf_log
    if [[ -n "${mcpchecker_kiali_health_pf_pid}" ]] && kill -0 "${mcpchecker_kiali_health_pf_pid}" 2>/dev/null; then
        return 0
    fi
    if ( : > /dev/tcp/127.0.0.1/"${local_port}" ) 2>/dev/null \
        && curl -ksS --max-time 2 -o /dev/null "http://127.0.0.1:${local_port}/kiali/" 2>/dev/null; then
        return 0
    fi
    svc_port="$(ossm_kiali_service_port "${cp_ns}")"
    pf_log="${ARTIFACT_DIR:-/tmp}/kiali-health-port-forward.log"
    for attempt in 1 2 3; do
        : >"${pf_log}"
        # Same mapping as run-server (avoid 127.0.0.1:LOCAL:REMOTE — oc exits immediately on some builds).
        oc -n "${cp_ns}" port-forward "svc/kiali" "${local_port}:${svc_port}" >>"${pf_log}" 2>&1 &
        mcpchecker_kiali_health_pf_pid=$!
        for _ in $(seq 1 45); do
            if ( : > /dev/tcp/127.0.0.1/"${local_port}" ) 2>/dev/null \
                && curl -ksS --max-time 2 -o /dev/null "http://127.0.0.1:${local_port}/kiali/" 2>/dev/null; then
                return 0
            fi
            if ! kill -0 "${mcpchecker_kiali_health_pf_pid}" 2>/dev/null; then
                echo "WARNING: Kiali port-forward attempt ${attempt}/3 exited early (svc port ${svc_port})" >&2
                tail -20 "${pf_log}" >&2 || true
                mcpchecker_kiali_health_pf_pid=""
                break
            fi
            sleep 2
        done
        if [[ -n "${mcpchecker_kiali_health_pf_pid}" ]]; then
            kill "${mcpchecker_kiali_health_pf_pid}" 2>/dev/null || true
            wait "${mcpchecker_kiali_health_pf_pid}" 2>/dev/null || true
            mcpchecker_kiali_health_pf_pid=""
        fi
        sleep 3
    done
    echo "ERROR: Kiali port-forward did not become ready on 127.0.0.1:${local_port} (svc/kiali:${svc_port})" >&2
    oc get svc,endpoints kiali -n "${cp_ns}" >&2 || true
    tail -40 "${pf_log}" >&2 || true
    return 1
}

ossm_kiali_health_pf_stop() {
    if [[ -n "${mcpchecker_kiali_health_pf_pid}" ]]; then
        kill "${mcpchecker_kiali_health_pf_pid}" 2>/dev/null || true
        wait "${mcpchecker_kiali_health_pf_pid}" 2>/dev/null || true
        mcpchecker_kiali_health_pf_pid=""
    fi
}

# Leave port-forward running for run-server when health check succeeds.
ossm_kiali_health_pf_handoff() {
    local local_port="${KIALI_HEALTH_PF_PORT:-20001}"
    if [[ -z "${mcpchecker_kiali_health_pf_pid}" ]]; then
        return 0
    fi
    if [[ "${local_port}" != "20001" ]]; then
        return 0
    fi
    echo "${mcpchecker_kiali_health_pf_pid}" > .kiali-pf.pid
    kiali_port_forward=true
    mcpchecker_kiali_health_pf_pid=""
}

ossm_kiali_curl_api() {
    local api_path="$1"
    local token="$2"
    local local_port="${KIALI_HEALTH_PF_PORT:-20001}"
    local base="http://127.0.0.1:${local_port}/kiali${api_path}"
    local response extra_headers=()
    [[ -n "${token}" ]] && extra_headers=(-H "Authorization: Bearer ${token}")
    response="$(curl -ksS --max-time 25 -H "Accept: application/json" \
        "${extra_headers[@]}" "${base}" 2>/dev/null || true)"
    if [[ -n "${response}" ]]; then
        printf '%s' "${response}"
    fi
}

ossm_kiali_workload_health() {
    local response="$1"
    local ns="$2"
    local wl="$3"
    printf '%s' "${response}" | jq -r --arg ns "${ns}" --arg wl "${wl}" \
        '.workloads[]? | select(.namespace == $ns and .name == $wl) | (.health.status.status // .health.status // empty)' \
        2>/dev/null | head -n1
}

ossm_validate_bookinfo_kiali_health() {
    local cp_ns="$1"
    local ns="$2"
    local wl="${BOOKINFO_HEALTH_WORKLOAD:-productpage-v1}"
    local cluster_name="${BOOKINFO_KIALI_CLUSTER_NAME:-Kubernetes}"
    local max_wait="${BOOKINFO_HEALTH_WAIT_SECONDS:-600}"
    local retry="${BOOKINFO_HEALTH_RETRY_SECONDS:-5}"
    local warmup="${BOOKINFO_HEALTH_METRICS_WARMUP_SECONDS:-120}"
    local elapsed=0 token status response last_response query_path
    local -a cluster_tries=()

    echo "==> Waiting for Bookinfo workload pods Ready in ${ns} (after mesh labels/restart)"
    local deploy
    for deploy in productpage-v1 ratings-v1 details-v1 reviews-v1 reviews-v2 reviews-v3; do
        if ! oc get deployment "${deploy}" -n "${ns}" >/dev/null 2>&1; then
            continue
        fi
        if ! oc rollout status "deployment/${deploy}" -n "${ns}" --timeout="${max_wait}s"; then
            echo "ERROR: deployment/${deploy} not Ready in ${ns}" >&2
            oc get pods -n "${ns}" -o wide >&2 || true
            return 1
        fi
    done

    echo "==> Kiali health check: waiting for ${ns}/${wl} to be Healthy (cluster=${cluster_name})"
    if ! oc -n "${cp_ns}" get svc kiali >/dev/null 2>&1; then
        echo "ERROR: Kiali service not found in namespace ${cp_ns}" >&2
        return 1
    fi
    if oc get pod -n "${ns}" -l kiali-test=traffic-generator -o name 2>/dev/null | grep -q .; then
        echo "==> Waiting for traffic-generator pod Ready in ${ns}" >&2
        oc wait --for=condition=Ready pod -n "${ns}" -l kiali-test=traffic-generator --timeout=180s 2>/dev/null \
            || echo "WARNING: traffic-generator not Ready yet; continuing health poll" >&2
    fi
    token="$(ossm_kiali_bearer_token "${cp_ns}")"
    if [[ -z "${token}" ]]; then
        echo "ERROR: could not obtain a bearer token for Kiali API auth" >&2
        return 1
    fi
    if ! ossm_kiali_health_pf_start "${cp_ns}"; then
        return 1
    fi
    cluster_tries=("${cluster_name}")
    while IFS= read -r name; do
        [[ -n "${name}" && "${name}" != "${cluster_name}" ]] && cluster_tries+=("${name}")
    done < <(ossm_kiali_curl_api "/api/clusters" "${token}" | jq -r '.[]? | .name? // empty' 2>/dev/null)
    if (( warmup > 0 )); then
        echo "==> Kiali health: warming up ${warmup}s for mesh metrics/traffic" >&2
        sleep "${warmup}"
    fi
    local cluster_used="${cluster_name}"
    echo "==> Kiali API via port-forward (clusters: ${cluster_tries[*]})" >&2
    last_response=""
    query_path=""
    while true; do
        status=""
        for cluster_used in "${cluster_tries[@]}"; do
            query_path="/api/clusters/workloads?health=true&istioResources=true&namespaces=${ns}&clusterName=${cluster_used}"
            response="$(ossm_kiali_curl_api "${query_path}" "${token}")"
            last_response="${response}"
            status="$(ossm_kiali_workload_health "${response}" "${ns}" "${wl}")"
            [[ -n "${status}" && "${status}" != "null" ]] && break
            status=""
        done
        if [[ "${status}" == "Healthy" ]]; then
            ossm_kiali_health_pf_handoff
            ossm_kiali_health_pf_stop
            echo "==> Kiali health check OK: ${ns}/${wl} is Healthy (cluster=${cluster_used})"
            return 0
        fi
        if (( elapsed >= max_wait )); then
            echo "ERROR: timed out after ${max_wait}s waiting for ${ns}/${wl} Healthy via Kiali API (last=${status:-missing})" >&2
            echo "ERROR: last Kiali API query: ${query_path:-unknown}" >&2
            if [[ -n "${last_response}" ]]; then
                echo "ERROR: last response (first 800 bytes):" >&2
                printf '%s' "${last_response}" | head -c 800 >&2
                echo "" >&2
                if command -v jq >/dev/null 2>&1; then
                    echo "ERROR: workloads health snapshot:" >&2
                    printf '%s' "${last_response}" | jq -r \
                        '.workloads[]? | "\(.namespace)/\(.name): \(.health.status.status // .health.status // "unknown")"' 2>/dev/null | head -20 >&2 || true
                fi
            else
                echo "ERROR: empty Kiali API response (check port-forward and auth)" >&2
            fi
            ossm_kiali_health_pf_stop
            return 1
        fi
        echo -n "."
        sleep "${retry}"
        elapsed=$((elapsed + retry))
    done
}

mcpchecker_install_bookinfo_for_eval() {
    local cp_ns="$1"
    local ns="$2"
    local rev="$3"
    local bookinfo_extra="-tg"
    # Kiali bookinfo -tg renders the traffic-generator manifest with envsubst.
    if ! mcpchecker_ensure_envsubst; then
        echo "WARNING: could not put envsubst on PATH; installing Bookinfo without -tg (no traffic generator)" >&2
        bookinfo_extra=""
    fi
    make fetch-bookinfo-hack
    ossm_ensure_bookinfo_podmonitor_script
    ossm_prepare_bookinfo_namespace "${ns}" "${rev}"
    make install-bookinfo-openshift KUBERNETES_CLI=oc \
        BOOKINFO_CP_NAMESPACE="${cp_ns}" \
        BOOKINFO_NAMESPACE="${ns}" \
        BOOKINFO_ISTIO_REVISION="${rev}" \
        BOOKINFO_SCRIPT_EXTRA="${bookinfo_extra}"
    ossm_validate_bookinfo_kiali_health "${cp_ns}" "${ns}"
}

cleanup() {
    make stop-server || true
    if [[ "${netobserv_port_forward}" == true ]]; then
        make stop-netobserv || true
    fi
    if [[ "${netobserv_mock}" == true ]]; then
        make teardown-netobserv || true
    fi
    if [[ "${kiali_port_forward}" == true ]] && [[ -f .kiali-pf.pid ]]; then
        kill "$(cat .kiali-pf.pid)" 2>/dev/null || true
    fi
    if [[ "${kiali_suite}" == true ]] && [[ "${MCPCHECKER_EVAL_SKIP_CLEANUP:-}" != "1" ]]; then
        make clean-kiali-openshift KUBERNETES_CLI=oc \
            BOOKINFO_CP_NAMESPACE="${kiali_cp_namespace:-istio-system}" \
            BOOKINFO_NAMESPACE="${bookinfo_namespace:-bookinfo}" || true
    elif [[ "${kiali_suite}" == true ]]; then
        echo "MCPCHECKER_EVAL_SKIP_CLEANUP=1: leaving Kiali/Bookinfo installed for debugging" >&2
    fi
}
trap cleanup EXIT

# TODO: if we can get RH golang releases in line with pace upstream, remove this
GOFLAGS='' go install golang.org/dl/go${GOLANG_VER}@latest
GOFLAGS='' ${GOBIN}/go${GOLANG_VER} download

# The mcpchecker Make target uses the default `go`; invoke the downloaded
# toolchain directly so the install definitely uses the requested version.
MCPCHECKER_TOOLS_DIR="$(pwd)/_output/tools/bin"
MCPCHECKER_VERSION="${MCPCHECKER_VERSION:-latest}"
MCPCHECKER_GO="${GOBIN}/go${GOLANG_VER}"
mkdir -p "${MCPCHECKER_TOOLS_DIR}"
GOFLAGS='' GOBIN="${MCPCHECKER_TOOLS_DIR}" \
    "${MCPCHECKER_GO}" install \
    "github.com/mcpchecker/mcpchecker/cmd/mcpchecker@${MCPCHECKER_VERSION}"

# CI pods expose in-cluster env (build farm). Without forcing kubeconfig,
# the MCP server auto-selects in-cluster and gets RBAC denials. Unset the
# env signals and pass MCP_EVAL_KUBECONFIG so make run-server targets the IPI cluster 
unset KUBERNETES_SERVICE_HOST KUBERNETES_SERVICE_PORT
export MCP_EVAL_KUBECONFIG="${KUBECONFIG}"

# Only install prerequisites needed by this suite on the IPI OpenShift cluster.
# Unset in-cluster env signals before any setup target uses the kubeconfig.
case "${EVAL_SUITE:-}" in
    ""|helm|cni-diagnostics) ;;
    core) ;;
    argocd)
        if ! oc get crd applications.argoproj.io appprojects.argoproj.io \
            applicationsets.argoproj.io argocds.argoproj.io >/dev/null 2>&1; then
            make argocd-install
        fi
        ;;
    tekton)
        if ! oc get crd pipelines.tekton.dev >/dev/null 2>&1; then
            make tekton-install
        fi
        ;;
    netobserv)
        # Task assertions expect the mock's localhost debug endpoint.
        if ! oc -n netobserv get deployment/netobserv-plugin >/dev/null 2>&1; then
            netobserv_mock=true
            netobserv_port_forward=true
            make setup-netobserv
        else
            oc -n netobserv port-forward svc/netobserv-plugin 9001:9001 >/dev/null 2>&1 &
            pf_pid=$!
            echo "${pf_pid}" > .netobserv-pf.pid
            netobserv_port_forward=true
            for ((attempt=0; attempt<30; attempt++)); do
                if ! kill -0 "${pf_pid}" 2>/dev/null; then
                    echo "ERROR: NetObserv port-forward exited before localhost:9001 was ready" >&2
                    exit 1
                fi
                if ( : > /dev/tcp/127.0.0.1/9001 ) 2>/dev/null; then
                    break
                fi
                sleep 1
            done
            if (( attempt == 30 )); then
                echo "ERROR: NetObserv port-forward did not reach localhost:9001 within 30 seconds" >&2
                exit 1
            fi
        fi
        ;;
    ovn-kubernetes)
        if ! oc -n openshift-ovn-kubernetes get pods -l app=ovnkube-node \
            --field-selector=status.phase=Running -o name | grep -q .; then
            echo "ERROR: ovn-kubernetes eval requires running ovnkube-node pods" >&2
            exit 1
        fi
        ;;
    kiali)
        kiali_cp_namespace="${KIALI_CP_NAMESPACE:-istio-system}"
        bookinfo_namespace="${BOOKINFO_NAMESPACE:-bookinfo}"
        bookinfo_istio_revision="${BOOKINFO_ISTIO_REVISION:-default}"
        # Make targets use BOOKINFO_CP_NAMESPACE (default istio-system). Keep
        # setup/cleanup/port-forward on the same control-plane namespace.
        if ! oc -n "${kiali_cp_namespace}" get deployment/kiali >/dev/null 2>&1; then
            # Mark before setup so partial failures still run clean-kiali-openshift.
            kiali_suite=true
            # Cannot use setup-kiali-openshift in one shot: it re-applies the Kiali
            # Subscription without KIALI_CR_ALLOWED_NAMESPACES, then creates the CR in
            # istio-system and the operator never deploys Kiali.
            make ossm-install-operators KUBERNETES_CLI=oc \
                BOOKINFO_CP_NAMESPACE="${kiali_cp_namespace}"
            ossm_allow_kiali_cr_in_control_plane
            # Sail rejects version "latest"; resolve the CRD default with oc.
            ISTIO_VERSION="$(oc get crd istios.sailoperator.io -o jsonpath='{.spec.versions[?(@.storage==true)].schema.openAPIV3Schema.properties.spec.properties.version.default}' 2>/dev/null || true)"
            if [[ -z "${ISTIO_VERSION}" || "${ISTIO_VERSION}" == "null" ]]; then
                for api_ver in $(oc get crd istios.sailoperator.io -o jsonpath='{range .spec.versions[*]}{.name}{"\t"}{.served}{"\n"}{end}' 2>/dev/null \
                    | awk -F'\t' '$2=="true" && $1 ~ /^v[0-9]+$/ {print $1}' | sort -V); do
                    cand="$(oc get crd istios.sailoperator.io -o jsonpath="{.spec.versions[?(@.name==\"${api_ver}\")].schema.openAPIV3Schema.properties.spec.properties.version.default}" 2>/dev/null || true)"
                    if [[ -n "${cand}" && "${cand}" != "null" ]]; then
                        ISTIO_VERSION="${cand}"
                    fi
                done
            fi
            if [[ -z "${ISTIO_VERSION}" || "${ISTIO_VERSION}" == "null" ]]; then
                echo "ERROR: could not resolve Sail Istio default version from CRD istios.sailoperator.io" >&2
                exit 1
            fi
            # Sail Istio/IstioCNI CRD enums require a leading "v" (e.g. v1.30.1).
            if [[ "${ISTIO_VERSION}" != v* ]]; then
                ISTIO_VERSION="v${ISTIO_VERSION}"
            fi
            echo "Using Sail Istio version ${ISTIO_VERSION}"
            # Pass on the make command line: build/kiali.mk sets
            # ISTIO_VERSION = 1.31.0 (no "v"), which overrides a shell export.
            make ossm-install-istio KUBERNETES_CLI=oc \
                BOOKINFO_CP_NAMESPACE="${kiali_cp_namespace}" \
                ISTIO_VERSION="${ISTIO_VERSION}"
            bash hack/kiali/install-ossm-release.sh -c oc -cpn "${kiali_cp_namespace}" \
                install-kiali-support
            mcpchecker_install_bookinfo_for_eval "${kiali_cp_namespace}" \
                "${bookinfo_namespace}" "${bookinfo_istio_revision}"
        elif ! oc -n "${bookinfo_namespace}" get deployment/productpage-v1 >/dev/null 2>&1; then
            if ! oc get istiorevisiontag "${bookinfo_istio_revision}" >/dev/null 2>&1 \
                && ! oc get istio "${bookinfo_istio_revision}" >/dev/null 2>&1; then
                echo "ERROR: Bookinfo eval requires Istio revision ${bookinfo_istio_revision} (IstioRevisionTag or Istio CR)" >&2
                exit 1
            fi
            mcpchecker_install_bookinfo_for_eval "${kiali_cp_namespace}" \
                "${bookinfo_namespace}" "${bookinfo_istio_revision}"
        fi
        if ! ( : > /dev/tcp/127.0.0.1/20001 ) 2>/dev/null; then
            oc -n "${kiali_cp_namespace}" port-forward svc/kiali 20001:20001 >/dev/null 2>&1 &
            pf_pid=$!
            echo "${pf_pid}" > .kiali-pf.pid
            kiali_port_forward=true
            for ((attempt=0; attempt<60; attempt++)); do
                if ! kill -0 "${pf_pid}" 2>/dev/null; then
                    echo "ERROR: Kiali port-forward exited before localhost:20001 was ready" >&2
                    exit 1
                fi
                if ( : > /dev/tcp/127.0.0.1/20001 ) 2>/dev/null; then
                    break
                fi
                sleep 2
            done
            if (( attempt == 60 )); then
                echo "ERROR: Kiali port-forward did not reach localhost:20001 within 120 seconds" >&2
                exit 1
            fi
        fi
        ;;
    *)
        echo "ERROR: unsupported EVAL_SUITE: ${EVAL_SUITE}" >&2
        exit 1
        ;;
esac

GOFLAGS='-mod=readonly' make run-server TOOLSETS="${TOOLSETS}"

make run-evals EVAL_CONFIG="${EVAL_CONFIG}" EVAL_LABEL_SELECTOR="${EVAL_LABEL_SELECTOR}"

RESULTS_FILE="$(find . -maxdepth 1 -name 'mcpchecker-*-out.json' | sort | tail -1)"
if [[ -z "${RESULTS_FILE}" ]]; then
    echo "ERROR: no mcpchecker results file found" >&2
    exit 1
fi

MCPCHECKER="$(pwd)/_output/tools/bin/mcpchecker"
cp "${RESULTS_FILE}" "${ARTIFACT_DIR}/mcpchecker-out.json"

# Emit JUnit before verify so Spyglass/Sippy still get artifacts when the
# pass-rate gate fails.
"${MCPCHECKER}" result convert junit "${ARTIFACT_DIR}/mcpchecker-out.json" \
    --output-file "${ARTIFACT_DIR}/junit_mcpchecker.xml"

if [[ "${TASK_PASS_RATE}" != "0.0" || "${ASSERTION_PASS_RATE}" != "0.0" ]]; then
    "${MCPCHECKER}" result verify "${ARTIFACT_DIR}/mcpchecker-out.json" \
        --task "${TASK_PASS_RATE}" --assertion "${ASSERTION_PASS_RATE}"
fi
