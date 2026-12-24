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
    if [[ "${kiali_suite}" == true ]]; then
        make clean-kiali-openshift KUBERNETES_CLI=oc \
            BOOKINFO_CP_NAMESPACE="${kiali_cp_namespace:-istio-system}" \
            BOOKINFO_NAMESPACE="${bookinfo_namespace:-bookinfo}" || true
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
            make fetch-bookinfo-hack
            ossm_ensure_bookinfo_podmonitor_script
            make install-bookinfo-openshift KUBERNETES_CLI=oc \
                BOOKINFO_CP_NAMESPACE="${kiali_cp_namespace}" \
                BOOKINFO_NAMESPACE="${bookinfo_namespace}"
            make validate-bookinfo-kiali-health KUBERNETES_CLI=oc \
                BOOKINFO_CP_NAMESPACE="${kiali_cp_namespace}" \
                BOOKINFO_NAMESPACE="${bookinfo_namespace}"
        elif ! oc -n "${bookinfo_namespace}" get deployment/productpage-v1 >/dev/null 2>&1; then
            if ! oc get istiorevisiontag "${bookinfo_istio_revision}" >/dev/null 2>&1 \
                && ! oc get istio "${bookinfo_istio_revision}" >/dev/null 2>&1; then
                echo "ERROR: Bookinfo eval requires Istio revision ${bookinfo_istio_revision} (IstioRevisionTag or Istio CR)" >&2
                exit 1
            fi
            make fetch-bookinfo-hack
            ossm_ensure_bookinfo_podmonitor_script
            make install-bookinfo-openshift KUBERNETES_CLI=oc \
                BOOKINFO_CP_NAMESPACE="${kiali_cp_namespace}" \
                BOOKINFO_NAMESPACE="${bookinfo_namespace}" \
                BOOKINFO_ISTIO_REVISION="${bookinfo_istio_revision}"
            make validate-bookinfo-kiali-health KUBERNETES_CLI=oc \
                BOOKINFO_CP_NAMESPACE="${kiali_cp_namespace}" \
                BOOKINFO_NAMESPACE="${bookinfo_namespace}"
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
