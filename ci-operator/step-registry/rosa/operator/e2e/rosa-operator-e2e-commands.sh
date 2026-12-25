#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Append a note explaining why the Prometheus section of the artifact is absent.
scrape_diagnostics_skip() {
    local out="$1"
    local reason="$2"
    {
        echo
        echo "=== prometheus ==="
        echo "skipped: ${reason}"
    } >> "${out}"
}

# Fetch one Prometheus API URL into a file and echo the HTTP status.
#
# The bearer token is handed to curl through a config on stdin, so it never
# reaches the process arguments. curl runs silent with its stderr discarded so
# that a transport failure cannot write the route hostname into a publicly
# retained artifact; the status reported here stands in for the message.
#
# The caller passes --cacert, so curl verifies the route's serving chain and
# hostname. curl only sends the Authorization header after the TLS handshake
# completes, so a server that cannot be verified never receives the token: the
# handshake aborts first and this reports the curl exit code instead. There is
# deliberately no insecure fallback.
scrape_diagnostics_fetch() {
    local token="$1"
    local dest="$2"
    shift 2
    local status rc

    # Truncate first. curl does not touch the -o destination until a body
    # arrives, so a fetch that fails before then would leave the previous
    # response in place and the caller would report it as this query's answer.
    : > "${dest}" || true

    if status=$(printf 'header = "Authorization: Bearer %s"\n' "${token}" \
        | curl -s --max-time 30 --max-filesize 25M -K - -o "${dest}" -w '%{http_code}' "$@" 2>/dev/null); then
        echo "${status}"
    else
        # curl still reports a status on --max-time and --max-filesize aborts,
        # so keep it alongside the exit code rather than flattening both to one
        # indistinguishable error.
        rc=$?
        echo "${status:-000} (curl exit ${rc})"
    fi
}

# Record why Prometheus was not scraping the operator.
#
# Operator e2e suites that assert on `up{job="<operator>"}` report that a scrape
# failed but never why, and they read only the first series. A pod replaced
# shortly before the suite ran -- on the workflows that run rosa-operator-install,
# for example when it recovers an image pull by patching the ServiceAccount and
# deleting the pod -- leaves its old target in Prometheus for the staleness
# window, so `up` can hold both a stale 0 and a healthy 1. Telling that apart
# from an exporter that is genuinely down needs the scrape context below, none
# of which reaches the artifacts today.
#
# The namespace-local part is collected for every operator. Querying Prometheus
# is opt-in through COLLECT_PROMETHEUS_DIAGNOSTICS because this ref also runs
# against fleet management clusters, whose scrape targets describe hosted
# control planes that are outside this step's scope. Where it is enabled, the
# openshift-monitoring prometheus-k8s route is read with a 10 minute token
# minted for the prometheus-k8s ServiceAccount; the token is never logged,
# written to the artifact, or passed in a command line.
#
# The route is reencrypt-terminated by the default router and carries no
# per-route certificate, so the CA that verifies it is the managed ingress
# bundle in openshift-config-managed/default-ingress-cert. That bundle is read
# before the token is minted: without it this cannot tell the real route from
# an impersonator, so it skips rather than mint a credential it has no way to
# send safely. The step's own trust store is not a substitute -- a cluster
# whose ingress certificate is privately issued would not be in it.
collect_scrape_diagnostics() {
    local ns="$1"
    local kube_cmd="$2"
    local out="${ARTIFACT_DIR}/prometheus-scrape-diagnostics.txt"
    local prom_ns="openshift-monitoring"
    local prom_host prom_ca prom_token resp http_status

    # Truncate once: on a timed-out job both the TERM and the EXIT trap fire.
    : > "${out}"

    {
        echo "=== pods in ${ns} ==="
        ${kube_cmd} get pods -n "${ns}" --request-timeout=30s -o wide || true

        echo
        echo "=== endpointslices in ${ns} (ready=false means Prometheus scrapes a pod that cannot serve) ==="
        ${kube_cmd} get endpointslice -n "${ns}" --request-timeout=30s -o jsonpath='{range .items[*]}{"slice="}{.metadata.name}{" service="}{.metadata.labels.kubernetes\.io/service-name}{" ports="}{.ports[*].port}{"\n"}{range .endpoints[*]}{"  pod="}{.targetRef.name}{" ready="}{.conditions.ready}{" addresses="}{.addresses}{"\n"}{end}{end}' || true

        echo
        echo "=== servicemonitors in ${ns} ==="
        ${kube_cmd} get servicemonitor -n "${ns}" --request-timeout=30s || true
    } >> "${out}" 2>&1

    if [[ "${COLLECT_PROMETHEUS_DIAGNOSTICS:-}" != "true" ]]; then
        scrape_diagnostics_skip "${out}" "COLLECT_PROMETHEUS_DIAGNOSTICS is not \"true\""
        return 0
    fi
    if ! command -v curl &>/dev/null; then
        scrape_diagnostics_skip "${out}" "curl is not available in this image"
        return 0
    fi
    if ! command -v jq &>/dev/null; then
        scrape_diagnostics_skip "${out}" "jq is not available in this image"
        return 0
    fi

    prom_host=$(${kube_cmd} get route prometheus-k8s -n "${prom_ns}" --request-timeout=30s -o jsonpath='{.spec.host}' 2>/dev/null || true)
    if [[ -z "${prom_host}" ]]; then
        scrape_diagnostics_skip "${out}" "no ${prom_ns}/prometheus-k8s route on this cluster"
        return 0
    fi

    # Trust before credential: read the router CA first, so a cluster that
    # cannot supply one costs nothing more than a skipped section.
    prom_ca=$(mktemp)
    ${kube_cmd} get configmap default-ingress-cert -n openshift-config-managed \
        --request-timeout=30s -o jsonpath='{.data.ca-bundle\.crt}' > "${prom_ca}" 2>/dev/null || true
    if [[ ! -s "${prom_ca}" ]]; then
        rm -f "${prom_ca}"
        scrape_diagnostics_skip "${out}" "no openshift-config-managed/default-ingress-cert bundle to verify the ${prom_ns}/prometheus-k8s route"
        return 0
    fi

    prom_token=$(${kube_cmd} create token prometheus-k8s -n "${prom_ns}" --request-timeout=30s --duration=10m 2>/dev/null || true)
    if [[ -z "${prom_token}" ]]; then
        rm -f "${prom_ca}"
        scrape_diagnostics_skip "${out}" "could not request a token for ${prom_ns}/prometheus-k8s"
        return 0
    fi
    resp=$(mktemp)

    http_status=$(scrape_diagnostics_fetch "${prom_token}" "${resp}" --cacert "${prom_ca}" \
        -G "https://${prom_host}/api/v1/query" --data-urlencode "query=up{namespace=\"${ns}\"}")
    {
        echo
        echo "=== up series in ${ns} (every series, so a stale target is distinguishable from a down exporter) ==="
        echo "http_status=${http_status}"
        if [[ ! -s "${resp}" ]]; then
            echo "empty response body"
        else
            jq -r --arg ns "${ns}" '
                if .status != "success" then "query failed: \(.error // .message // "unknown error")"
                elif ((.data.result // []) | length) == 0 then "no up series for namespace \($ns)"
                else .data.result[]
                    | "value=\(.value[1]) job=\(.metric.job // "-") service=\(.metric.service // "-") pod=\(.metric.pod // "-") endpoint=\(.metric.endpoint // "-") instance=\(.metric.instance // "-")"
                end' "${resp}" || true
        fi
    } >> "${out}" 2>&1

    http_status=$(scrape_diagnostics_fetch "${prom_token}" "${resp}" --cacert "${prom_ca}" \
        "https://${prom_host}/api/v1/targets?state=active")
    {
        echo
        echo "=== active scrape targets in ${ns} ==="
        echo "http_status=${http_status}"
        if [[ ! -s "${resp}" ]]; then
            echo "empty response body"
        else
            jq -r --arg ns "${ns}" '
                if .status != "success" then "targets query failed: \(.error // .message // "unknown error")"
                else
                    [.data.activeTargets[]? | select(.labels.namespace == $ns)] as $targets
                    | if ($targets | length) == 0 then "no active scrape targets for namespace \($ns)"
                      else $targets[]
                          | "pool=\(.scrapePool) url=\(.scrapeUrl) health=\(.health) pod=\(.labels.pod // "-") lastScrape=\(.lastScrape) duration=\(.lastScrapeDuration) lastError=\(.lastError // "")"
                      end
                end' "${resp}" || true
        fi
    } >> "${out}" 2>&1

    rm -f "${resp}" "${prom_ca}"
}

collect_operator_logs() {
    local ns="${OPERATOR_NAMESPACE:-openshift-${OPERATOR_NAME}}"
    local kube_cmd
    if command -v oc &>/dev/null; then
        kube_cmd="oc"
    elif command -v kubectl &>/dev/null; then
        kube_cmd="kubectl"
    else
        return
    fi
    if [[ -n "${ARTIFACT_DIR:-}" ]] && ${kube_cmd} get namespace "${ns}" &>/dev/null; then
        for deploy in $(${kube_cmd} get deployment -n "${ns}" --no-headers -o custom-columns=':metadata.name' 2>/dev/null || true); do
            ${kube_cmd} logs "deployment/${deploy}" -n "${ns}" --all-containers --tail=500 \
                > "${ARTIFACT_DIR}/${deploy}-logs.txt" 2>&1 || true
        done
        ${kube_cmd} get events -n "${ns}" --sort-by='.lastTimestamp' \
            > "${ARTIFACT_DIR}/operator-namespace-events.txt" 2>&1 || true
        collect_scrape_diagnostics "${ns}" "${kube_cmd}" || true
    fi
}

trap 'collect_operator_logs; CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM EXIT

log(){
    echo -e "\033[1m$(date "+%d-%m-%YT%H:%M:%S") " "${*}\033[0m" >&2
}

# Detect available CLI tool for cluster operations.
# collect_operator_logs() handles detection internally; this is for the rest of the script.
if command -v oc &>/dev/null; then
    KUBE="oc"
elif command -v kubectl &>/dev/null; then
    KUBE="kubectl"
else
    log "ERROR: Neither oc nor kubectl found"
    exit 1
fi

if [[ -z "${OPERATOR_NAME:-}" ]]; then
    log "ERROR: OPERATOR_NAME is required"
    exit 1
fi

# Get cluster access: prefer shared kubeconfig from provision step,
# fall back to backplane for persistent clusters
if [[ -n "${SHARED_DIR:-}" && -f "${SHARED_DIR}/kubeconfig" ]]; then
    log "Using kubeconfig from provision step"
    export KUBECONFIG="${SHARED_DIR}/kubeconfig"
elif [[ -n "${OPERATOR_E2E_CLUSTER_ID:-}" ]]; then
    # Log into OCM for backplane access
    SSO_CLIENT_ID=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-id" 2>/dev/null || true)
    SSO_CLIENT_SECRET=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-secret" 2>/dev/null || true)
    OCM_TOKEN=$(cat "${CLUSTER_PROFILE_DIR}/ocm-token" 2>/dev/null || true)

    if [[ -n "${SSO_CLIENT_ID}" && -n "${SSO_CLIENT_SECRET}" ]]; then
        log "Logging into ${OCM_LOGIN_ENV} with SSO credentials"
        ocm login --url "${OCM_LOGIN_ENV}" --client-id "${SSO_CLIENT_ID}" --client-secret "${SSO_CLIENT_SECRET}"
    elif [[ -n "${OCM_TOKEN}" ]]; then
        log "Logging into ${OCM_LOGIN_ENV} with offline token"
        ocm login --url "${OCM_LOGIN_ENV}" --token "${OCM_TOKEN}"
    else
        log "ERROR: No OCM credentials found in cluster profile"
        exit 1
    fi

    log "Getting kubeconfig for cluster ${OPERATOR_E2E_CLUSTER_ID} via backplane"
    ocm backplane login "${OPERATOR_E2E_CLUSTER_ID}"
else
    log "ERROR: No cluster access method available (no SHARED_DIR/kubeconfig or OPERATOR_E2E_CLUSTER_ID)"
    exit 1
fi

# Verify cluster access
if command -v oc &>/dev/null; then
    oc whoami
    log "Connected to cluster: $(oc whoami --show-server)"
else
    log "oc not available, skipping cluster verification (e2e binary uses kubeconfig directly)"
fi

# Wait for the operator resource to exist before proceeding.
# When a Hive SyncSet applies late, the resource may not be present yet.
DEPLOY_NS="${OPERATOR_NAMESPACE:-openshift-${OPERATOR_NAME}}"
DEPLOY_NAME="${OPERATOR_DEPLOYMENT_NAME:-${OPERATOR_NAME}}"
DEPLOY_KIND="${OPERATOR_RESOURCE_KIND:-deployment}"
DEPLOY_WAIT="${OPERATOR_DEPLOY_WAIT_SECONDS:-120}"
log "Waiting up to ${DEPLOY_WAIT}s for ${DEPLOY_KIND}/${DEPLOY_NAME} in ${DEPLOY_NS}"
DEPLOY_DEADLINE=$(( $(date +%s) + DEPLOY_WAIT ))
DEPLOY_FOUND=false
while [[ $(date +%s) -lt ${DEPLOY_DEADLINE} ]]; do
    if ${KUBE} get "${DEPLOY_KIND}" "${DEPLOY_NAME}" -n "${DEPLOY_NS}" &>/dev/null; then
        DEPLOY_FOUND=true
        break
    fi
    sleep 5
done
if [[ "${DEPLOY_FOUND}" != "true" ]]; then
    log "ERROR: ${DEPLOY_KIND} ${DEPLOY_NAME} not found in ${DEPLOY_NS} after ${DEPLOY_WAIT}s"
    log "Diagnostic: resources in ${DEPLOY_NS}:"
    ${KUBE} get all -n "${DEPLOY_NS}" 2>&1 || true
    log "Diagnostic: events in ${DEPLOY_NS}:"
    ${KUBE} get events -n "${DEPLOY_NS}" --sort-by='.lastTimestamp' 2>&1 || true
    exit 1
fi
log "${DEPLOY_KIND} ${DEPLOY_NAME} found in ${DEPLOY_NS}"

# Set up port-forward if requested (e.g. for services like ocm-agent that
# need a local endpoint for e2e tests to reach the in-cluster service).
if [[ -n "${PORT_FORWARD_SVC:-}" ]]; then
    PF_NS="${PORT_FORWARD_SVC%%/*}"
    PF_SVC_PORT="${PORT_FORWARD_SVC#*/}"
    PF_SVC="${PF_SVC_PORT%%:*}"
    PF_PORT="${PF_SVC_PORT#*:}"
    # Wait for the service to exist before attempting port-forward.
    # After cleanup, PKO may still be re-deploying the service.
    log "Waiting up to 120s for service ${PF_SVC} to appear in ${PF_NS}"
    SVC_DEADLINE=$(( $(date +%s) + 120 ))
    SVC_FOUND=false
    while [[ $(date +%s) -lt ${SVC_DEADLINE} ]]; do
        if ${KUBE} get svc "${PF_SVC}" -n "${PF_NS}" &>/dev/null; then
            SVC_FOUND=true
            break
        fi
        sleep 5
    done
    if [[ "${SVC_FOUND}" != "true" ]]; then
        log "ERROR: Service ${PF_SVC} not found in ${PF_NS} after 120s"
        log "Diagnostic: resources in ${PF_NS}:"
        ${KUBE} get all -n "${PF_NS}" 2>&1 || true
        log "Diagnostic: OcmAgent resources:"
        ${KUBE} get ocmagents -A 2>&1 || true
        exit 1
    fi
    log "Service ${PF_SVC} found in ${PF_NS}"
    log "Starting ${KUBE} port-forward svc/${PF_SVC} ${PF_PORT}:${PF_PORT} -n ${PF_NS}"
    ${KUBE} port-forward "svc/${PF_SVC}" "${PF_PORT}:${PF_PORT}" -n "${PF_NS}" &
    PF_PID=$!
    sleep 3
    if ! kill -0 "${PF_PID}" 2>/dev/null; then
        log "ERROR: port-forward failed to start"
        exit 1
    fi
    log "Port-forward running on localhost:${PF_PORT} (PID ${PF_PID})"
fi

# Disable the boilerplate runner's hardcoded JUnit path (/test-run-results/)
# which fails with permission denied. Our --ginkgo.junit-report flag handles JUnit output.
export DISABLE_JUNIT_REPORT=true

# Run the operator e2e tests
JUNIT_REPORT="${ARTIFACT_DIR}/junit-${OPERATOR_NAME}-e2e.xml"
GINKGO_ARGS=("--ginkgo.junit-report=${JUNIT_REPORT}" "--ginkgo.v")

if [[ -n "${GINKGO_LABEL_FILTER:-}" ]]; then
    GINKGO_ARGS+=("--ginkgo.label-filter=${GINKGO_LABEL_FILTER}")
fi

if [[ -n "${GINKGO_FOCUS:-}" ]]; then
    GINKGO_ARGS+=("--ginkgo.focus=${GINKGO_FOCUS}")
fi

# Export the cluster ID so operator e2e tests can identify the target cluster
if [[ -f "${SHARED_DIR}/cluster-id" ]]; then
    export OCM_CLUSTER_ID
    OCM_CLUSTER_ID=$(cat "${SHARED_DIR}/cluster-id")
    log "OCM_CLUSTER_ID set to ${OCM_CLUSTER_ID}"
fi

# Export OCM credentials so operator e2e tests can interact with OCM API
if [[ -f "${CLUSTER_PROFILE_DIR}/sso-client-id" ]]; then
    export OCM_CLIENT_ID
    OCM_CLIENT_ID=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-id")
    log "OCM_CLIENT_ID set from cluster profile"
fi
if [[ -f "${CLUSTER_PROFILE_DIR}/sso-client-secret" ]]; then
    export OCM_CLIENT_SECRET
    OCM_CLIENT_SECRET=$(cat "${CLUSTER_PROFILE_DIR}/sso-client-secret")
    log "OCM_CLIENT_SECRET set from cluster profile"
fi

log "Running ${OPERATOR_NAME} e2e tests..."
/usr/local/bin/e2e.test "${GINKGO_ARGS[@]}" || {
    log "Tests failed. JUnit report at ${JUNIT_REPORT}"
    exit 1
}

log "Tests passed. JUnit report at ${JUNIT_REPORT}"
