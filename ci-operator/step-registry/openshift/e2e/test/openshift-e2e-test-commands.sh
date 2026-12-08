#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

export AWS_SHARED_CREDENTIALS_FILE=${CLUSTER_PROFILE_DIR}/.awscred
export AZURE_AUTH_LOCATION=${CLUSTER_PROFILE_DIR}/osServicePrincipal.json
export GCP_SHARED_CREDENTIALS_FILE=${CLUSTER_PROFILE_DIR}/gce.json
export ALIBABA_CLOUD_CREDENTIALS_FILE=${SHARED_DIR}/alibabacreds.ini
export HOME=/tmp/home
export PATH=/usr/libexec/origin:$PATH

combined_ca=""
ash_dns_probe_pid=""
ash_diagnostics_file=""
# Clean owned CA/extension-auth files even on initialization failure; leave caller paths intact.
function cleanup() {
    if [[ -n "${ash_dns_probe_pid}" ]]; then
        kill "${ash_dns_probe_pid}" 2>/dev/null || true
        wait "${ash_dns_probe_pid}" 2>/dev/null || true
    fi
    if [[ -n "${combined_ca:-}" ]]; then
        rm -f "${combined_ca}"
    fi
    if [[ "${REGISTRY_AUTH_FILE:-}" == "${SHARED_DIR}/openshift-tests-registry-auth" || -f "${SHARED_DIR}/mirrored_extension_image" ]]; then
        rm -f "${SHARED_DIR}/openshift-tests-registry-auth"
    fi
    echo "$(date +%s)" > "${SHARED_DIR}/TEST_TIME_TEST_END"
}
trap cleanup EXIT

# Optional shared test-tool environment. Projects that install developer tools
# in a preceding step can expose them to openshift-tests and its extensions by
# writing this file into SHARED_DIR.
if [[ -f "${SHARED_DIR}/cluster-debug-tools.env" ]]; then
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/cluster-debug-tools.env"
fi

if [[ -f "${SHARED_DIR}/mirrored_extension_image" ]]; then
    test -s "${SHARED_DIR}/openshift-tests-registry-auth"
    export REGISTRY_AUTH_FILE="${SHARED_DIR}/openshift-tests-registry-auth"
fi
if [[ -z "${SSL_CERT_FILE:-}" && -s "${SHARED_DIR}/additional_trust_bundle" ]]; then
    # Explicit /tmp placement avoids serializing a CA file when TMPDIR is shared.
    combined_ca=$(mktemp /tmp/openshift-tests-ca.XXXXXX)
    if [[ -s /etc/pki/tls/certs/ca-bundle.crt ]]; then
        cat /etc/pki/tls/certs/ca-bundle.crt "${SHARED_DIR}/additional_trust_bundle" > "${combined_ca}"
    elif [[ -s /etc/ssl/certs/ca-certificates.crt ]]; then
        cat /etc/ssl/certs/ca-certificates.crt "${SHARED_DIR}/additional_trust_bundle" > "${combined_ca}"
    else
        cp "${SHARED_DIR}/additional_trust_bundle" "${combined_ca}"
    fi
    export SSL_CERT_FILE="${combined_ca}"
fi

echo "Debug artifact generation" > ${ARTIFACT_DIR}/dummy.log

# In order for openshift-tests to pull external binary images from the
# payload, we need access enabled to the images on the build farm. In
# order to do that, we need to unset the KUBECONFIG so we talk to the
# build farm, not the cluster under test.
echo "Granting access for image pulling from the build farm..."
KUBECONFIG_BAK=$KUBECONFIG
unset KUBECONFIG
oc adm policy add-role-to-group system:image-puller system:unauthenticated --namespace "${NAMESPACE}"
export KUBECONFIG=$KUBECONFIG_BAK

# Starting in 4.21, we will aggressively retry test failures only in
# presubmits to determine if a failure is a flake or legitimate. This is
# to reduce the number of retests on PR's.
if [[ "$JOB_TYPE" == "presubmit" && ( "$PULL_BASE_REF" == "main" || "$PULL_BASE_REF" == "master" ) ]]; then
    if openshift-tests run --help | grep -q 'retry-strategy'; then
        TEST_ARGS+=" --retry-strategy=aggressive"
    fi
fi

# HACK: HyperShift clusters use their own profile type, but the cluster type
# underneath is actually AWS and the type identifier is derived from the profile
# type. For now, just treat the `hypershift` type the same as `aws` until
# there's a clean way to decouple the notion of a cluster provider and the
# platform type.
#
# See also: https://issues.redhat.com/browse/DPTP-1988
if [[ "${CLUSTER_TYPE}" == "hypershift" ]]; then
    export CLUSTER_TYPE="aws"
    echo "Overriding 'hypershift' cluster type to be 'aws'"
fi

# For disconnected or otherwise unreachable environments, we want to
# have steps use an HTTP(S) proxy to reach the API server. This proxy
# configuration file should export HTTP_PROXY, HTTPS_PROXY, and NO_PROXY
# environment variables, as well as their lowercase equivalents (note
# that libcurl doesn't recognize the uppercase variables).
if test -f "${SHARED_DIR}/proxy-conf.sh"
then
    # Disable xtrace: proxy-conf.sh may export HTTP_PROXY with embedded credentials.
    [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/proxy-conf.sh"
    if [[ "${WAS_TRACING}" == true ]]; then
        set -x
    fi
fi

# OpenShift clusters intalled with platform type External is handled as 'None'
# by the e2e framework, even through it was installed in an infrastructure (CLUSTER_TYPE)
# integrated by OpenShift (like AWS).
STATUS_PLATFORM_NAME="$(oc get Infrastructure cluster -o jsonpath='{.status.platform}' || true)"
if [[ "${STATUS_PLATFORM_NAME-}" == "External" ]]; then
    export CLUSTER_TYPE="external"
fi

if [[ -n "${TEST_CSI_DRIVER_MANIFEST}" ]]; then
    export TEST_CSI_DRIVER_FILES=${SHARED_DIR}/${TEST_CSI_DRIVER_MANIFEST}
fi
if [[ -n "${TEST_OCP_CSI_DRIVER_MANIFEST}" ]] && [[ -e "${SHARED_DIR}/${TEST_OCP_CSI_DRIVER_MANIFEST}" ]]; then
    export TEST_OCP_CSI_DRIVER_FILES=${SHARED_DIR}/${TEST_OCP_CSI_DRIVER_MANIFEST}
fi

trap 'CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} && wait; fi' TERM

mkdir -p "${HOME}"

# OpenSSH in this pod needs a passwd row for the random CI UID and a default
# identity so tests can SSH to the bastion host in SHARED_DIR.
if [[ -n "${TEST_USE_PROVISIONED_BASTION-}" ]]; then
    if [[ ! -s "${SHARED_DIR}/bastion_public_address" ]]; then
        echo >&2 "TEST_USE_PROVISIONED_BASTION is set but ${SHARED_DIR}/bastion_public_address is missing"
        exit 1
    fi
    if [[ ! -s "${CLUSTER_PROFILE_DIR}/ssh-privatekey" ]]; then
        echo >&2 "TEST_USE_PROVISIONED_BASTION is set but ${CLUSTER_PROFILE_DIR}/ssh-privatekey is missing"
        exit 1
    fi
    if ! whoami &>/dev/null; then
        if [[ ! -w /etc/passwd ]]; then
            echo >&2 "Cannot register UID $(id -u): /etc/passwd is not writable"
            exit 1
        fi
        echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> /etc/passwd
        if ! whoami &>/dev/null; then
            echo >&2 "Failed to register UID $(id -u) in /etc/passwd"
            exit 1
        fi
    fi
    mkdir -p "${HOME}/.ssh"
    chmod 0700 "${HOME}/.ssh"
    cp "${CLUSTER_PROFILE_DIR}/ssh-privatekey" "${HOME}/.ssh/id_rsa"
    chmod 0600 "${HOME}/.ssh/id_rsa"
fi

# if the cluster profile included an insights secret, install it to the cluster to
# report support data from the support-operator
if [[ -f "${CLUSTER_PROFILE_DIR}/insights-live.yaml" ]]; then
    oc create -f "${CLUSTER_PROFILE_DIR}/insights-live.yaml" || true
fi

if [[ -n "${TEST_REQUIRES_SSH-}" ]]; then
    # if this test requires an SSH bastion and one is not installed, configure it
    KUBE_SSH_BASTION="$( oc --insecure-skip-tls-verify get node -l node-role.kubernetes.io/master -o 'jsonpath={.items[0].status.addresses[?(@.type=="ExternalIP")].address}' ):22"
    KUBE_SSH_KEY_PATH=${CLUSTER_PROFILE_DIR}/ssh-privatekey
    export KUBE_SSH_BASTION KUBE_SSH_KEY_PATH

    export SSH_BASTION_NAMESPACE=test-ssh-bastion
    echo "Setting up ssh bastion"

    # configure the local container environment to have the correct SSH configuration
    mkdir -p ~/.ssh
    cp "${KUBE_SSH_KEY_PATH}" ~/.ssh/id_rsa
    chmod 0600 ~/.ssh/id_rsa
    if ! whoami &> /dev/null; then
        if [[ -w /etc/passwd ]]; then
            echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> /etc/passwd
        fi
    fi

    # if this is run from a flow that does not have the ssh-bastion step, deploy the bastion
    if ! oc get -n "${SSH_BASTION_NAMESPACE}" ssh-bastion; then
        curl https://raw.githubusercontent.com/eparis/ssh-bastion/master/deploy/deploy.sh | bash -x
    fi

    # locate the bastion host for use within the tests
    for _ in $(seq 0 30); do
        # AWS fills only .hostname of a service
        BASTION_HOST=$(oc get service -n "${SSH_BASTION_NAMESPACE}" ssh-bastion -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
        if [[ -n "${BASTION_HOST}" ]]; then break; fi
        # Azure fills only .ip of a service. Use it as bastion host.
        BASTION_HOST=$(oc get service -n "${SSH_BASTION_NAMESPACE}" ssh-bastion -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
        if [[ -n "${BASTION_HOST}" ]]; then break; fi
        echo "Waiting for SSH bastion load balancer service"
        sleep 10
    done
    if [[ -z "${BASTION_HOST}" ]]; then
        echo >&2 "Failed to find bastion address, exiting"
        exit 1
    fi
    export KUBE_SSH_BASTION="${BASTION_HOST}:22"
fi

if [[ -f "${SHARED_DIR}/mirror-tests-image" ]]; then
    TEST_ARGS="${TEST_ARGS:-}"
    TEST_ARGS+=" --from-repository=$(<"${SHARED_DIR}/mirror-tests-image")"
fi

TEST_ARGS="${TEST_ARGS:-} ${SHARD_ARGS:-}"

# set up cloud-provider-specific env vars
case "${CLUSTER_TYPE}" in
gcp|gcp-arm64)
    export GOOGLE_APPLICATION_CREDENTIALS="${GCP_SHARED_CREDENTIALS_FILE}"
    # In k8s 1.24 this is required to run GCP PD tests. See: https://github.com/kubernetes/kubernetes/pull/109541
    export ENABLE_STORAGE_GCE_PD_DRIVER="yes"
    export KUBE_SSH_USER=core
    mkdir -p ~/.ssh
    cp "${CLUSTER_PROFILE_DIR}/ssh-privatekey" ~/.ssh/google_compute_engine || true
    # TODO: make openshift-tests auto-discover this from cluster config
    PROJECT="$(oc get -o jsonpath='{.status.platformStatus.gcp.projectID}' infrastructure cluster)"
    REGION="$(oc get -o jsonpath='{.status.platformStatus.gcp.region}' infrastructure cluster)"
    export TEST_PROVIDER="{\"type\":\"gce\",\"region\":\"${REGION}\",\"multizone\": true,\"multimaster\":true,\"projectid\":\"${PROJECT}\"}"
    ;;
aws|aws-arm64|aws-eusc)
    mkdir -p ~/.ssh
    cp "${CLUSTER_PROFILE_DIR}/ssh-privatekey" ~/.ssh/kube_aws_rsa || true
    export PROVIDER_ARGS="-provider=aws -gce-zone=us-east-1"
    # TODO: make openshift-tests auto-discover this from cluster config
    REGION="$(oc get -o jsonpath='{.status.platformStatus.aws.region}' infrastructure cluster)"
    ZONE="$(oc get -o jsonpath='{.items[0].metadata.labels.failure-domain\.beta\.kubernetes\.io/zone}' nodes)"
    export TEST_PROVIDER="{\"type\":\"aws\",\"region\":\"${REGION}\",\"zone\":\"${ZONE}\",\"multizone\":true,\"multimaster\":true}"
    export KUBE_SSH_USER=core
    ;;
azure4|azure-arm64) export TEST_PROVIDER=azure;;
azurestack)
    export TEST_PROVIDER="none"
    export AZURE_AUTH_LOCATION=${SHARED_DIR}/osServicePrincipal.json
    export SSL_CERT_FILE="${CLUSTER_PROFILE_DIR}/ca.pem"
    ;;
vsphere)
    # The test suite requires a vSphere config file with explicit user and password fields.
    [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/govc.sh"
    export VSPHERE_CONF_FILE="${SHARED_DIR}/vsphere.conf"
    oc -n openshift-config get cm/cloud-provider-config -o jsonpath='{.data.config}' > "$VSPHERE_CONF_FILE"
    sed -i "/secret-name \=/c user = \"${GOVC_USERNAME}\"" "$VSPHERE_CONF_FILE"
    sed -i "/secret-namespace \=/c password = \"${GOVC_PASSWORD}\"" "$VSPHERE_CONF_FILE"
    if [[ "${WAS_TRACING}" == true ]]; then
        set -x
    fi
    export TEST_PROVIDER=vsphere;;
alibabacloud)
    mkdir -p ~/.ssh
    cp "${CLUSTER_PROFILE_DIR}/ssh-privatekey" ~/.ssh/kube_alibaba_rsa || true
    export PROVIDER_ARGS="-provider=alibabacloud -gce-zone=us-east-1"
    # TODO: make openshift-tests auto-discover this from cluster config
    REGION="$(oc get -o jsonpath='{.status.platformStatus.alibabacloud.region}' infrastructure cluster)"
    export TEST_PROVIDER="{\"type\":\"alibabacloud\",\"region\":\"${REGION}\",\"multizone\":true,\"multimaster\":true}"
    export KUBE_SSH_USER=core
;;
openstack*)
    [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/cinder_credentials.sh"
    if [[ "${WAS_TRACING}" == true ]]; then
        set -x
    fi
    if test -n "${HTTP_PROXY:-}" -o -n "${HTTPS_PROXY:-}"; then
        export TEST_PROVIDER='{"type":"openstack","disconnected":true}'
    else
        export TEST_PROVIDER='{"type":"openstack"}'
    fi
    ;;
ovirt) export TEST_PROVIDER='{"type":"ovirt"}';;
ibmcloud*)
    export TEST_PROVIDER='{"type":"ibmcloud"}'
    [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
    set +x
    IC_API_KEY="$(< "${CLUSTER_PROFILE_DIR}/ibmcloud-api-key")"
    export IC_API_KEY
    if [[ "${WAS_TRACING}" == true ]]; then
        set -x
    fi
    ;;
powervs*)
    #export TEST_PROVIDER='{"type":"powervs"}' # TODO In the future, powervs will be a supprted test type
    export TEST_PROVIDER='{"type":"ibmcloud"}'
    [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
    set +x
    IC_API_KEY=$(sed -e 's,^.*"apikey":",,' -e 's,".*$,,' "${SHARED_DIR}/powervs-config.json")
    IBMCLOUD_API_KEY=${IC_API_KEY}
    export IC_API_KEY
    export IBMCLOUD_API_KEY
    if [[ "${WAS_TRACING}" == true ]]; then
        set -x
    fi
    ;;
nutanix) export TEST_PROVIDER='{"type":"nutanix"}' ;;
external) export TEST_PROVIDER='{"type":"external"}' ;;
*) echo >&2 "Unsupported cluster type '${CLUSTER_TYPE}'"; exit 1;;
esac

function ash_dns_probe_host() {
    local label="$1"
    local host="$2"
    local start_ns end_ns elapsed_ms rc status output answers detail
    if [[ -z "${host}" ]]; then
        echo "probe=${label} skipped=hostname-unavailable"
        return 0
    fi

    start_ns="$(date +%s%N)"
    if output="$(timeout 8s getent ahosts "${host}" 2>&1)"; then
        status="ok"
        rc=0
    else
        rc=$?
        status="failed"
    fi
    end_ns="$(date +%s%N)"
    elapsed_ms=$(((end_ns - start_ns) / 1000000))
    answers="$(printf '%s\n' "${output}" | awk 'NF && !seen[$1]++ { printf "%s%s", separator, $1; separator=","; if (++count == 4) exit }')"
    detail="$(printf '%s' "${output}" | tr '\n' ' ' | cut -c1-300)"
    printf 'dns probe=%s host=%s status=%s exit=%s elapsed_ms=%s addresses=%s detail=%s\n' \
        "${label}" "${host}" "${status}" "${rc}" "${elapsed_ms}" "${answers:-none}" "${detail:-none}"
}

function ash_https_probe() {
    local label="$1"
    local host="$2"
    local result status exit_code start_ns end_ns http_status
    if [[ -z "${host}" ]]; then
        printf 'https probe=%s skipped=hostname-unavailable\n' "${label}"
        return 0
    fi

    start_ns="$(date +%s%N)"
    if result="$(timeout 12s curl --silent --show-error --connect-timeout 5 --max-time 10 \
        --output /dev/null --write-out 'http_code=%{http_code} dns_time=%{time_namelookup} connect_time=%{time_connect} total_time=%{time_total}' \
        "https://${host}/" 2>&1)"; then
        status="ok"
        exit_code=0
    else
        exit_code=$?
        status="failed"
    fi
    end_ns="$(date +%s%N)"
    http_status="$(printf '%s\n' "${result}" | sed -n 's/.*http_code=\([0-9][0-9][0-9]\).*/\1/p' | tail -n 1)"
    printf 'https probe=%s transport=%s command_exit=%s http_status=%s elapsed_ms=%s detail=%s\n' \
        "${label}" "${status}" "${exit_code}" "${http_status:-unknown}" \
        "$(((end_ns - start_ns) / 1000000))" \
        "$(printf '%s' "${result}" | tr '\n' ' ' | cut -c1-300 | sed 's/^$/none/')"
}

function ash_dns_probe_once() {
    local timestamp resolver api_result api_status api_rc api_start api_end
    local route_host="${ASH_DNS_ROUTE_HOST:-}"
    local registry_route_host="${ASH_DNS_IMAGE_REGISTRY_ROUTE_HOST:-}"
    if [[ -z "${route_host}" ]]; then
        route_host="$(timeout 15s oc get route console -n openshift-console -o jsonpath='{.spec.host}' 2>/dev/null || true)"
        if [[ -n "${route_host}" ]]; then
            ASH_DNS_ROUTE_HOST="${route_host}"
        fi
    fi
    if [[ -z "${registry_route_host}" ]]; then
        registry_route_host="$(timeout 15s oc get routes -n openshift-image-registry \
            -o custom-columns=NAME:.metadata.name,HOST:.spec.host --no-headers 2>/dev/null \
            | awk '$1 ~ /^test-disruption-/ { print $2; exit }' || true)"
    fi
    timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    resolver="$(awk '$1 == "nameserver" { printf "%s%s", separator, $2; separator="," }' /etc/resolv.conf 2>/dev/null)"
    echo "probe_time=${timestamp} resolver=${resolver:-unknown}"

    ash_dns_probe_host api "${ASH_DNS_API_HOST:-}"
    ash_dns_probe_host console-route "${route_host}"
    ash_dns_probe_host image-registry-route "${registry_route_host}"
    ash_dns_probe_host external "${ASH_DNS_EXTERNAL_HOST:-example.com}"

    api_start="$(date +%s%N)"
    if api_result="$(timeout 15s oc --request-timeout=10s get nodes -o name 2>&1 >/dev/null)"; then
        api_status="ok"
        api_rc=0
    else
        api_rc=$?
        api_status="failed"
    fi
    api_end="$(date +%s%N)"
    printf 'api probe=status-%s exit=%s elapsed_ms=%s detail=%s\n' \
        "${api_status}" "${api_rc}" "$(((api_end - api_start) / 1000000))" \
        "$(printf '%s' "${api_result}" | tr '\n' ' ' | cut -c1-300 | sed 's/^$/none/')"

    ash_https_probe console-route "${route_host}"
    ash_https_probe image-registry-route "${registry_route_host}"
}

function ash_log_storage_diagnostics() {
    [[ -n "${ash_diagnostics_file}" ]] || return 0

    local event_output event_status matching_events
    echo "storage_snapshot_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "Azure CSI driver pods:"
    timeout 15s oc get pods -n openshift-cluster-csi-drivers -o wide 2>&1 || true
    echo "CSI drivers:"
    timeout 15s oc get csidrivers 2>&1 || true
    echo "Storage classes:"
    timeout 15s oc get storageclass 2>&1 || true
    echo "Recent Azure storage and volume events:"
    if event_output="$(timeout 15s oc get events -A --sort-by=.lastTimestamp 2>&1)"; then
        matching_events="$(printf '%s\n' "${event_output}" \
            | grep -Ei 'azure-file|azure-disk|file\.csi\.azure\.com|disk\.csi\.azure\.com|PersistentVolume|ExternalProvisioning|FailedMount|FailedAttachVolume|ProvisioningFailed' \
            | tail -n 80 || true)"
        if [[ -n "${matching_events}" ]]; then
            printf '%s\n' "${matching_events}"
        else
            echo "No matching Azure storage or volume events found."
        fi
    else
        event_status=$?
        printf 'event query failed exit=%s detail=%s\n' "${event_status}" \
            "$(printf '%s' "${event_output}" | tr '\n' ' ' | cut -c1-300)"
    fi
}

function ash_log_test_progress() {
    [[ -n "${ash_diagnostics_file}" ]] || return 0

    local timestamp processes junit_dir junit_count
    timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if ! processes="$(ps -eo pid,ppid,etime,stat,comm 2>/dev/null | awk '
        $5 == "openshift-tests" {
            printf "%s pid=%s ppid=%s elapsed=%s state=%s", separator, $1, $2, $3, $4
            separator = ";"
        }
        END { if (separator == "") printf "none" }
    ')"; then
        processes=unavailable
    fi

    junit_dir="${ARTIFACT_DIR}/junit"
    if [[ -d "${junit_dir}" ]]; then
        if ! junit_count="$(find "${junit_dir}" -type f -name '*.xml' 2>/dev/null | wc -l | tr -d '[:space:]')"; then
            junit_count=unavailable
        fi
    else
        junit_count=0
    fi

    printf 'test_progress time=%s processes=%s junit_count=%s\n' \
        "${timestamp}" "${processes}" "${junit_count}" >> "${ash_diagnostics_file}" || true
}

function ash_log_diagnostic_event() {
    [[ -n "${ash_diagnostics_file}" ]] || return 0
    printf 'event_time=%s event=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "${ash_diagnostics_file}" || true
}

function start_ash_dns_diagnostics() {
    if [[ "${CLUSTER_TYPE}" != "azurestack" || "${ASH_E2E_DNS_DIAGNOSTICS:-false}" != "true" ]]; then
        return 0
    fi

    local diagnostics_file="${ARTIFACT_DIR}/ash-connectivity.log"
    ash_diagnostics_file="${diagnostics_file}"
    mkdir -p "${ARTIFACT_DIR}"
    local api_server
    api_server="$(oc config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"
    ASH_DNS_API_HOST="${api_server#*://}"
    ASH_DNS_API_HOST="${ASH_DNS_API_HOST%%/*}"
    ASH_DNS_API_HOST="${ASH_DNS_API_HOST%%:*}"
    ASH_DNS_ROUTE_HOST="$(timeout 15s oc get route console -n openshift-console -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    export ASH_DNS_API_HOST ASH_DNS_ROUTE_HOST
    export ASH_DNS_EXTERNAL_HOST="${ASH_DNS_EXTERNAL_HOST:-example.com}"

    echo "Starting opt-in ASH connectivity diagnostics; output: ${diagnostics_file}"
    {
        echo "ASH e2e connectivity diagnostics"
        echo "api_host=${ASH_DNS_API_HOST:-unavailable}"
        echo "route_host=${ASH_DNS_ROUTE_HOST:-unavailable}"
        ash_dns_probe_once
        ash_log_test_progress
        echo "Node zone labels:"
        timeout 15s oc get nodes -L topology.kubernetes.io/zone,failure-domain.beta.kubernetes.io/zone 2>&1 || true
        echo "CSI node topology:"
        timeout 15s oc get csinodes -o yaml 2>&1 || true
        ash_log_storage_diagnostics
    } >> "${diagnostics_file}" 2>&1 || true

    (
        sleep_pid=""
        trap 'if [[ -n "${sleep_pid}" ]]; then kill "${sleep_pid}" 2>/dev/null || true; fi; exit 0' TERM INT
        while true; do
            sleep 300 &
            sleep_pid="$!"
            wait "${sleep_pid}" || true
            ash_dns_probe_once
            ash_log_test_progress
            ash_log_storage_diagnostics
        done
    ) >> "${diagnostics_file}" 2>&1 &
    ash_dns_probe_pid="$!"
}

start_ash_dns_diagnostics

mkdir -p /tmp/output
cd /tmp/output

if [[ "${CLUSTER_TYPE}" == "gcp" || "${CLUSTER_TYPE}" == "gcp-arm64" ]]; then
    pushd /tmp
    curl -O https://dl.google.com/dl/cloudsdk/channels/rapid/downloads/google-cloud-sdk-468.0.0-linux-x86_64.tar.gz
    tar -xzf google-cloud-sdk-468.0.0-linux-x86_64.tar.gz
    export PATH=$PATH:/tmp/google-cloud-sdk/bin
    mkdir gcloudconfig
    export CLOUDSDK_CONFIG=/tmp/gcloudconfig
    [[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
    set +x
    UNIVERSE_DOMAIN=$(jq -r ".universe_domain // empty" "${GCP_SHARED_CREDENTIALS_FILE}" 2>/dev/null)
    if [[ -n "${UNIVERSE_DOMAIN}" ]]; then
      export GOOGLE_CLOUD_UNIVERSE_DOMAIN="${UNIVERSE_DOMAIN}"
      gcloud config set universe_domain "${UNIVERSE_DOMAIN}"
    fi
    gcloud auth activate-service-account --key-file="${GCP_SHARED_CREDENTIALS_FILE}"
    gcloud config set project "${PROJECT}"
    if [[ "${WAS_TRACING}" == true ]]; then
        set -x
    fi
    popd
fi

# Preserve the && chaining in this function, because it is called from and AND-OR list so it doesn't get errexit.
function upgrade() {
    set -x &&
    TARGET_RELEASES="${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE:-}" &&
    if [[ -f "${SHARED_DIR}/override-upgrade" ]]; then
        TARGET_RELEASES="$(< "${SHARED_DIR}/override-upgrade")" &&
        echo "Overriding upgrade target to ${TARGET_RELEASES}"
    fi &&
    openshift-tests run-upgrade "${TEST_UPGRADE_SUITE}" \
        --to-image "${TARGET_RELEASES}" \
        --options "${TEST_UPGRADE_OPTIONS-}" \
        --provider "${TEST_PROVIDER}" \
        -o "${ARTIFACT_DIR}/e2e.log" \
        --junit-dir "${ARTIFACT_DIR}/junit" &
    wait "$!" &&
    set +x
}

# mco_upgrade runs MCO upgrade TCs as explicit pre-upgrade and post-upgrade
# phases around the standard cluster upgrade driver. The phase labels only
# select tests; this function owns the ordering and verifies the upgrade
# completed to a different release image before starting post-upgrade tests.
function mco_upgrade() {
    local target_release initial_image upgrade_state upgraded_image desired_image
    local mco_upgrade_suite="openshift/machine-config-operator/upgrade"

    target_release="${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE:-}"
    if [[ -f "${SHARED_DIR}/override-upgrade" ]]; then
        target_release="$(<"${SHARED_DIR}/override-upgrade")"
        echo "Overriding upgrade target to ${target_release}"
    fi
    if [[ -z "${target_release}" ]]; then
        echo >&2 "No upgrade target was provided"
        return 1
    fi

    initial_image="$(oc get clusterversion/version -o jsonpath='{.status.history[0].image}')"
    if [[ -z "${initial_image}" ]]; then
        echo >&2 "Could not determine the installed release image before the MCO pre-upgrade phase"
        return 1
    fi

    echo "MCO upgrade phase 1/3: run pre-upgrade tests on ${initial_image}"
    openshift-tests run "${mco_upgrade_suite}" ${TEST_ARGS:-} \
        --run "MCOUpgrade:Pre" \
        --provider "${TEST_PROVIDER}" \
        -o "${ARTIFACT_DIR}/mco-upgrade-pre.log" \
        --junit-dir "${ARTIFACT_DIR}/junit"

    echo "MCO upgrade phase 2/3: upgrade to ${target_release}"
    openshift-tests run-upgrade all ${TEST_ARGS:-} \
        --run "Cluster should remain functional during upgrade" \
        --to-image "${target_release}" \
        --options "${TEST_UPGRADE_OPTIONS-}" \
        --provider "${TEST_PROVIDER}" \
        -o "${ARTIFACT_DIR}/mco-upgrade-driver.log" \
        --junit-dir "${ARTIFACT_DIR}/junit"

    upgrade_state="$(oc get clusterversion/version -o jsonpath='{.status.history[0].state}')"
    upgraded_image="$(oc get clusterversion/version -o jsonpath='{.status.history[0].image}')"
    desired_image="$(oc get clusterversion/version -o jsonpath='{.status.desired.image}')"
    if [[ "${upgrade_state}" != "Completed" || -z "${upgraded_image}" || \
        "${upgraded_image}" == "${initial_image}" || "${upgraded_image}" != "${desired_image}" ]]; then
        echo >&2 "MCO post-upgrade tests will not run: ClusterVersion did not complete an upgrade from ${initial_image}"
        oc get clusterversion/version -o yaml
        return 1
    fi

    echo "MCO upgrade phase 3/3: run post-upgrade tests on ${upgraded_image}"
    openshift-tests run "${mco_upgrade_suite}" ${TEST_ARGS:-} \
        --run "MCOUpgrade:Post" \
        --provider "${TEST_PROVIDER}" \
        -o "${ARTIFACT_DIR}/mco-upgrade-post.log" \
        --junit-dir "${ARTIFACT_DIR}/junit"
}

# upgrade_conformance runs the upgrade and the parallel tests, and exits with an error if either fails.
function upgrade_conformance() {
    local exit_code=0 &&
    upgrade || exit_code=$? &&
    PROGRESSING="$(oc get -o jsonpath='{.status.conditions[?(@.type == "Progressing")].status}' clusterversion version)" &&
    HISTORY_LENGTH="$(oc get -o jsonpath='{range .status.history[*]}{.version}{"\n"}{end}' clusterversion version | wc -l)" &&
    if test 2 -gt "${HISTORY_LENGTH}"
    then
        echo "Skipping conformance suite because ClusterVersion only has ${HISTORY_LENGTH} entries, so an update was not run"
    elif test False != "${PROGRESSING}"
    then
        echo "Skipping conformance suite because post-update ClusterVersion Progressing=${PROGRESSING}"
    else
        TEST_LIMIT_START_TIME="$(date +%s)" TEST_SUITE=openshift/conformance/parallel suite || exit_code=$?
    fi &&
    return $exit_code
}

# upgrade_rt runs the rt test suite, the upgrade, and the rt test suite again, and exits with an error if any calls fail
function upgrade_rt() {
    local exit_code=0 &&
    TEST_SUITE=openshift/nodes/realtime suite || exit_code=$? &&
    upgrade || exit_code=$? &&
    TEST_SUITE=openshift/nodes/realtime suite || exit_code=$? &&
    return $exit_code
}

function upgrade_paused() {
    set -x
    unset TEST_SUITE
    TARGET_RELEASES="${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE:-}"
    if [[ -f "${SHARED_DIR}/override-upgrade" ]]; then
        TARGET_RELEASES="$(< "${SHARED_DIR}/override-upgrade")"
        echo "Overriding upgrade target to ${TARGET_RELEASES}"
    fi
    # Split TARGET_RELEASES by commas, producing two releases
    OPENSHIFT_UPGRADE0_RELEASE_IMAGE_OVERRIDE="$(echo $TARGET_RELEASES | cut -f1 -d,)"
    OPENSHIFT_UPGRADE1_RELEASE_IMAGE_OVERRIDE="$(echo $TARGET_RELEASES | cut -f2 -d,)"

    # Mimic https://github.com/openshift/installer/blob/98d5859f6cb6d2660cf9ffbed8885d9c9907ec56/pkg/asset/ignition/bootstrap/cvoignore.go#L142-L158
    # which is available from 4.21+
    installed_version=$(oc get clusterversion version -o jsonpath='{.status.history[-1].version}')
    echo "The installed version is $installed_version"
    if [[ $installed_version == "4.20."* ]]; then
        echo "Overriding the cluster-scoped 'openshift' ClusterImagePolicy"
        oc patch clusterversion version --type json -p '[{"op": "add", "path": "/spec/overrides", "value": [{"group": "config.openshift.io", "kind": "ClusterImagePolicy", "name": "openshift", "namespace": "", "unmanaged": true}]}]'
        echo "Showing the ClusterVersion spec"
        oc get clusterversion version -o jsonpath-as-json='{.spec}'
    fi

    oc patch mcp/worker --type merge --patch '{"spec":{"paused":true}}'

    echo "Starting control-plane upgrade to ${OPENSHIFT_UPGRADE0_RELEASE_IMAGE_OVERRIDE}"
    openshift-tests run-upgrade "${TEST_UPGRADE_SUITE}" "${TEST_ARGS:-}" \
        --to-image "${OPENSHIFT_UPGRADE0_RELEASE_IMAGE_OVERRIDE}" \
        --options "${TEST_UPGRADE_OPTIONS-}" \
        --provider "${TEST_PROVIDER}" \
        -o "${ARTIFACT_DIR}/e2e.log" \
        --junit-dir "${ARTIFACT_DIR}/junit" &
    wait "$!"
    echo "Upgraded control-plane to ${OPENSHIFT_UPGRADE0_RELEASE_IMAGE_OVERRIDE}"

    echo "Starting control-plane upgrade to ${OPENSHIFT_UPGRADE1_RELEASE_IMAGE_OVERRIDE}"
    openshift-tests run-upgrade "${TEST_UPGRADE_SUITE}" \
        --to-image "${OPENSHIFT_UPGRADE1_RELEASE_IMAGE_OVERRIDE}" "${TEST_ARGS_2:-}" \
        --options "${TEST_UPGRADE_OPTIONS-}" \
        --provider "${TEST_PROVIDER}" \
        -o "${ARTIFACT_DIR}/e2e.log" \
        --junit-dir "${ARTIFACT_DIR}/junit" &
    wait "$!"
    echo "Upgraded control-plane to ${OPENSHIFT_UPGRADE1_RELEASE_IMAGE_OVERRIDE}"

    echo "Starting worker upgrade to ${OPENSHIFT_UPGRADE1_RELEASE_IMAGE_OVERRIDE}"
    oc patch mcp/worker --type merge --patch '{"spec":{"paused":false}}'
    openshift-tests run-upgrade all \
        --to-image "${OPENSHIFT_UPGRADE1_RELEASE_IMAGE_OVERRIDE}" \
        --options "${TEST_UPGRADE_OPTIONS-}" \
        --provider "${TEST_PROVIDER}" \
        -o "${ARTIFACT_DIR}/e2e.log" \
        --junit-dir "${ARTIFACT_DIR}/junit" &
    wait "$!"
    echo "Upgraded workers to ${OPENSHIFT_UPGRADE1_RELEASE_IMAGE_OVERRIDE}"
    set +x
}


# Preserve the && chaining in this function, because it is called from and AND-OR list so it doesn't get errexit.
function suite() {
    if [[ -n "${TEST_SKIPS}" ]]; then
        TESTS="$(openshift-tests run --dry-run --provider "${TEST_PROVIDER}" "${TEST_SUITE}")" &&
        echo "${TESTS}" | grep -v "${TEST_SKIPS}" >/tmp/tests &&
        echo "Tests to be skipped:" &&
        echo "${TESTS}" | grep "${TEST_SKIPS}" || { exit_code=$?; echo 'Error: no tests were found matching the TEST_SKIPS regex:'; echo "$TEST_SKIPS"; return $exit_code; } &&
        TEST_ARGS="${TEST_ARGS:-} --file /tmp/tests" &&

        # Warn about individual skip patterns that match nothing.
        # Assumes \| is only used as a top-level OR (true for all known usages at the time of writing).
        echo "${TEST_SKIPS}" | sed 's/\\|/\n/g' | while IFS= read -r pattern; do
            [[ -z "${pattern}" ]] && continue
            echo "${TESTS}" | grep "${pattern}" > /dev/null 2>&1 ||
                echo "Warning: TEST_SKIPS pattern matched 0 tests (test renamed/removed or regex invalid): ${pattern}"
        done
    fi &&

    set -x &&
    ash_log_diagnostic_event "openshift-tests-start suite=${TEST_SUITE}" &&
    openshift-tests run "${TEST_SUITE}" ${TEST_ARGS:-} \
        --provider "${TEST_PROVIDER}" \
        -o "${ARTIFACT_DIR}/e2e.log" \
        --junit-dir "${ARTIFACT_DIR}/junit" &
    local test_pid="$!"
    local test_exit_code=0
    if wait "${test_pid}"; then
        test_exit_code=0
    else
        test_exit_code=$?
    fi
    ash_log_diagnostic_event "openshift-tests-exit exit_code=${test_exit_code}"
    ash_log_test_progress
    set +x
    return "${test_exit_code}"
}

function wait_for_ipsec_full_mode() {
  until
    timeout 30s oc rollout status daemonset/ovn-ipsec-host -n openshift-ovn-kubernetes && \
    oc wait --for=delete daemonset/ovn-ipsec-containerized -n openshift-ovn-kubernetes --timeout=30s;
  do
    echo "ovn-ipsec-host daemonset is not available yet (or) ovn-ipsec-containerized daemonset is still deployed"
    sleep 30s
  done
  wait_for_cluster_operators_ready
}

function wait_for_ipsec_external_mode() {
  until
    oc wait --for=delete daemonset/ovn-ipsec-host -n openshift-ovn-kubernetes --timeout=30s;
  do
    echo "ovn-ipsec-host daemonset is not removed yet"
    sleep 30s
  done
  wait_for_cluster_operators_ready
}

function wait_for_cluster_operators_ready() {
  until
    oc wait clusteroperators --all --for='condition=Available=True' --timeout=30s && \
    oc wait clusteroperators --all --for='condition=Progressing=False' --timeout=30s && \
    oc wait clusteroperators --all --for='condition=Degraded=False' --timeout=30s;
  do
    echo "Cluster Operators Degraded=True,Progressing=True,or Available=False"
    sleep 30s
  done
}

echo "$(date +%s)" > "${SHARED_DIR}/TEST_TIME_TEST_START"

oc -n openshift-config patch cm admin-acks --patch '{"data":{"ack-4.8-kube-1.22-api-removals-in-4.9":"true"}}' --type=merge || echo 'failed to ack the 4.9 Kube v1beta1 removals; possibly API-server issue, or a pre-4.8 release image'

# wait for ClusterVersion to level, until https://bugzilla.redhat.com/show_bug.cgi?id=2009845 makes it back to all 4.9 releases being installed in CI
oc wait --for=condition=Progressing=False --timeout=2m clusterversion/version

# wait up to 10m for the number of nodes to match the number of machines
i=0
node_check_interval=30
node_check_limit=20
# AWS Local Zone nodes usually take much more to be ready.
test -n "${AWS_EDGE_POOL_ENABLED-}" && node_check_limit=60
while true
do
    MACHINECOUNT="$(kubectl get machines -A --no-headers | wc -l)"
    NODECOUNT="$(kubectl get nodes --no-headers | wc -l)"
    if [ "${MACHINECOUNT}" -le "${NODECOUNT}" ]
    then
      cat >"${ARTIFACT_DIR}/junit_nodes.xml" <<EOF
      <testsuite name="cluster nodes" tests="1" failures="0">
        <testcase name="node count should match or exceed machine count"/>
      </testsuite>
EOF
        echo "$(date) - node count ($NODECOUNT) now matches or exceeds machine count ($MACHINECOUNT)"
        break
    fi
    echo "$(date) [$i/$node_check_limit] - $MACHINECOUNT Machines - $NODECOUNT Nodes"
    sleep $node_check_interval
    i=$((i+1))
    if [ $i -gt $node_check_limit ]; then
      MACHINELIST="$(kubectl get machines -A)"
      NODELIST="$(kubectl get nodes)"
      cat >"${ARTIFACT_DIR}/junit_nodes.xml" <<EOF
      <testsuite name="cluster nodes" tests="1" failures="1">
        <testcase name="node count should match or exceed machine count">
          <failure message="">
            Timed out waiting for node count ($NODECOUNT) to equal or exceed machine count ($MACHINECOUNT).
            $MACHINELIST
            $NODELIST
          </failure>
        </testcase>
      </testsuite>
EOF

        echo "Timed out waiting for node count ($NODECOUNT) to equal or exceed machine count ($MACHINECOUNT)."
        # If we enabled the ssh bastion pod, attempt to gather journal logs from each machine, regardless
        # if it made it to a node or not.
        if [[ -n "${TEST_REQUIRES_SSH-}" ]]; then
            echo "Attempting to gather system journal logs from each machine via ssh bastion pod"
            mkdir -p "${ARTIFACT_DIR}/ssh-bastion-gather/"

            # This returns each IP all on one line, separated by spaces:
            machine_ips="$(oc --insecure-skip-tls-verify get machines -n openshift-machine-api -o 'jsonpath={.items[*].status.addresses[?(@.type=="InternalIP")].address}')"
            echo "Found machine IPs: $machine_ips"
            ingress_host="$(oc get service --all-namespaces -l run=ssh-bastion -o go-template='{{ with (index (index .items 0).status.loadBalancer.ingress 0) }}{{ or .hostname .ip }}{{end}}')"
            echo "Ingress host: $ingress_host"

            # Disable errors so we keep trying hosts if any of these commands fail.
            set +e
            for ip in $machine_ips
            do
                echo "Gathering journalctl logs from ${ip}"
                ssh -i "${KUBE_SSH_KEY_PATH}" -o StrictHostKeyChecking=no -o ProxyCommand="ssh -i ${KUBE_SSH_KEY_PATH} -A -o StrictHostKeyChecking=no -o ServerAliveInterval=30 -W %h:%p core@${ingress_host}" core@$ip "sudo journalctl --no-pager" > "${ARTIFACT_DIR}/ssh-bastion-gather/${ip}-journal.log"
                ssh -i "${KUBE_SSH_KEY_PATH}" -o StrictHostKeyChecking=no -o ProxyCommand="ssh -i ${KUBE_SSH_KEY_PATH} -A -o StrictHostKeyChecking=no -o ServerAliveInterval=30 -W %h:%p core@${ingress_host}" core@$ip "sudo /sbin/ip addr show" > "${ARTIFACT_DIR}/ssh-bastion-gather/${ip}-ip-addr-show.log"
                ssh -i "${KUBE_SSH_KEY_PATH}" -o StrictHostKeyChecking=no -o ProxyCommand="ssh -i ${KUBE_SSH_KEY_PATH} -A -o StrictHostKeyChecking=no -o ServerAliveInterval=30 -W %h:%p core@${ingress_host}" core@$ip "sudo /sbin/ip route show" > "${ARTIFACT_DIR}/ssh-bastion-gather/${ip}-ip-route-show.log"
            done
            set -e
        fi

        exit 1
    fi
done

# wait for all nodes to reach Ready=true to ensure that all machines and nodes came up, before we run
# any e2e tests that might require specific workload capacity.
echo "$(date) - waiting for nodes to be ready..."
ret=0
oc wait nodes --all --for=condition=Ready=true --timeout=10m || ret=$?
if [[ "$ret" == 0 ]]; then
      cat >"${ARTIFACT_DIR}/junit_node_ready.xml" <<EOF
      <testsuite name="cluster nodes ready" tests="1" failures="0">
        <testcase name="all nodes should be ready"/>
      </testsuite>
EOF
    echo "$(date) - all nodes are ready"
else
    set +e
    getNodeResult=$(oc get nodes)
    set -e
    cat >"${ARTIFACT_DIR}/junit_node_ready.xml" <<EOF
    <testsuite name="cluster nodes ready" tests="1" failures="1">
      <testcase name="all nodes should be ready">
        <failure message="">
          Timed out waiting for nodes to be ready. Return code: $ret.
          oc get nodes
          $getNodeResult
        </failure>
      </testcase>
    </testsuite>
EOF
    echo "Timed out waiting for nodes to be ready. Return code: $ret."
    exit 1
fi

# wait for all clusteroperators to reach progressing=false to ensure that we achieved the configuration specified at installation
# time before we run our e2e tests.
echo "$(date) - waiting for clusteroperators to finish progressing..."
oc wait clusteroperators --all --for=condition=Progressing=false --timeout=10m
echo "$(date) - all clusteroperators are done progressing."

# reportedly even the above is not enough for etcd which can still require time to stabilize and rotate certs.
# wait longer if the new command is available, but it won't be present in past releases.
echo "$(date) - waiting for oc adm wait-for-stable-cluster..."
if oc adm wait-for-stable-cluster --minimum-stable-period 2m &>/dev/null; then
	echo "$(date) - oc adm reports cluster is stable."
else
	echo "$(date) - oc adm wait-for-stable-cluster is not available in this release"
fi


# this works around a problem where tests fail because imagestreams aren't imported.  We see this happen for exec session.
count=1
while :
do
  echo "[$(date)] waiting for non-samples imagesteams to import..."
  wait_count=1
  while :
  do
    non_imported_imagestreams=$(oc -n openshift get imagestreams -o go-template='{{range .items}}{{$namespace := .metadata.namespace}}{{$name := .metadata.name}}{{range .status.tags}}{{if not .items}}{{$namespace}}/{{$name}}:{{.tag}}{{"\n"}}{{end}}{{end}}{{end}}')
    if [ -z "${non_imported_imagestreams}" ]
    then
      break 2 # break from outer loop
    fi
    echo "[$(date)] The following image streams are yet to be imported (attempt #${wait_count}):"
    echo "${non_imported_imagestreams}"

    wait_count=$((wait_count+1))
    if (( wait_count > 10 )); then
        break
    fi

    sleep 60
  done

  # Given up after 3 rounds of waiting 10 minutes
  count=$((count+1))
  if (( count > 3 )); then
      echo "[$(date)] Failed to import all image streams after 30 minutes"
      echo $non_imported_imagestreams
      exit 1
  fi

  # image streams won't retry by themselves https://issues.redhat.com/browse/RFE-3660
  set +e
  for imagestream in $non_imported_imagestreams
  do
      echo "[$(date)] Retrying image import $imagestream"
      oc import-image --insecure=true -n "$(echo "$imagestream" | cut -d/ -f1)" "$(echo "$imagestream" | cut -d/ -f2)"
  done
  set -e
done

echo "[$(date)] All imagestreams are imported."

case "${TEST_TYPE}" in
mco-upgrade)
    mco_upgrade
    ;;
upgrade-conformance)
    upgrade_conformance
    ;;
upgrade)
    upgrade
    ;;
upgrade-paused)
    upgrade_paused
    ;;
upgrade-rt)
    upgrade_rt
    ;;
suite-conformance)
    suite
    TEST_LIMIT_START_TIME="$(date +%s)" TEST_SUITE=openshift/conformance/parallel suite
    ;;
suite)
    TEST_LIMIT_START_TIME="$(date +%s)" suite
    ;;
ipsec-suite)
     # Rollout IPsec Full mode and run the suite.
     echo "Rolling out IPsec Full mode"
     oc patch networks.operator.openshift.io cluster --type=merge -p='{"spec":{"defaultNetwork":{"ovnKubernetesConfig":{"ipsecConfig":{"mode":"Full"}}}}}'
     wait_for_ipsec_full_mode
     echo "IPsec Full mode rollout complete. running IPsec test suite now"
     TEST_SUITE=openshift/network/ipsec TEST_ARGS="--run \[sig-network\]\[Feature:IPsec\]" suite

     # Rollout IPsec External mode and run the suite.
     echo "Rolling out IPsec External mode"
     oc patch networks.operator.openshift.io cluster --type=merge -p='{"spec":{"defaultNetwork":{"ovnKubernetesConfig":{"ipsecConfig":{"mode":"External"}}}}}'
     wait_for_ipsec_external_mode
     echo "IPsec External mode rollout complete. running IPsec test suite now"
     TEST_SUITE=openshift/network/ipsec TEST_ARGS="--run \[sig-network\]\[Feature:IPsec\]" suite

     # Rollout IPsec Full mode with NAT-T encapsulation and run the suite.
     oc patch networks.operator.openshift.io cluster --type=merge -p='{"spec":{"defaultNetwork":{"ovnKubernetesConfig":{"ipsecConfig":{"mode":"Full", "full":{"encapsulation": "Always"}}}}}}'
     wait_for_ipsec_full_mode
     echo "IPsec Full mode with NAT-T encapsulation rollout complete. running IPsec test suite now"
     TEST_SUITE=openshift/network/ipsec TEST_ARGS="--run \[sig-network\]\[Feature:IPsec\]" suite
    ;;
*)
    echo >&2 "Unsupported test type '${TEST_TYPE}'"
    exit 1
    ;;
esac
