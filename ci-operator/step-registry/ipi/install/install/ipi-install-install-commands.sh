#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# shellcheck disable=SC1090
source "$LEASE_PROXY_CLIENT_SH"
create_cluster_install_lease_handle=''
destroy_cluster_install_lease_handle=''

function retry-ipi-install-command() {
    local description="${1}"
    shift
    local max_attempts=3
    local attempt
    local attempt_output
    local delay

    for ((attempt = 1; attempt <= max_attempts; attempt++)); do
        if attempt_output="$("$@")"; then
            if ! printf '%s' "${attempt_output}"; then
                echo "WARNING: Failed to emit output from successful ${description}" >&2
                return 1
            fi
            return 0
        fi
        attempt_output=''

        if (( attempt == max_attempts )); then
            echo "WARNING: ${description} failed after ${max_attempts} attempts" >&2
            return 1
        fi

        delay=$((2 ** attempt))
        echo "WARNING: ${description} failed (attempt ${attempt}/${max_attempts}); retrying in ${delay}s" >&2
        sleep "${delay}"
    done
}

function clear-cluster-version-channel() {
    local cvo_manifest="${1}"

    echo "Cluster cannot query OpenShift Update Service (OSUS/Cincinnati)"
    echo "Clearing the channel"
    if ! sed -i '/^  channel:/d' "${cvo_manifest}"; then
        echo "WARNING: Failed to clear the OpenShift Update Service channel; continuing with cluster installation" >&2
    fi
    return 0
}

function get-release-info() {
    # Bound each registry, authentication, or network lookup while allowing the retry helper to handle timeouts.
    local -r release_info_timeout=2m
    timeout --foreground "${release_info_timeout}" oc adm release info "$@"
}

function get-release-info-version-without-jsonpath() {
    local release_image="${1}"
    local pull_secret="${2}"
    get-release-info "${release_image}" -a "${pull_secret}" | grep -oP '(?<=^  Version:  ).*$'
}

function get-release-info-architecture-without-jsonpath() {
    local release_image="${1}"
    local pull_secret="${2}"
    get-release-info "${release_image}" -a "${pull_secret}" | grep '^OS/Arch: ' | cut -d/ -f3
}

function set-cluster-version-spec-update-service() {
    local -r cvo_manifest="${dir}/manifests/cvo-overrides.yaml"
    local payload_version
    local jsonpath_flag

    if [[ ! -f "${cvo_manifest}" ]]; then
        echo "No CVO overrides file found, will not configure OpenShift Update Service"
        return
    fi

    if oc adm release info --help | grep -A 1 -- "--output=" | grep -q jsonpath; then
        jsonpath_flag=true
    else
        echo "this oc does not support jsonpath output"
        oc adm release info --help | grep -A 1 -- "-o, --output=" || true
        jsonpath_flag=false
    fi

    if [[ "${jsonpath_flag}" == "true" ]]; then
        if ! payload_version="$(retry-ipi-install-command "Release payload version lookup" get-release-info "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" -a "${CLUSTER_PROFILE_DIR}/pull-secret" -o "jsonpath={.metadata.version}")"; then
            clear-cluster-version-channel "${cvo_manifest}"
            return
        fi
    else
        if ! payload_version="$(retry-ipi-install-command "Release payload version lookup" get-release-info-version-without-jsonpath "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" "${CLUSTER_PROFILE_DIR}/pull-secret")"; then
            clear-cluster-version-channel "${cvo_manifest}"
            return
        fi
    fi
    if [[ -z "${payload_version}" ]]; then
        echo "WARNING: Release payload version lookup returned an empty result; falling back to no OpenShift Update Service channel" >&2
        clear-cluster-version-channel "${cvo_manifest}"
        return
    fi
    echo "Release payload version: ${payload_version}"

    # Using OSUS in upgrade jobs would be tricky (we would need to know the channel with both versions)
    # and the use case has little benefits (not many jobs that update between two released versions)
    # so we do not need to support it. We still need to channel clear to avoid tripping the
    # CannotRetrieveUpdates alert on one of the versions.
    # Not all steps that use this script expose OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE so we need to default it
    # If we are in a step that exposes it and it differs from OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE, we are likely
    # running an upgrade job.
    if [[ -n "${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE:-}" ]] &&
       [[ "$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE" != "${OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE:-}" ]]; then
        echo "This is likely an upgrade job (OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE differs from nonempty OPENSHIFT_UPGRADE_RELEASE_IMAGE_OVERRIDE)"
        clear-cluster-version-channel "${cvo_manifest}"
        return
    fi

    # Determine architecture that Cincinnati would use: check metadata for release.openshift.io/architecture key
    # and fall back to manifest-declared architecture
    local payload_arch
    if [[ "${jsonpath_flag}" == "true" ]]; then
        if ! payload_arch="$(retry-ipi-install-command "Release payload metadata architecture lookup" get-release-info "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" -a "${CLUSTER_PROFILE_DIR}/pull-secret" -o "jsonpath={.metadata.metadata.release\.openshift\.io/architecture}")"; then
            clear-cluster-version-channel "${cvo_manifest}"
            return
        fi
        if [[ -z "${payload_arch}" ]]; then
            echo 'Payload architecture not found in .metadata.metadata["release.openshift.io/architecture"], using .config.architecture'
            if ! payload_arch="$(retry-ipi-install-command "Release payload config architecture lookup" get-release-info "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" -a "${CLUSTER_PROFILE_DIR}/pull-secret" -o "jsonpath={.config.architecture}")"; then
                clear-cluster-version-channel "${cvo_manifest}"
                return
            fi
        fi
    else
        if ! payload_arch="$(retry-ipi-install-command "Release payload architecture lookup" get-release-info-architecture-without-jsonpath "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" "${CLUSTER_PROFILE_DIR}/pull-secret")"; then
            clear-cluster-version-channel "${cvo_manifest}"
            return
        fi
    fi
    local payload_arch_param
    if [[ -n "${payload_arch}" ]]; then
        echo "Release payload architecture: ${payload_arch}"
        payload_arch_param="&arch=${payload_arch}"
    else
        echo "Unable to determine payload architecture"
        payload_arch_param=""
    fi


    local channel
    if ! channel="$(grep -E --only-matching '(stable|eus|fast|candidate)-4.[0-9]+' "${cvo_manifest}")"; then
        echo "No known OCP channel found in CVO manifest, clearing the channel"
        clear-cluster-version-channel "${cvo_manifest}"
        return
    fi

    # The candidate channel is most likely to contain the versions we are interested in, so transfer the current channel
    # into a candidate one.
    echo "Original channel from CVO manifest: ${channel}"
    local candidate_channel
    candidate_channel="$(echo "${channel}" | sed -E 's/(stable|eus|fast)/candidate/')"
    echo "Matching candidate channel: ${candidate_channel}"

    # If the version is known to OSUS, it is safe for the CI cluster to query it, so we will query the integration OSUS
    # instance maintained by OTA team. Otherwise, the cluster would trip the CannotRetrieveUpdates alert, so we need
    # to clear the channel to make the cluster *not* query any OSUS instance.
    local graph
    local -r osus_url="https://api.integration.openshift.com/api/upgrades_info/graph"
    local query
    query="${osus_url}?channel=${candidate_channel}${payload_arch_param}"
    echo "Querying $query for version ${payload_version}"
    if ! graph="$(retry-ipi-install-command "OpenShift Update Service query" curl --fail --silent --show-error --connect-timeout 10 --max-time 30 "${query}")"; then
        clear-cluster-version-channel "${cvo_manifest}"
        return
    fi
    if grep --quiet '"version":"'"${payload_version}"'"' <<< "${graph}"; then
        echo "Version ${payload_version} is available in ${candidate_channel}, cluster can query OpenShift Update Service (OSUS/Cincinnati)"
        echo "Setting channel to ${candidate_channel} and upstream to ${osus_url} "
        if ! sed -i "s|^  channel: .*|  channel: ${candidate_channel}|" "${cvo_manifest}" ||
           ! echo "  upstream: ${osus_url}" >> "${cvo_manifest}"; then
            echo "WARNING: Failed to configure OpenShift Update Service; falling back to no channel" >&2
            clear-cluster-version-channel "${cvo_manifest}"
        fi
    else
        echo "Version ${payload_version} is not available in ${candidate_channel}"
        clear-cluster-version-channel "${cvo_manifest}"
    fi
}

function populate_artifact_dir() {
  set +e
  echo "Copying log bundle..."

  current_time=$(date +%s)
  cp "${dir}"/log-bundle-*.tar.gz "${ARTIFACT_DIR}/" 2>/dev/null
  mkdir -p "${ARTIFACT_DIR}/expanded-log-bundle"
  tar -xzf "${dir}"/log-bundle-*.tar.gz -C "${ARTIFACT_DIR}/expanded-log-bundle/" 2>/dev/null
  echo "Removing REDACTED info from log..."
  sed '
    s/password: .*/password: REDACTED/;
    s/X-Auth-Token.*/X-Auth-Token REDACTED/;
    s/UserData:.*,/UserData: REDACTED,/;
    ' "${dir}/.openshift_install.log" > "${ARTIFACT_DIR}/.openshift_install-${current_time}.log"

  # terraform may not exist now
  if [ -f "${dir}/terraform.txt" ]; then
    sed -i '
      s/password: .*/password: REDACTED/;
      s/X-Auth-Token.*/X-Auth-Token REDACTED/;
      s/UserData:.*,/UserData: REDACTED,/;
      ' "${dir}/terraform.txt"
    tar -czvf "${ARTIFACT_DIR}/terraform-${current_time}.tar.gz" --remove-files "${dir}/terraform.txt"
  fi
  case "${CLUSTER_TYPE}" in
    alibabacloud)
      awk -F'id=' '/alicloud_instance.*Creation complete/ && /master/{ print $2 }' "${dir}/.openshift_install.log" | tr -d ']"' > "${SHARED_DIR}/alibaba-instance-ids.txt";;
  *) >&2 echo "Unsupported cluster type '${CLUSTER_TYPE}' to collect machine IDs"
  esac

  # Copy CAPI-generated artifacts if they exist
  if [ -d "${dir}/.clusterapi_output" ]; then
    echo "Copying Cluster API generated manifests..."
    mkdir -p "${ARTIFACT_DIR}/clusterapi_output-${current_time}"
    cp -rpv "${dir}/.clusterapi_output/"{,**/}*.{log,yaml} "${ARTIFACT_DIR}/clusterapi_output-${current_time}" 2>/dev/null
  fi

  # Capture infrastructure issue log to help gather the datailed failure message in junit files
  if [[ "$ret" == "4" ]] || [[ "$ret" == "5" ]]; then
    grep -Er "Throttling: Rate exceeded|\
rateLimitExceeded|\
The maximum number of [A-Za-z ]* has been reached|\
The number of .* is larger than the maximum allowed size|\
Quota .* exceeded|\
Cannot create more than .* for this subscription|\
The request is being throttled as the limit has been reached|\
SkuNotAvailable|\
Exceeded limit .* for zone|\
ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS|\
Operation could not be completed as it results in exceeding approved .* quota|\
A quota has been reached for project|\
LimitExceeded.*exceed quota" ${ARTIFACT_DIR} > "${SHARED_DIR}/install_infrastructure_failure.log" || true
  fi
}


function capi_envtest_monitor() {
  set +e
  local dir=${1}
  echo "waiting for ${dir}/auth/envtest.kubeconfig to exist"
  while [ ! -s  "${dir}/auth/envtest.kubeconfig" ]
  do
    if [ -f "${dir}/terraform.txt" ]; then
      echo "installation is terraform-based not capi, exit capi envtest monitor"
      return 0
    fi
    sleep 5
  done
  echo 'envtest kubeconfig received!'

  echo 'waiting for envtest api to be available'
  until env KUBECONFIG="${dir}/auth/envtest.kubeconfig" oc get --raw / >/dev/null 2>&1; do
    sleep 5
  done
  echo 'envtest api available'

  mkdir -p "${ARTIFACT_DIR}/envtest"

  while true
  do
    apiresources=$(KUBECONFIG="${dir}/auth/envtest.kubeconfig" oc api-resources --verbs=list -o name | grep -v 'secrets\|customresourcedefinitions')

    for api in ${apiresources}; do
      filename=$(echo "$api" | awk -F. '{print $1}')
      KUBECONFIG="${dir}/auth/envtest.kubeconfig" oc get "${api}" -A -o yaml > "${ARTIFACT_DIR}/envtest/${filename}.yaml"
    done

    sleep 60

    # Is the envtest api still avaible?
    KUBECONFIG="${dir}/auth/envtest.kubeconfig" oc get --raw / >/dev/null 2>&1
    ret=$?
    if [ $ret -ne 0 ]; then
      break
    fi
  done
  set -e
}

# copy_kubeconfig_minimal runs in the background to monitor kubeconfig file
# As soon as kubeconfig file is available, it copes it to shared dir as kubeconfig-minimal
# Installer might still amend the file. But this is a minimally working kubeconfig and is
# useful for components like observers. In the end, the complete kubeconfig will be copies
# as before.
function copy_kubeconfig_minimal() {
  local dir=${1} temp_dir
  echo "waiting for ${dir}/auth/kubeconfig to exist"
  while [ ! -s  "${dir}/auth/kubeconfig" ]
  do
    sleep 5
  done
  echo 'kubeconfig received!'

  echo 'waiting for api to be available'
  until env KUBECONFIG="${dir}/auth/kubeconfig" oc get --raw / >/dev/null 2>&1; do
    sleep 5
  done
  echo 'api available'

  echo 'waiting for bootstrap to complete'
  # create a temporary install working dir to avoid installer log combination
  temp_dir=$(mktemp -d)
  cp -rf "${dir}"/* "${temp_dir}/"
  ${INSTALLER_BINARY} --dir="${temp_dir}" wait-for bootstrap-complete &
  wait "$!"
  ret=$?
  if [ $ret -eq 0 ]; then
    echo "Copying kubeconfig to shared dir as kubeconfig-minimal"
    cp "${dir}/auth/kubeconfig" "${SHARED_DIR}/kubeconfig-minimal"
  fi
}

# This ref cannot source a sibling ref's commands: keep the watcher in this command file.
function openstack_job_lookup_register() {
  local metadata="$1/metadata.json" attempted_file="$2" max_attempts="$3"
  local cluster_id job_type username password url body status attempt
  if [[ ! -f "$metadata" ]] ||
     ! cluster_id="$(jq -ser 'if length == 1 and (.[0] | type) == "object" then .[0].infraID | select(type == "string" and length > 0) else empty end' "$metadata" 2>/dev/null)"; then
    return 0
  fi
  job_type="$(jq -er '.type | select(type == "string")' <<< "${JOB_SPEC:-}" 2>/dev/null)" || {
    echo 'OpenStack job lookup: invalid JOB_SPEC' >&2
    return 0
  }
  case "$job_type" in periodic|presubmit|postsubmit|batch) ;; *)
    echo 'OpenStack job lookup: unsupported job type' >&2; return 0;; esac
  username="$(<"${CLUSTER_PROFILE_DIR}/prow-job-lookup-username")"
  password="$(<"${CLUSTER_PROFILE_DIR}/prow-job-lookup-password")"
  url="$(<"${CLUSTER_PROFILE_DIR}/prow-job-lookup-url")"
  if [[ -z "$username" || -z "$password" || -z "$url" || "$username" == *:* ||
        "$username" =~ [[:cntrl:]] || "$password" =~ [[:cntrl:]] ]]; then
    echo 'OpenStack job lookup: invalid credentials' >&2
    return 0
  fi
  body="$(jq -n --arg cluster "$cluster_id" --arg prow "${PROW_JOB_ID:-}" \
    --arg name "${JOB_NAME:-}" --arg build "${BUILD_ID:-}" --arg kind "$job_type" \
    '{openshift_cluster_id:$cluster,prow_job_id:$prow,job_name:$name,build_id:$build,job_type:$kind}')" || return 0
  printf 1 > "$attempted_file"
  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    # Curl's stderr and response body may contain credentials, URL, or payload.
    status="$(curl --silent --proto '=https' --basic --user "$username:$password" \
      --connect-timeout 5 --max-time 15 --output /dev/null --write-out '%{http_code}' \
      --header 'Content-Type: application/json' --data-binary "$body" "$url" 2>/dev/null)" || status=000
    [[ "$status" =~ ^[0-9]{3}$ ]] || status=000
    if [[ "$status" =~ ^2[0-9][0-9]$ ]]; then
      echo "OpenStack job lookup: registered (HTTP $status, attempt $attempt)"
      return 0
    fi
    if [[ "$status" != 000 && "$status" != 429 && ! "$status" =~ ^5[0-9][0-9]$ ]]; then
      echo "OpenStack job lookup: registration rejected (HTTP $status, attempt $attempt)" >&2
      return 0
    fi
    echo "OpenStack job lookup: transient failure (HTTP $status, attempt $attempt/$max_attempts)" >&2
    if (( attempt < max_attempts )); then sleep "$attempt"; fi
  done
  echo "OpenStack job lookup: registration failed after $max_attempts attempts" >&2
}

function openstack_job_lookup_watch() {
  local metadata="$1/metadata.json" cluster_id
  trap 'exit 0' TERM
  while true; do
    if [[ -f "$metadata" ]] && cluster_id="$(jq -ser 'if length == 1 and (.[0] | type) == "object" then .[0].infraID | select(type == "string" and length > 0) else empty end' "$metadata" 2>/dev/null)"; then
      break
    fi
    sleep 2
  done
  openstack_job_lookup_register "$1" "$2" 4
}

function start_openstack_job_lookup() {
  [[ -s "${CLUSTER_PROFILE_DIR}/prow-job-lookup-username" &&
     -s "${CLUSTER_PROFILE_DIR}/prow-job-lookup-password" &&
     -s "${CLUSTER_PROFILE_DIR}/prow-job-lookup-url" ]] || return 0
  openstack_job_lookup_dir="$1"
  openstack_job_lookup_attempted="$(mktemp)" || return 0
  openstack_job_lookup_watch "$1" "$openstack_job_lookup_attempted" &
  openstack_job_lookup_pid=$!
}

function stop_openstack_job_lookup() {
  if [[ -n "${openstack_job_lookup_pid:-}" ]]; then
    kill "$openstack_job_lookup_pid" 2>/dev/null || true
    wait "$openstack_job_lookup_pid" 2>/dev/null || true
    unset openstack_job_lookup_pid
    # If the watcher was still asleep, check once before the installer exits.
    # One 15s request fits the 20s EXIT cleanup budget; never repeat a request
    # that the watcher has already started, even if its result was a failure.
    if [[ ! -s "$openstack_job_lookup_attempted" ]]; then
      openstack_job_lookup_register "$openstack_job_lookup_dir" "$openstack_job_lookup_attempted" 1 || true
    fi
    rm -f "$openstack_job_lookup_attempted"
    unset openstack_job_lookup_attempted openstack_job_lookup_dir
  fi
}

function write_install_status() {
  #Save exit code for must-gather to generate junit
  echo "$ret" >> "${SHARED_DIR}/install-status.txt"
}

function prepare_next_steps() {
  stop_openstack_job_lookup
  printf 'Releasing install leases (if any)\n'
  lease__release --handle="$create_cluster_install_lease_handle" || true
  lease__release --handle="$destroy_cluster_install_lease_handle" || true
  write_install_status
  set +e
  echo "Tear down the backgroup process of copying kube config"
  if [[ -v copy_kubeconfig_pid ]]; then
    if ps -p $copy_kubeconfig_pid &> /dev/null; then
        echo "Kill the backgroup process - $copy_kubeconfig_pid"
        kill $copy_kubeconfig_pid
    else
        echo "The process - $copy_kubeconfig_pid is not existing any more"
    fi
  fi
  if [[ -v spot_fallback_pid ]] && ps -p $spot_fallback_pid &> /dev/null; then
    echo "Kill the spot instances fallback monitor - $spot_fallback_pid"
    kill $spot_fallback_pid
  fi

  echo "Setup phase finished, prepare env for next steps"
  populate_artifact_dir

  echo "Copying required artifacts to shared dir"
  #Copy the auth artifacts to shared dir for the next steps
  cp \
      -t "${SHARED_DIR}" \
      "${dir}/auth/kubeconfig" \
      "${dir}/auth/kubeadmin-password" \
      "${dir}/metadata.json"
  if [[ "${CLUSTER_TYPE}" == "vsphere" ]] && [[ -f ${SHARED_DIR}/template.yaml.patch ]]; then
      grep -A 10 'Creating infrastructure resources...' "${dir}/.openshift_install.log" > "${SHARED_DIR}/.openshift_install.log"
  fi
  if [[ "${CLUSTER_TYPE}" == "nutanix" ]] && [[ -f ${SHARED_DIR}/install-config-patch-preloadedOSImageName.yaml ]]; then
      grep -A 10 'Creating infrastructure resources...' "${dir}/.openshift_install.log" > "${SHARED_DIR}/nutanix-preload-image-openshift_install.log"
  fi
  # capture install duration for post e2e-analysis
  awk '/Time elapsed per stage:/,/Time elapsed:/' "${dir}/.openshift_install.log" > "${SHARED_DIR}/install-duration.log"

  # For private cluster, the bootstrap address is private, installer cann't gather log-bundle directly even if proxy is set
  # the workaround is gather log-bundle from bastion host
  # copying install folder to bastion host for gathering logs
  publish=$(grep "publish:" ${SHARED_DIR}/install-config.yaml | awk '{print $2}')
  if [[ "${publish}" == "Internal" ]] && [[ ! $(grep "Bootstrap status: complete" "${dir}/.openshift_install.log") ]]; then
    echo "Copying install dir to bastion host."
    echo > "${SHARED_DIR}/REQUIRE_INSTALL_DIR_TO_BASTION"
    if [[ -s "${SHARED_DIR}/bastion_ssh_user" ]] && [[ -s "${SHARED_DIR}/bastion_public_address" ]]; then
      bastion_ssh_user=$(head -n 1 "${SHARED_DIR}/bastion_ssh_user")
      bastion_public_address=$(head -n 1 "${SHARED_DIR}/bastion_public_address")
      if [[ -n "${bastion_ssh_user}" ]] && [[ -n "${bastion_public_address}" ]]; then

        # Ensure our UID, which is randomly generated, is in /etc/passwd. This is required
        # to be able to SSH.
        if ! whoami &> /dev/null; then
          if [[ -w /etc/passwd ]]; then
            echo "${USER_NAME:-default}:x:$(id -u):0:${USER_NAME:-default} user:${HOME}:/sbin/nologin" >> /etc/passwd
          else
            echo "/etc/passwd is not writeable, and user matching this uid is not found."
            exit 1
          fi
        fi

        # this required rsync daemon is running on ${bastion_public_address} and /tmp dir is configured
        cmd="rsync -rtv ${dir}/ ${bastion_public_address}::tmp/installer/"
        echo "Running Command: ${cmd}"
        eval "${cmd}"
        echo > "${SHARED_DIR}/COPIED_INSTALL_DIR_TO_BASTION"
      else
        echo "ERROR: Can not get bastion user/host, skip to copy install dir."
      fi
    else
      echo "ERROR: File bastion_ssh_user or bastion_public_address is empty or not exist, skip to copy install dir."
    fi
  fi

  # TODO: remove once BZ#1926093 is done and backported
  if [[ "${CLUSTER_TYPE}" == "ovirt" ]]; then
    cp -t "${SHARED_DIR}" "${dir}"/terraform.*
  fi
}

# download_fcct downloads the fcct binary from ${1} to ${2}. It is meant to be
# wrapped by retry-ipi-install-command: every attempt starts from an empty
# destination so a partial or failed earlier attempt is never kept. errexit is
# suppressed inside that helper, so keep the explicit && chain.
function download_fcct() {
  local url="${1}"
  local output="${2}"

  rm -f "${output}" &&
    curl --fail --location --silent --show-error --connect-timeout 10 --max-time 60 -o "${output}" "${url}" &&
    [[ -s "${output}" ]]
}

function inject_promtail_service() {
  export OPENSHIFT_INSTALL_INVOKER="openshift-internal-ci/${JOB_NAME}/${BUILD_ID}"
  export PROMTAIL_IMAGE="quay.io/openshift-logging/promtail"
  export PROMTAIL_VERSION="v3.4.3"
  export LOKI_ENDPOINT=https://logging-loki-openshift-operators-redhat.apps.cr.j7t7.p1.openshiftapps.com/api/logs/v1/openshift-trt/loki/api/v1

  config_dir=/tmp/promtail
  mkdir "${config_dir}"
  cat >> "${config_dir}/promtail-prod-creds" << EOF
AUDIENCE=$(cat /var/run/loki-secret/audience)
CLIENT_ID=$(cat /var/run/loki-secret/client-id)
CLIENT_SECRET=$(cat /var/run/loki-secret/client-secret)
EOF
  cat >> "${config_dir}/promtail_config.yml" << EOF
clients:
  - backoff_config:
      max_period: 5m
      max_retries: 20
      min_period: 1s
    batchsize: 102400
    batchwait: 10s
    bearer_token_file: /tmp/shared/prod_bearer_token
    timeout: 10s
    url: ${LOKI_ENDPOINT}/push
positions:
  filename: "/run/promtail/positions.yaml"
scrape_configs:
- job_name: kubernetes-pods-static
  pipeline_stages:
  - cri: {}
  - static_labels:
      type: static-pod
  - match:
      selector: '{type="static-pod"}'
      stages:
      - regex:
          source: filename
          expression: "/var/log/pods/(?P<namespace>\\\S+?)_(?P<pod>\\\S+)_(?P<uid>\\\S+)/(?P<container>\\\S+)/.*"
  - labels:
      namespace:
      pod:
      container:
  - labeldrop:
    - filename
  - pack:
      labels:
      - namespace
      - pod
      - host
  - labelallow:
      - invoker
      - type
  static_configs:
  - labels:
      type: static-pod
      __path__: /var/log/pods/**/*.log
- job_name: journal
  journal:
    path: /var/log/journal
    labels:
      job: systemd-journal
  pipeline_stages:
  - labeldrop:
    - filename
    - stream
  - pack:
      labels:
      - boot_id
      - systemd_unit
      - host
  - labelallow:
      - invoker
      - systemd_unit
  - static_labels:
      type: systemd-journal
  relabel_configs:
  - action: labelmap
    regex: __journal__(.+)
server:
  http_listen_port: 3101
target_config:
  sync_period: 10s
EOF

  cat >> "${config_dir}/fcct.yml" << EOF
variant: fcos
version: 1.1.0
ignition:
  config:
    merge:
      - local: bootstrap_initial.ign
storage:
  files:
    - path: /etc/promtail/promtail-prod-creds
      contents:
        local: promtail-prod-creds
      mode: 0644
    - path: /etc/promtail/config.yaml
      contents:
        local: promtail_config.yml
      mode: 0644
systemd:
  units:
    - name: promtail.service
      enabled: true
      contents: |
        [Unit]
        Description=promtail
        Wants=network-online.target prod-bearer-token.service
        After=network-online.target prod-bearer-token.service

        [Service]
        ExecStartPre=/bin/mkdir -p /run/promtail /var/log/pods
        ExecStartPre=/usr/bin/podman create --rm --name=promtail -v /var/log/journal/:/var/log/journal/:z -v /var/log/pods/:/var/log/pods/:z -v /etc/machine-id:/etc/machine-id -v /run/promtail:/run/promtail:z -v /etc/promtail:/etc/promtail:z -v /tmp/shared:/tmp/shared:z ${PROMTAIL_IMAGE}:${PROMTAIL_VERSION} -config.file=/etc/promtail/config.yaml -client.external-labels=invoker='${OPENSHIFT_INSTALL_INVOKER},host=%H'
        ExecStart=/usr/bin/podman start -a promtail
        ExecStop=-/usr/bin/podman stop -t 10 promtail
        Restart=always
        RestartSec=60

        [Install]
        WantedBy=multi-user.target
    - name: prod-bearer-token.service
      enabled: true
      contents: |
        [Unit]
        Description=prod-bearer-token
        Wants=network-online.target
        After=network-online.target

        [Service]
        EnvironmentFile=/etc/promtail/promtail-prod-creds
        ExecStartPre=/bin/mkdir /tmp/shared
        ExecStartPre=/bin/chmod 777 /tmp/shared
        ExecStartPre=/usr/bin/podman create --rm --name=prod-bearer-token -v /tmp/shared:/tmp/shared:z quay.io/observatorium/token-refresher --oidc.audience=\${AUDIENCE} --oidc.client-id=\${CLIENT_ID} --oidc.client-secret=\${CLIENT_SECRET} --oidc.issuer-url=https://sso.redhat.com/auth/realms/redhat-external --margin=10m --file=/tmp/shared/prod_bearer_token
        ExecStart=/usr/bin/podman start -a prod-bearer-token
        ExecStop=-/usr/bin/podman stop -t 10 prod-bearer-token
        Restart=always
        RestartSec=60

        [Install]
        WantedBy=multi-user.target
EOF

  cp "${dir}/bootstrap.ign" "${config_dir}/bootstrap_initial.ign"
  # We're using ancient fcct as glibc in installer container is 1.28
  local fcct_url
  fcct_url="https://github.com/coreos/butane/releases/download/v0.7.0/fcct-$(uname -m)-unknown-linux-gnu"
  local -r fcct_download=/tmp/fcct.download
  # Never run, or leave behind, a stale, partial, or error-page download.
  rm -f /tmp/fcct "${fcct_download}"
  if ! retry-ipi-install-command "fcct v0.7.0 download" download_fcct "${fcct_url}" "${fcct_download}"; then
    rm -f "${fcct_download}" || true
    echo "ERROR: failed to download fcct from ${fcct_url}; cannot inject promtail into bootstrap.ign" >&2
    exit 1
  fi
  if ! chmod ug+x "${fcct_download}" || ! mv "${fcct_download}" /tmp/fcct; then
    rm -f "${fcct_download}" /tmp/fcct || true
    echo "ERROR: failed to install the downloaded fcct binary" >&2
    exit 1
  fi
  /tmp/fcct --pretty --strict -d "${config_dir}" "${config_dir}/fcct.yml" > "${dir}/bootstrap.ign"
}

function inject_multinic_secondary_nic_bootstrap() {
  # vSphere assigns predictable PCI slots (192, 224, ...) to successive
  # vmxnet3 NICs, and MULTI_NIC_IPI always attaches exactly two networks
  # (see ipi-conf-vsphere-check-vcm-commands.sh), so the secondary interface
  # on the bootstrap host is always ens224. It receives a DHCP lease just
  # like the primary (ens192); without pinning it here, that lease can
  # install a competing default route / extra DNS servers on the bootstrap
  # host, causing ambiguous address selection and hostname churn.
  # Control-plane/worker nodes get the equivalent fix via a MachineConfig
  # from ipi-conf-vsphere-multi-nic-secondary-network, which does not reach
  # the ephemeral bootstrap host, hence this separate bootstrap.ign patch.
  local secondary_nic="ens224"
  local config_dir=/tmp/multinic-bootstrap
  mkdir -p "${config_dir}"

  local nm_config
  nm_config=$(cat <<EOF | base64 -w0
[connection]
id=${secondary_nic}-secondary-no-default
type=ethernet
interface-name=${secondary_nic}
autoconnect=true
autoconnect-priority=-999

[ipv4]
method=auto
never-default=true
ignore-auto-dns=true
route-metric=1024

[ipv6]
method=auto
never-default=true
ignore-auto-dns=true
route-metric=1024
EOF
)

  cat >> "${config_dir}/fcct.yml" << EOF
variant: fcos
version: 1.1.0
ignition:
  config:
    merge:
      - local: bootstrap_initial.ign
storage:
  files:
    - path: /etc/NetworkManager/system-connections/${secondary_nic}-secondary.nmconnection
      mode: 0600
      overwrite: true
      contents:
        source: data:text/plain;charset=utf-8;base64,${nm_config}
EOF

  cp "${dir}/bootstrap.ign" "${config_dir}/bootstrap_initial.ign"
  # Fetch butane from the internal mirror, like the other vsphere
  # step-registry scripts do, instead of github.com directly.
  local butane_filename="butane"
  if [[ "$(uname -m)" == "x86_64" ]]; then
    butane_filename="butane-amd64"
  else
    butane_filename="butane-$(uname -m)"
  fi
  # SSL_CERT_FILE is set to the vCenter-only CA bundle earlier in this
  # script (for talking to vCenter's API), which breaks TLS verification
  # of this public mirror's normal certificate. Use the system trust
  # store for this call instead.
  if ! retry-ipi-install-command "fcct download" env -u SSL_CERT_FILE curl --fail --location --silent --show-error --connect-timeout 10 --max-time 60 \
    "https://openshift-mirror-list.ci-systems.workers.dev/pub/openshift-v4/clients/butane/latest/${butane_filename}" -o /tmp/fcct; then
    echo "ERROR: failed to download butane/fcct for the multinic bootstrap patch" >&2
    exit 1
  fi
  chmod ug+x /tmp/fcct
  /tmp/fcct --pretty --strict -d "${config_dir}" "${config_dir}/fcct.yml" > "${dir}/bootstrap.ign"
}

function is_yq_usable() {
  if [[ ! -x /tmp/yq ]]; then
    return 1
  fi

  /tmp/yq --version 2>/dev/null | grep -Eq '^yq version 3\.'
}

function get_yq() {
  local yq_download=/tmp/yq.download

  if is_yq_usable; then
    return 0
  fi

  if [[ -e /tmp/yq || -L /tmp/yq ]]; then
    echo "WARNING: Removing an unusable cached yq binary" >&2
    if ! rm -f /tmp/yq; then
      echo "WARNING: Failed to remove the unusable cached yq binary" >&2
      return 1
    fi
  fi

  if ! rm -f "${yq_download}"; then
    echo "WARNING: Failed to remove stale yq download ${yq_download}" >&2
    return 1
  fi
  # SSL_CERT_FILE may be set to a platform-specific, narrowed CA bundle
  # earlier in this script (vsphere sets it to a vCenter-only bundle), which
  # breaks TLS verification of this public download. Use the system trust
  # store for this call instead, same as the butane download above.
  if ! retry-ipi-install-command "yq download" env -u SSL_CERT_FILE curl --fail --location --silent --show-error --connect-timeout 10 --max-time 60 \
    "https://github.com/mikefarah/yq/releases/download/3.3.0/yq_linux_$(get_arch)" -o "${yq_download}"; then
    rm -f "${yq_download}" || echo "WARNING: Failed to clean up ${yq_download}" >&2
    return 1
  fi
  if ! chmod +x "${yq_download}" || ! mv "${yq_download}" /tmp/yq; then
    echo "WARNING: Failed to finalize the yq download" >&2
    rm -f "${yq_download}" || echo "WARNING: Failed to clean up ${yq_download}" >&2
    return 1
  fi
  if ! is_yq_usable; then
    echo "WARNING: Downloaded yq binary failed its version check" >&2
    rm -f /tmp/yq "${yq_download}" || echo "WARNING: Failed to clean up the unusable yq download" >&2
    return 1
  fi

  return 0
}

# legacyize_vsphere_cloud_provider_config computes the legacy-INI form of
# openshift-config/cloud-provider-config, using the exact server/datacenter/
# datastore/folder values the installer itself resolved for this install's
# sole failure domain, and stages it outside the manifests/ directory for
# inject_vsphere_legacy_cloud_provider_config to apply later. It must run
# before strip_vsphere_failure_domains deletes that failure domain data from
# the Infrastructure manifest, since that data is the only source for these
# values once it's gone.
#
# This exists because no installer version in active use renders
# cloud-provider-config as INI anymore -- a fresh install always emits YAML
# there, regardless of install-config schema -- so STRIP_VSPHERE_FAILURE_DOMAINS
# alone produces a config-format/Infra-CR combination (new-format config +
# legacy-shaped Infra) that cannot occur on a real cluster, and leaves
# vmware-vsphere-csi-driver-operator with no source of datastore/topology
# data at all: a storage ClusterOperator that never leaves Degraded, which
# keeps the install itself from ever completing (SPLAT-3028). Real
# UPI/pre-4.13 clusters have always carried this data in the INI [Workspace]
# section instead; a real 4.12-origin cluster upgraded through day-2
# multi-vCenter GA confirms cloud-provider-config stays INI, untouched since
# original install, and that storage stays Available in that exact state.
#
# The result is staged rather than written straight into
# manifests/cloud-provider-config.yaml because cluster-config-operator's
# bootstrap-time render (invoked from bootkube.sh's "config-bootstrap" stage)
# has no vSphere-specific transformer and just copies that ConfigMap
# byte-for-byte into ControllerConfig.Spec.CloudProviderConfig, and from
# there into /etc/kubernetes/cloud.conf on every node. The in-cluster
# machine-config-controller regenerates that same field moments later from
# cluster-cloud-controller-manager-operator's CCCMO-normalized (YAML) copy of
# the same ConfigMap, so if the file were already legacy INI at render time,
# the two renders would disagree byte-for-byte and trip MCD's one-time
# "bootstrap generated MC vs in-cluster generated MC" mismatch check,
# permanently degrading the machine-config ClusterOperator. See
# inject_vsphere_legacy_cloud_provider_config, which applies this staged
# content only after that render has already consumed the installer's native
# (modern) YAML.
function legacyize_vsphere_cloud_provider_config() {
  local dir=${1}

  if ! get_yq; then
    echo "ERROR: yq is unavailable; cannot rewrite cloud-provider-config as legacy INI" >&2
    exit 1
  fi

  local infra_manifest="${dir}/manifests/cluster-infrastructure-02-config.yml"
  local ccm_manifest="${dir}/manifests/cloud-provider-config.yaml"
  local staged_ccm_manifest="${dir}/vsphere-legacy-cloud-provider-config.yaml"

  # infraID comes from the Infrastructure manifest's own
  # status.infrastructureName rather than metadata.json: metadata.json is not
  # written to disk until `create ignition-configs`/`create cluster` runs, so
  # reading it here (right after `create manifests`) would either read a
  # stale file or, under `set -o errexit`, silently kill the whole script
  # when it doesn't exist yet.
  local server datacenter datastore_path datastore folder resource_pool port infra_id
  server=$(/tmp/yq r "${infra_manifest}" "spec.platformSpec.vsphere.vcenters[0].server")
  datacenter=$(/tmp/yq r "${infra_manifest}" "spec.platformSpec.vsphere.failureDomains[0].topology.datacenter")
  datastore_path=$(/tmp/yq r "${infra_manifest}" "spec.platformSpec.vsphere.failureDomains[0].topology.datastore")
  folder=$(/tmp/yq r "${infra_manifest}" "spec.platformSpec.vsphere.failureDomains[0].topology.folder")
  resource_pool=$(/tmp/yq r "${infra_manifest}" "spec.platformSpec.vsphere.failureDomains[0].topology.resourcePool")
  port=$(/tmp/yq r "${infra_manifest}" "spec.platformSpec.vsphere.vcenters[0].port")
  infra_id=$(/tmp/yq r "${infra_manifest}" "status.infrastructureName")
  for v in server datacenter datastore_path folder resource_pool port infra_id; do
    [[ "${!v}" == "null" ]] && eval "${v}=\"\""
  done
  # The legacy in-tree vSphere provider takes a datastore name, or
  # "<datastore-cluster>/<datastore>" when the datastore lives in a datastore
  # cluster, relative to the datacenter's datastore folder -- not a full
  # inventory path. Strip only the "/<datacenter>/datastore/" prefix so a
  # nested datastore keeps its cluster segment; a bare name or an
  # already-relative value passes through unchanged. Taking the basename
  # instead would silently drop that segment and point the provider at the
  # wrong datastore.
  datastore="${datastore_path#*/datastore/}"
  [[ "${port}" == "0" ]] && port=""

  if [[ -z "${server}" || -z "${datacenter}" || -z "${datastore}" ]]; then
    echo "ERROR: could not read vCenter server/datacenter/datastore from ${infra_manifest}; cannot build a legacy cloud-provider-config" >&2
    exit 1
  fi

  if [[ -z "${folder}" ]]; then
    if [[ -n "${infra_id}" ]]; then
      folder="/${datacenter}/vm/${infra_id}"
    else
      echo "WARNING: no topology.folder resolved and no status.infrastructureName available; omitting 'folder' from the legacy [Workspace] section" >&2
    fi
  fi

  local cm_name cm_namespace
  cm_name=$(/tmp/yq r "${ccm_manifest}" "metadata.name")
  cm_namespace=$(/tmp/yq r "${ccm_manifest}" "metadata.namespace")

  local port_line="" folder_line="" resource_pool_line=""
  [[ -n "${port}" ]] && port_line="    port = \"${port}\""$'\n'
  [[ -n "${folder}" ]] && folder_line="    folder = \"${folder}\""
  [[ -n "${resource_pool}" ]] && resource_pool_line="    resourcepool-path = \"${resource_pool}\""

  echo "$(date -u --rfc-3339=seconds) - staging legacy-INI cloud-provider-config for later injection (SPLAT-3028)"
  # Mirrors openshift-installer's own CloudProviderConfigIni() in
  # pkg/asset/manifests/vsphere/cloudproviderconfig.go -- dead code there
  # (no caller in the installer outside its own tests, since no installer
  # version in active use ever selects this format for a fresh install) but
  # still the product's canonical legacy-INI shape, including its
  # infraID-based default folder, so what this job manufactures matches as
  # closely as possible what a real pre-4.13/UPI install would have produced.
  #
  # Written to staged_ccm_manifest, not ccm_manifest: see the function
  # comment above for why this must not land in manifests/ until after
  # inject_vsphere_legacy_cloud_provider_config's bootstrap-time swap.
  cat > "${staged_ccm_manifest}" <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${cm_name}
  namespace: ${cm_namespace}
data:
  config: |
    [Global]
    secret-name = "vsphere-creds"
    secret-namespace = "kube-system"
    insecure-flag = "1"

    [VirtualCenter "${server}"]
${port_line}    datacenters = "${datacenter}"

    [Workspace]
    server = "${server}"
    datacenter = "${datacenter}"
    default-datastore = "${datastore}"
${folder_line}
${resource_pool_line}
EOF
}

# inject_vsphere_legacy_cloud_provider_config merges a systemd unit into
# bootstrap.ign that overwrites the bootstrap host's
# /opt/openshift/manifests/cloud-provider-config.yaml with the legacy-INI
# content legacyize_vsphere_cloud_provider_config staged earlier. That file is
# what bootkube's "config-bootstrap" stage (cluster-config-operator's
# bootstrap-time render) turns into ControllerConfig.Spec.CloudProviderConfig,
# and what bootkube's later "cb-bootstrap" stage applies to the API server as
# the live openshift-config/cloud-provider-config.
#
# Two independent renders consume that ConfigMap and they must agree
# byte-for-byte, or MCD's one-time "bootstrap generated MC vs in-cluster
# generated MC" check degrades the master pool permanently:
#
#   bootstrap:  config-bootstrap reads manifests/cloud-provider-config.yaml
#   in-cluster: MCO's syncCloudConfig() reads
#               openshift-config-managed/kube-cloud-config, key cloud.conf
#
# Which format the in-cluster render produces is decided by whoever writes that
# managed copy, and that flips on the VSphereMultiVCenterDay2 feature gate:
#
#   gate disabled (4.19/4.20/4.21 defaults): cluster-config-operator owns it
#     and copies openshift-config/<Infrastructure.spec.cloudConfig.name>
#     VERBATIM. The in-cluster format therefore equals the live ConfigMap's
#     format, so the manifest must be INI at render time too and the swap has to
#     precede bootkube.service -- VSPHERE_LEGACY_CLOUD_CONFIG_SWAP_ORDER=
#     pre-bootstrap.
#
#   gate enabled (GA from 4.22 / 5.x): CCMO owns it and rewrites it through its
#     vSphere transformer, which emits normalized YAML from either input
#     format. The in-cluster render is YAML regardless, so the manifest must
#     stay the installer's modern YAML at render time and the swap has to wait
#     for config-bootstrap to finish -- VSPHERE_LEGACY_CLOUD_CONFIG_SWAP_ORDER=
#     post-bootstrap (the default).
#
# The correct value is a property of the payload and cannot be read off
# install-config or the generated manifests, so it is selected explicitly:
# gate-off releases set it per-test in the release config. Getting it wrong
# costs a full job -- the two renders hash differently and machine-config never
# recovers.
#
# Either way the live openshift-config/cloud-provider-config ends up INI:
# pre-bootstrap because it is INI from the start, post-bootstrap because
# cb-bootstrap applies manifests/ after config-bootstrap.done (observed on 5.x,
# where the live ConfigMap arrives as INI).
#
# Must run after `create ignition-configs` has produced bootstrap.ign (there
# must be one to merge onto) and after legacyize_vsphere_cloud_provider_config
# has staged its content.
function inject_vsphere_legacy_cloud_provider_config() {
  local staged_ccm_manifest="${dir}/vsphere-legacy-cloud-provider-config.yaml"
  local config_dir=/tmp/vsphere-legacy-cloud-config
  local swap_order="${VSPHERE_LEGACY_CLOUD_CONFIG_SWAP_ORDER:-post-bootstrap}"
  local unit_description before_line=""
  mkdir -p "${config_dir}"

  if [[ ! -s "${staged_ccm_manifest}" ]]; then
    echo "ERROR: ${staged_ccm_manifest} is missing or empty; legacyize_vsphere_cloud_provider_config must run before inject_vsphere_legacy_cloud_provider_config" >&2
    exit 1
  fi
  cp "${staged_ccm_manifest}" "${config_dir}/cloud-provider-config-legacy.yaml"

  case "${swap_order}" in
    pre-bootstrap)
      unit_description="Swap cloud-provider-config to the legacy INI form before bootkube derives the bootstrap cloud config (SPLAT-3028)"
      before_line="        Before=bootkube.service"$'\n'
      ;;
    post-bootstrap)
      unit_description="Swap cloud-provider-config to the legacy INI form once cluster-config-operator's bootstrap render has consumed the modern YAML (SPLAT-3028)"
      ;;
    *)
      echo "ERROR: VSPHERE_LEGACY_CLOUD_CONFIG_SWAP_ORDER must be 'pre-bootstrap' or 'post-bootstrap', got '${swap_order}'" >&2
      exit 1
      ;;
  esac

  if [[ "${swap_order}" == "pre-bootstrap" ]]; then
    echo "$(date -u --rfc-3339=seconds) - legacy cloud-provider-config swap order: swap_order=${swap_order} (assumes VSphereMultiVCenterDay2 is DISABLED on this payload: cluster-config-operator copies openshift-config-managed/kube-cloud-config verbatim, so the bootstrap render must see INI)"
  else
    echo "$(date -u --rfc-3339=seconds) - legacy cloud-provider-config swap order: swap_order=${swap_order} (assumes VSphereMultiVCenterDay2 is ENABLED on this payload: CCMO normalizes openshift-config-managed/kube-cloud-config to YAML, so the bootstrap render must see the installer YAML)"
  fi
  cat > "${config_dir}/swap-cloud-provider-config.sh" << 'SCRIPT_EOF'
#!/bin/bash
set -o nounset
set -o pipefail

mode="${1:-post-bootstrap}"
target=/opt/openshift/manifests/cloud-provider-config.yaml
source_file=/opt/openshift/cloud-provider-config-legacy.yaml

# pre-bootstrap: the unit is ordered Before=bootkube.service, so bootkube
#   cannot read the manifest until this finishes; wait only for the
#   ignition-written layout to appear.
# post-bootstrap: wait for the marker of the very stage whose render must
#   consume the installer's YAML first; the swap then still lands before
#   cb-bootstrap reads manifests/, several bootkube stages later.
if [[ "${mode}" == "pre-bootstrap" ]]; then
  marker="${target}"
  timeout_seconds=120
  poll_seconds=2
else
  marker=/opt/openshift/config-bootstrap.done
  timeout_seconds=900
  poll_seconds=5
fi
elapsed=0

if [[ ! -s "${source_file}" ]]; then
  echo "$(date -u --rfc-3339=seconds) - ERROR: ${source_file} is missing or empty; the legacy INI staging in the install step must have failed" >&2
  exit 1
fi

echo "$(date -u --rfc-3339=seconds) - [${mode}] waiting for ${marker} before swapping cloud-provider-config to legacy INI (SPLAT-3028)"
until [[ -f "${marker}" ]]; do
  if (( elapsed >= timeout_seconds )); then
    echo "$(date -u --rfc-3339=seconds) - ERROR: ${marker} did not appear within ${timeout_seconds}s; leaving cloud-provider-config.yaml in its modern (non-legacy) form. The legacy vSphere infra simulation did NOT take effect for cloud-provider-config (SPLAT-3028)." >&2
    exit 1
  fi
  sleep "${poll_seconds}"
  elapsed=$((elapsed + poll_seconds))
done

if ! cp "${source_file}" "${target}"; then
  echo "$(date -u --rfc-3339=seconds) - ERROR: failed to overwrite ${target} with ${source_file}" >&2
  exit 1
fi
echo "$(date -u --rfc-3339=seconds) - [${mode}] overwrote ${target} with the legacy INI ConfigMap after a ${elapsed}s wait for ${marker} (SPLAT-3028)"
SCRIPT_EOF

  cat > "${config_dir}/fcct.yml" << EOF
variant: fcos
version: 1.1.0
ignition:
  config:
    merge:
      - local: bootstrap_initial.ign
storage:
  files:
    - path: /opt/openshift/cloud-provider-config-legacy.yaml
      mode: 0644
      overwrite: true
      contents:
        local: cloud-provider-config-legacy.yaml
    - path: /usr/local/bin/swap-vsphere-cloud-provider-config.sh
      mode: 0755
      overwrite: true
      contents:
        local: swap-cloud-provider-config.sh
systemd:
  units:
    - name: swap-vsphere-cloud-provider-config.service
      enabled: true
      contents: |
        [Unit]
        Description=${unit_description}
        After=network-online.target
        Wants=network-online.target
${before_line}
        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStart=/usr/local/bin/swap-vsphere-cloud-provider-config.sh ${swap_order}

        [Install]
        WantedBy=multi-user.target
EOF

  cp "${dir}/bootstrap.ign" "${config_dir}/bootstrap_initial.ign"
  # Fetch butane from the internal mirror, like the other vsphere
  # step-registry scripts do, instead of github.com directly.
  local butane_filename="butane"
  if [[ "$(uname -m)" == "x86_64" ]]; then
    butane_filename="butane-amd64"
  else
    butane_filename="butane-$(uname -m)"
  fi
  # SSL_CERT_FILE is set to the vCenter-only CA bundle earlier in this
  # script (for talking to vCenter's API), which breaks TLS verification
  # of this public mirror's normal certificate. Use the system trust
  # store for this call instead.
  if ! retry-ipi-install-command "fcct download" env -u SSL_CERT_FILE curl --fail --location --silent --show-error --connect-timeout 10 --max-time 60 \
    "https://openshift-mirror-list.ci-systems.workers.dev/pub/openshift-v4/clients/butane/latest/${butane_filename}" -o /tmp/fcct; then
    echo "ERROR: failed to download butane/fcct for the vsphere legacy cloud-provider-config swap" >&2
    exit 1
  fi
  chmod ug+x /tmp/fcct
  /tmp/fcct --pretty --strict -d "${config_dir}" "${config_dir}/fcct.yml" > "${dir}/bootstrap.ign"
}

# strip_vsphere_failure_domains deletes vcenters/failureDomains from the
# generated Infrastructure manifest, simulating a cluster installed without
# vSphere failure domain information (SPLAT-3028). Per the openshift/api
# VSpherePlatformSpec/VSpherePlatformStatus types, both fields only exist
# under spec.platformSpec.vsphere; status carries neither, so nothing else
# needs touching. Unlike the other optional yq-based tweaks below, failing to
# apply this is fatal: the whole point of a job setting
# STRIP_VSPHERE_FAILURE_DOMAINS is to produce a legacy-shaped cluster, so
# silently continuing without it would validate the wrong state instead.
function strip_vsphere_failure_domains() {
  local dir=${1}

  if ! get_yq; then
    echo "ERROR: yq is unavailable; cannot strip vcenters/failureDomains from the Infrastructure manifest" >&2
    exit 1
  fi

  local infra_manifest="${dir}/manifests/cluster-infrastructure-02-config.yml"
  echo "$(date -u --rfc-3339=seconds) - stripping vcenters/failureDomains from the Infrastructure manifest"
  /tmp/yq d -i "${infra_manifest}" "spec.platformSpec.vsphere.vcenters"
  /tmp/yq d -i "${infra_manifest}" "spec.platformSpec.vsphere.failureDomains"
}

# inject_boot_diagnostics is an azure specific function for enabling boot diagnostics on Azure workers.
function inject_boot_diagnostics() {
  local dir=${1}

  if ! get_yq; then
    echo "WARNING: yq is unavailable; skipping the optional Azure boot diagnostics configuration" >&2
    return 0
  fi

  PATCH="${SHARED_DIR}/machinesets-boot-diagnostics.yaml.patch"
  cat > "${PATCH}" << EOF
spec:
  template:
    spec:
      providerSpec:
        value:
          diagnostics:
            boot:
              storageAccountType: AzureManaged
EOF

  for MACHINESET in $dir/openshift/99_openshift-cluster-api_worker-machineset-*.yaml; do
    /tmp/yq m -x -i "${MACHINESET}" "${PATCH}"
  done
}

# inject_spot_instance_config is an AWS specific option that enables the
# use of AWS spot instances.
# PARAMS:
# $1: Path to base output directory of `openshift-install create manifests`
# $2: Either "workers" or "masters" to enable spot instances on the
#     compute or control machines, respectively.
function inject_spot_instance_config() {
  local dir=${1}
  local mtype=${2}

  if ! get_yq; then
    echo "WARNING: yq is unavailable; skipping the optional ${mtype} spot instance configuration" >&2
    return 0
  fi

  # Find manifest files
  local manifests=
  case "${mtype}" in
    masters)
      manifests="${dir}/openshift/99_openshift-machine-api_master-control-plane-machine-set.yaml \
        ${dir}/openshift/99_openshift-cluster-api_*-machines-*.yaml"
      # Spot masters works for
      # - CAPA, always -- discover by existence of the cluster-api directory
      # - Terraform, only for newer installer binaries containing https://github.com/openshift/installer/pull/8349
      if [[ -d ${dir}/cluster-api/machines ]]; then
        echo "Spot masters supported via CAPA"
        manifests="${dir}/cluster-api/machines/10_inframachine_*.yaml $manifests"
      elif ${INSTALLER_BINARY} list-hidden-features 2>/dev/null | grep -q terraform-spot-masters; then
        echo "Spot masters supported via terraform"
      else
        echo "Spot masters are not supported in this configuration!"
        exit 1
      fi
      ;;
    workers)
      manifests="${dir}/openshift/99_openshift-cluster-api_*-machineset-*.yaml"
      ;;
    *)
      echo "ERROR: Invalid machine type '$mtype' passed to inject_spot_instance_config; expected 'masters' or 'workers'"
      exit 1
      ;;
  esac

  # Inject spotMarketOptions into the appropriate manifests
  local prefix=
  local found=false
  # Don't rely on file names; iterate through all the manifests and match
  # by kind.
  for manifest in $manifests; do
    # E.g, CPMS is not present for single node clusters
    if [[ ! -f ${manifest} ]]; then
      continue
    fi
    kind=$(/tmp/yq r "${manifest}" kind)
    case "${kind}" in
      MachineSet)  # Workers, both tf and CAPA, run through MachineSet today.
          [[ "${mtype}" == "workers" ]] || continue
          prefix='spec.template.spec.providerSpec.value'
          ;;
      AWSMachine)  # CAPA masters
          [[ "${mtype}" == "masters" ]] || continue
          prefix='spec'
          ;;
      Machine)  # tf masters during install
          [[ "${mtype}" == "masters" ]] || continue
          prefix='spec.providerSpec.value'
          ;;
      ControlPlaneMachineSet)  # masters reconciled after install
          [[ "${mtype}" == "masters" ]] || continue
          prefix='spec.template.machines_v1beta1_machine_openshift_io.spec.providerSpec.value'
          ;;
      *)
          continue
          ;;
    esac
    found=true
    echo "Using spot instances for ${kind} in ${manifest}"
    /tmp/yq w -i --tag '!!str' "${manifest}" "${prefix}.spotMarketOptions.maxPrice" ''
  done

  if $found; then
    echo "Enabled AWS Spot instances for ${mtype}"
    if [[ "${mtype}" == "workers" ]]; then
      spot_workers_enabled=true
    fi
  else
    echo "ERROR: Spot instances were requested for ${mtype}, but no such manifests were found!"
    exit 1
  fi
}

# spot_instances_fallback_monitor runs in the background during the install and
# falls back to on-demand instances for MachineSets whose spot workers can't be
# provisioned. A spot Machine that keeps failing to launch for lack of spot
# capacity (seen on two consecutive polls), or that went Failed because its spot
# instance disappeared (reclaimed or not fulfilled), gets its MachineSet's
# spotMarketOptions removed and is then deleted, so the MachineSet replaces it
# with an on-demand instance. Machines failing for other reasons are left alone.
# MachineSets without problems keep using spot instances. The Machine is saved to
# ${ARTIFACT_DIR}/spot-fallback before deletion.
# PARAMS:
# $1: Path to the install directory
function spot_instances_fallback_monitor() {
  local dir=${1}
  local oc_mapi=(oc --kubeconfig="${dir}/auth/kubeconfig" --request-timeout=30s -n openshift-machine-api)
  local capacity_errors='InsufficientInstanceCapacity|InsufficientCapacity|SpotMaxPriceTooLow|MaxSpotInstanceCountExceeded|capacity-not-available'
  # A spot instance that is gone (reclaimed or not fulfilled) turns its Machine Failed with this error
  # (capitalized and with a trailing dot in older releases, e.g. 4.12)
  local reclaim_errors="can't find created instance"
  local poll=0 machine machineset phase spot errors reason machineset_spot
  local -A capacity_error_poll=() reported=()
  set +o errexit

  while [ ! -s "${dir}/auth/kubeconfig" ]; do
    sleep 10
  done
  echo "spot-fallback: watching spot worker Machines, will fall back to on-demand if spot capacity is unavailable"
  mkdir -p "${ARTIFACT_DIR}/spot-fallback"

  while true; do
    sleep 30
    poll=$((poll+1))
    while IFS='|' read -r machine machineset phase spot; do
      # Only act on Machines created from a spot template
      [[ -n "${machine}" && -n "${machineset}" && -n "${spot}" && "${phase}" != "Deleting" ]] || continue

      errors=$("${oc_mapi[@]}" get machine "${machine}" \
          -o jsonpath='{.status.errorMessage}{"\n"}{.status.providerStatus.conditions[?(@.type=="MachineCreation")].message}' 2>/dev/null)
      reason=""
      if [[ "${phase}" == "Failed" ]]; then
        if grep -qiE "${reclaim_errors}|${capacity_errors}" <<< "${errors}"; then
          reason="Machine is Failed due to spot (instance reclaimed or not fulfilled)"
        elif [[ -z "${reported[${machine}]:-}" ]]; then
          reported[${machine}]=true
          echo "spot-fallback: $(date -u +%T) Machine ${machine} is Failed for a reason unrelated to spot capacity, leaving it alone"
        fi
      elif grep -qiE "${capacity_errors}" <<< "${errors}"; then
        # Machine API retries on its own, so act only if the error persists on consecutive polls
        if [[ "${capacity_error_poll[${machine}]:-}" == "$((poll-1))" ]]; then
          reason="no spot capacity"
        else
          echo "spot-fallback: $(date -u +%T) Machine ${machine}: no spot capacity, will fall back to on-demand if it persists"
        fi
        capacity_error_poll[${machine}]=${poll}
      fi
      [[ -n "${reason}" ]] || continue

      echo "spot-fallback: $(date -u +%T) Machine ${machine}: ${reason}; switching MachineSet ${machineset} to on-demand instances"
      # Never delete the Machine unless its MachineSet is known to be on-demand, or its replacement would be spot again
      machineset_spot=$("${oc_mapi[@]}" get machineset "${machineset}" \
          -o jsonpath='{.spec.template.spec.providerSpec.value.spotMarketOptions}') || continue
      if [[ -n "${machineset_spot}" ]]; then
        "${oc_mapi[@]}" patch machineset "${machineset}" --type=json \
            -p '[{"op":"remove","path":"/spec/template/spec/providerSpec/value/spotMarketOptions"}]' || continue
      fi
      "${oc_mapi[@]}" get machine "${machine}" -o yaml > "${ARTIFACT_DIR}/spot-fallback/machine-${machine}.yaml"
      "${oc_mapi[@]}" delete machine "${machine}" --wait=false
    done < <("${oc_mapi[@]}" get machines -l machine.openshift.io/cluster-api-machineset \
        -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.labels.machine\.openshift\.io/cluster-api-machineset}{"|"}{.status.phase}{"|"}{.spec.providerSpec.value.spotMarketOptions}{"\n"}{end}' 2>/dev/null)
  done
}

function get_arch() {
  ARCH=$(uname -m | sed -e 's/aarch64/arm64/' -e 's/x86_64/amd64/')
  echo "${ARCH}"
}

function release_create_cluster_install_lease() {
  lease__release --delay=20m --handle="$create_cluster_install_lease_handle"
  printf 'Create cluster install lease released at %s\n' "$(date "+%F %X")"
}

function refresh_create_cluster_install_lease() {
  if ! lease__install_lease_eligible; then
      return 0
  fi

  lease__release --handle="$create_cluster_install_lease_handle"
  create_cluster_install_lease_handle=$(lease__acquire --type="${CLUSTER_PROFILE_SET_NAME}--${CLUSTER_PROFILE_NAME}--install-quota-slice" --scope=step)
  printf 'Create cluster install lease acquired at %s: %s\n' "$(date "+%F %X")" "$(lease__cat --handle="$create_cluster_install_lease_handle" --format=csv)"
  release_create_cluster_install_lease &
}

function refresh_destroy_cluster_install_lease() {
  if ! lease__install_lease_eligible; then
      return 0
  fi

  lease__release --handle="$destroy_cluster_install_lease_handle"
  destroy_cluster_install_lease_handle=$(lease__acquire --type="${CLUSTER_PROFILE_SET_NAME}--${CLUSTER_PROFILE_NAME}--install-quota-slice" --scope=step)
  printf 'Destroy cluster install lease acquired at %s: %s\n' "$(date "+%F %X")" "$(lease__cat --handle="$destroy_cluster_install_lease_handle" --format=csv)"
}

# TERM must end the install, not run cleanup and then resume without a watcher.
trap 'ret=143; CHILDREN=$(jobs -p); if test -n "${CHILDREN}"; then kill ${CHILDREN} 2>/dev/null || true; fi; exit 143' TERM
trap 'prepare_next_steps' EXIT INT

export INSTALLER_BINARY="openshift-install"
echo "OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE: ${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
if [[ -n "${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE:-}" ]]; then
  CUSTOM_PAYLOAD_DIGEST=$(oc adm release info "${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" -a "${CLUSTER_PROFILE_DIR}/pull-secret" --output=jsonpath="{.digest}")
  CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE%:*}"@"$CUSTOM_PAYLOAD_DIGEST"
  echo "User specified a custom payload for cluster install, overwrite OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE to ${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
  export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE=${CUSTOM_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}

  echo "Extracting installer from ${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
  oc adm release extract -a "${CLUSTER_PROFILE_DIR}/pull-secret" "${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}" --command=openshift-install --to="/tmp" || exit 1
  export INSTALLER_BINARY="/tmp/openshift-install"
elif [[ "${USE_ORIGINAL_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE:-}" == "true" ]]; then
  ORIGINAL_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE=$(KUBECONFIG="" oc get is release -o jsonpath='{range .status.tags[*].items[*]}{.image}{" "}{.dockerImageReference}{"\n"}{end}' | grep "^$(echo "$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE" | sed 's/.*@//')" | awk '{print $2}')
  echo "User want the original payload for cluster install, overwrite OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE to ${ORIGINAL_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
  export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE=${ORIGINAL_OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}
fi

if [[ -z "$OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE" ]]; then
  echo "OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE is an empty string, exiting"
  exit 1
fi

echo "Installing from release ${OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE}"
export SSH_PRIV_KEY_PATH=${CLUSTER_PROFILE_DIR}/ssh-privatekey
export OPENSHIFT_INSTALL_INVOKER=openshift-internal-ci/${JOB_NAME}/${BUILD_ID}
export HOME=/tmp

# For disconnected or otherwise unreachable environments, we want to
# have steps use an HTTP(S) proxy to reach the API server. This proxy
# configuration file should export HTTP_PROXY, HTTPS_PROXY, and NO_PROXY
# environment variables, as well as their lowercase equivalents (note
# that libcurl doesn't recognize the uppercase variables).
if test -f "${SHARED_DIR}/proxy-conf.sh"
then
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/proxy-conf.sh"
fi

case "${CLUSTER_TYPE}" in
aws|aws-arm64|aws-usgov|aws-eusc)
    if [[ -f "${SHARED_DIR}/aws_minimal_permission" ]]; then
        echo "Setting AWS credential with minimal permision for installer"
        export AWS_SHARED_CREDENTIALS_FILE=${SHARED_DIR}/aws_minimal_permission
    else
        export AWS_SHARED_CREDENTIALS_FILE=${CLUSTER_PROFILE_DIR}/.awscred
    fi
    ;;
azure4|azuremag|azure-arm64)
    if [[ -f "${SHARED_DIR}/azure_minimal_permission" ]]; then
        echo "Setting AZURE credential with minimal permissions for installer"
        export AZURE_AUTH_LOCATION=${SHARED_DIR}/azure_minimal_permission
    elif [[ -f "${SHARED_DIR}/azure-sp-contributor.json" ]]; then
        echo "Setting AZURE credential with Contributor role only for installer"
        export AZURE_AUTH_LOCATION=${SHARED_DIR}/azure-sp-contributor.json
    else
        export AZURE_AUTH_LOCATION=${CLUSTER_PROFILE_DIR}/osServicePrincipal.json
    fi
    ;;
azurestack)
    export AZURE_AUTH_LOCATION=${SHARED_DIR}/osServicePrincipal.json
    if [[ -f "${CLUSTER_PROFILE_DIR}/ca.pem" ]]; then
        export SSL_CERT_FILE="${CLUSTER_PROFILE_DIR}/ca.pem"
    fi
    ;;
gcp)
    export GOOGLE_CLOUD_KEYFILE_JSON=${CLUSTER_PROFILE_DIR}/gce.json
    if [ -f "${SHARED_DIR}/gcp_min_permissions.json" ]; then
      echo "$(date -u --rfc-3339=seconds) - Using the IAM service account for the minimum permissions testing on GCP..."
      export GOOGLE_CLOUD_KEYFILE_JSON="${SHARED_DIR}/gcp_min_permissions.json"
    elif [ -f "${SHARED_DIR}/user_tags_sa.json" ]; then
      echo "$(date -u --rfc-3339=seconds) - Using the IAM service account for the userTags testing on GCP..."
      export GOOGLE_CLOUD_KEYFILE_JSON="${SHARED_DIR}/user_tags_sa.json"
    elif [ -f "${SHARED_DIR}/xpn_min_perm_passthrough.json" ]; then
      echo "$(date -u --rfc-3339=seconds) - Using the IAM service account of minimal permissions for deploying OCP cluster into GCP shared VPC..."
      export GOOGLE_CLOUD_KEYFILE_JSON="${SHARED_DIR}/xpn_min_perm_passthrough.json"
    elif [ -f "${SHARED_DIR}/xpn_min_perm_cco_manual.json" ]; then
      echo "$(date -u --rfc-3339=seconds) - Using the IAM service account of minimal permissions for deploying OCP cluster into GCP shared VPC with CCO in Manual mode..."
      export GOOGLE_CLOUD_KEYFILE_JSON="${SHARED_DIR}/xpn_min_perm_cco_manual.json"
    elif [ -f "${SHARED_DIR}/xpn_byo-hosted-zone_min_perm_passthrough.json" ]; then
      echo "$(date -u --rfc-3339=seconds) - Using the IAM service account of minimal permissions for deploying OCP cluster into GCP shared VPC using BYO hosted zone..."
      export GOOGLE_CLOUD_KEYFILE_JSON="${SHARED_DIR}/xpn_byo-hosted-zone_min_perm_passthrough.json"
    fi
    ;;
ibmcloud*)
    if [ -f "${SHARED_DIR}/ibmcloud-min-permission-api-key" ]; then
      IC_API_KEY="$(< "${SHARED_DIR}/ibmcloud-min-permission-api-key")"
      echo "using the specified key for minimal permission!!"
    else
      IC_API_KEY="$(< "${CLUSTER_PROFILE_DIR}/ibmcloud-api-key")"
    fi
    export IC_API_KEY
    ;;
alibabacloud) export ALIBABA_CLOUD_CREDENTIALS_FILE=${SHARED_DIR}/alibabacreds.ini;;
kubevirt) export KUBEVIRT_KUBECONFIG=${HOME}/.kube/config;;
vsphere*)
    export VSPHERE_PERSIST_SESSION=true
    cp /var/run/vsphere-ibmcloud-ci/vcenter-certificate /tmp/ca-bundle.pem
    if [ -f "${SHARED_DIR}/additional_ca_cert.pem" ]; then
      echo "additional CA bundle found, appending it to the bundle from vault"
      echo -n $'\n' >> /tmp/ca-bundle.pem
      cat "${SHARED_DIR}/additional_ca_cert.pem" >> /tmp/ca-bundle.pem
    fi
    export SSL_CERT_FILE=/tmp/ca-bundle.pem
    ;;
openstack-osuosl) ;;
openstack-ppc64le) ;;
openstack*) export OS_CLIENT_CONFIG_FILE=${SHARED_DIR}/clouds.yaml ;;
ovirt) export OVIRT_CONFIG="${SHARED_DIR}/ovirt-config.yaml" ;;
nutanix)
    if [[ -f "${CLUSTER_PROFILE_DIR}/prismcentral.pem" ]]; then
      export SSL_CERT_FILE="${CLUSTER_PROFILE_DIR}/prismcentral.pem"
    fi
    ;;
*) >&2 echo "Unsupported cluster type '${CLUSTER_TYPE}'"
esac

dir=/tmp/installer
mkdir "${dir}/"
if [[ "${CLUSTER_TYPE}" == openstack* ]]; then
  start_openstack_job_lookup "$dir"
fi
cp "${SHARED_DIR}/install-config.yaml" "${dir}/"

echo "install-config.yaml"
echo "-------------------"
grep -v "password\|username\|pullSecret\|auth\|httpProxy\|httpsProxy" "${SHARED_DIR}/install-config.yaml" \
  | tee "${ARTIFACT_DIR}/install-config.yaml"

# Don't require the installer to run in a FIPS-enabled environment
if [ "${FIPS_ENABLED:-false}" = "true" ]; then
    export OPENSHIFT_INSTALL_SKIP_HOSTCRYPT_VALIDATION=true
fi

# move private key to ~/.ssh/ so that installer can use it to gather logs on
# bootstrap failure
mkdir -p ~/.ssh
cp "${SSH_PRIV_KEY_PATH}" ~/.ssh/

echo "$(date +%s)" > "${SHARED_DIR}/TEST_TIME_INSTALL_START"

set +o errexit
echo "=============== openshift-install version =============="
${INSTALLER_BINARY} version
${INSTALLER_BINARY} --dir="${dir}" create manifests &
wait "$!"
ret="$?"
if test "${ret}" -ne 0 ; then
	echo "Create manifests exit code: $ret"
	exit "${ret}"
fi
set -o errexit

# Platform specific manifests adjustments
case "${CLUSTER_TYPE}" in
azure4|azure-arm64)
    if [[ "${BOOT_DIAGNOSTICS:-}" == "true" ]]; then
      inject_boot_diagnostics ${dir}
    fi
    ;;
aws|aws-arm64|aws-usgov|aws-eusc)
    if [[ "${SPOT_INSTANCES:-}"  == 'true' ]]; then
      inject_spot_instance_config "${dir}" "workers"
    fi
    if [[ "${SPOT_MASTERS:-}" == 'true' ]]; then
      inject_spot_instance_config "${dir}" "masters"
    fi
    ;;
vsphere*)

    if [[ $JOB_NAME =~ .*okd-scos.* ]]; then
    cat >> "${dir}/openshift/99_openshift-samples-operator-config.yaml" << EOF
apiVersion: samples.operator.openshift.io/v1
kind: Config
metadata:
  name: cluster
spec:
  architectures:
  - x86_64
  skippedImagestreams:
  - openliberty
EOF
    fi

    if [[ "${STRIP_VSPHERE_FAILURE_DOMAINS:-}" == "true" ]]; then
      legacyize_vsphere_cloud_provider_config "${dir}"
      strip_vsphere_failure_domains "${dir}"

      # The ControlPlaneMachineSet manifest is generated straight from
      # install-config.yaml's named failure domain (e.g. "funny-solomon"),
      # independently of the Infrastructure manifest strip_vsphere_failure_domains
      # just edited. Left in place, its spec.template...failureDomains.vsphere[0].name
      # keeps pointing at a failure domain that no longer exists once
      # Infrastructure's list is empty, so the control-plane-machine-set
      # controller's InjectFailureDomain lookup
      # (openshift/cluster-control-plane-machine-set-operator, vsphere.go
      # getFailureDomainFromInfrastructure) fails on every reconcile with
      # "unknown failure domain: failure domain is not defined in the
      # infrastructure resource", and the control-plane-machine-set
      # ClusterOperator never reports Available, blocking cluster
      # initialization (SPLAT-3028). Removing the manifest avoids the
      # ControlPlaneMachineSet ever being created: with no object to
      # reconcile, that operator's controller takes an explicit early path
      # (controller.go, "set the cluster operator to available if it doesn't
      # exist") and reports healthy unconditionally. upi-conf-vsphere-commands.sh
      # already removes this same manifest (for its own, unrelated reason:
      # UPI doesn't use machine-api-managed control plane at all), so this
      # trades away the same CPMS-managed control-plane repair/rotation
      # capability that UPI's simulation already does without.
      rm -f "${dir}/openshift/99_openshift-machine-api_master-control-plane-machine-set.yaml"
    fi
    ;;
esac

set-cluster-version-spec-update-service

echo "Will include manifests:"
find "${SHARED_DIR}" \( -name "manifest_*.yml" -o -name "manifest_*.yaml" \)

while IFS= read -r -d '' item
do
  manifest="$( basename "${item}" )"
  cp "${item}" "${dir}/manifests/${manifest##manifest_}"
done <   <( find "${SHARED_DIR}" \( -name "manifest_*.yml" -o -name "manifest_*.yaml" \) -print0)

find "${SHARED_DIR}" \( -name "tls_*.key" -o -name "tls_*.pub" \)

mkdir -p "${dir}/tls"
while IFS= read -r -d '' item
do
  manifest="$( basename "${item}" )"
  cp "${item}" "${dir}/tls/${manifest##tls_}"
done <   <( find "${SHARED_DIR}" \( -name "tls_*.key" -o -name "tls_*.pub" \) -print0)

echo "Will include following openshift config files:"
find "${SHARED_DIR}" \( -name "openshift_manifests_[0-9]*.yml" -o -name "openshift_manifests_[0-9]*.yaml" \)

while IFS= read -r -d '' item
do
  ocp_config_file="$( basename "${item}" )"
  cp "${item}" "${dir}/openshift/${ocp_config_file##openshift_manifests_}"
done <   <( find "${SHARED_DIR}" \( -name "openshift_manifests_[0-9]*.yml" -o -name "openshift_manifests_[0-9]*.yaml" \) -print0)

# Collect bootstrap logs for all azure clusters
case "${CLUSTER_TYPE}" in
azure4|azure-arm64) OPENSHIFT_INSTALL_PROMTAIL_ON_BOOTSTRAP=${OPENSHIFT_INSTALL_PROMTAIL_ON_BOOTSTRAP:-true} ;;
esac
vsphere_legacy_cloud_config_pending=false
if [[ "${CLUSTER_TYPE}" == vsphere* ]] && [[ "${STRIP_VSPHERE_FAILURE_DOMAINS:-}" == "true" ]]; then
  vsphere_legacy_cloud_config_pending=true
fi

if [ "${OPENSHIFT_INSTALL_PROMTAIL_ON_BOOTSTRAP:-}" == "true" ] || [ "${MULTI_NIC_IPI:-}" == "true" ] || "${vsphere_legacy_cloud_config_pending}"; then
  set +o errexit
  ${INSTALLER_BINARY} --dir="${dir}" create ignition-configs &
  wait "$!"
  ret="$?"
  if test "${ret}" -ne 0 ; then
	  echo "Create ignition-configs exit code: $ret"
	  exit "${ret}"
  fi
  set -o errexit

  if [ "${OPENSHIFT_INSTALL_PROMTAIL_ON_BOOTSTRAP:-}" == "true" ]; then
    # Inject promtail in bootstrap.ign
    inject_promtail_service
  fi

  if [ "${MULTI_NIC_IPI:-}" == "true" ]; then
    # Pin the secondary NIC off the default route / DNS path in bootstrap.ign
    inject_multinic_secondary_nic_bootstrap
  fi

  if "${vsphere_legacy_cloud_config_pending}"; then
    # Swap cloud-provider-config to legacy INI in bootstrap.ign, once the
    # installer's own bootstrap render has already consumed the modern
    # YAML it generated (SPLAT-3028)
    inject_vsphere_legacy_cloud_provider_config
  fi
fi

if [ "${OPENSHIFT_INSTALL_AWS_PUBLIC_ONLY:-}" == "true" ]; then
	echo "Cluster will be created with public subnets only"
fi

date "+%F %X" > "${SHARED_DIR}/CLUSTER_INSTALL_START_TIME"
export TF_LOG_PATH="${dir}/terraform.txt"

# Cloud infrastructure problems are common, instead of failing and
# forcing a retest of the entire job, try the installation again if
# the installer exits with 4, indicating an infra problem.
case $CLUSTER_TYPE in
  *)
  # Installs are stable enough to not benefit from retries; and not all platforms support retries.
  # If a platform could benefit from retries (e.g. flaking due to resource contention), add a case for the platform above.
    max=1
    ;;
esac
ret=4
tries=1
set +o errexit
backup=/tmp/install-orig
cp -rfpv "$dir" "$backup"
while [ $ret -eq 4 ] && [ $tries -le $max ]
do
  echo "Install attempt $tries of $max"
  if [ $tries -gt 1 ]; then
    write_install_status
    populate_artifact_dir
    refresh_destroy_cluster_install_lease || true
    ${INSTALLER_BINARY} --dir="${dir}" destroy cluster 2>&1 | grep --line-buffered -v 'password\|X-Auth-Token\|UserData:' &
    lease__release --handle="$destroy_cluster_install_lease_handle" || true
    wait "$!"
    ret="$?"
    if test "${ret}" -ne 0 ; then
      echo "Failed to destroy cluster, aborting retries."
      ret=4
      break
    fi
    if [[ -v copy_kubeconfig_pid ]]; then
      kill $copy_kubeconfig_pid
    fi
    if [[ -v spot_fallback_pid ]]; then
      kill $spot_fallback_pid
    fi

    rm -rf "$dir"
    cp -rfpv "$backup" "$dir"
  else
    date "+%F %X" > "${SHARED_DIR}/CLUSTER_INSTALL_START_TIME"
  fi

  refresh_create_cluster_install_lease || true
  copy_kubeconfig_minimal "${dir}" &
  copy_kubeconfig_pid=$!
  if [[ "${spot_workers_enabled:-}" == 'true' && "${SPOT_INSTANCES_FALLBACK:-}" == 'true' ]]; then
    spot_instances_fallback_monitor "${dir}" &
    spot_fallback_pid=$!
  fi
  ${INSTALLER_BINARY} --dir="${dir}" create cluster 2>&1 | grep --line-buffered -v 'password\|X-Auth-Token\|UserData:' &
  wait "$!"
  ret="$?"
  echo "Installer exit with code $ret"

  tries=$((tries+1))
done
set -o errexit

echo "$(date +%s)" > "${SHARED_DIR}/TEST_TIME_INSTALL_END"
date "+%F %X" > "${SHARED_DIR}/CLUSTER_INSTALL_END_TIME"

if test "${ret}" -eq 0 ; then
  touch  "${SHARED_DIR}/success"
  # Save console URL in `console.url` file so that ci-chat-bot could report success
  echo "https://$(env KUBECONFIG=${dir}/auth/kubeconfig oc -n openshift-console get routes console -o=jsonpath='{.spec.host}')" > "${SHARED_DIR}/console.url"
fi

exit "$ret"
