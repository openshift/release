#!/usr/bin/env bash

set -ex

function ocp_version() {
    oc get clusterversion version -o jsonpath='{.status.desired.version}' | awk -F "." '{print $1"."$2}'
}
if [[ ! "${CNV_SUBSCRIPTION_SOURCE}" =~ ^(cnv-prerelease-catalog-source|redhat-operators|auto)$ ]]
then
    echo "CNV_SUBSCRIPTION_SOURCE environment variable value '${CNV_SUBSCRIPTION_SOURCE}' not allowed, allowed values are 'redhat-operators', 'cnv-prerelease-catalog-source' or 'auto'"
    exit 1
fi

if [[ ! "${CNV_ALLOW_PRERELEASE_FALLBACK}" =~ ^(true|false)$ ]]
then
    echo "CNV_ALLOW_PRERELEASE_FALLBACK environment variable value '${CNV_ALLOW_PRERELEASE_FALLBACK}' is not 'true' or 'false'"
    exit 1
fi

# Fail fast on a quiet period the convergence barrier could never reach, instead
# of at the end of MGMT_CONVERGENCE_TIMEOUT.
for setting in MGMT_CONVERGENCE_TIMEOUT MGMT_CONVERGENCE_QUIET_PERIOD MGMT_CONVERGENCE_NODE_NOTREADY_GRACE \
               CNV_DEFAULT_CATALOG_PROBE_TIMEOUT CNV_DEFAULT_CATALOG_SETTLE
do
    if [[ ! "${!setting}" =~ ^[0-9]+$ ]]
    then
        echo "${setting} environment variable value '${!setting}' is not a whole number of seconds"
        exit 1
    fi
done
if [[ "${MGMT_CONVERGENCE_QUIET_PERIOD}" -ge "${MGMT_CONVERGENCE_TIMEOUT}" ]]
then
    echo "MGMT_CONVERGENCE_QUIET_PERIOD '${MGMT_CONVERGENCE_QUIET_PERIOD}' must be smaller than MGMT_CONVERGENCE_TIMEOUT '${MGMT_CONVERGENCE_TIMEOUT}'"
    exit 1
fi
if [[ "${CNV_DEFAULT_CATALOG_SETTLE}" -ge "${CNV_DEFAULT_CATALOG_PROBE_TIMEOUT}" ]]
then
    echo "CNV_DEFAULT_CATALOG_SETTLE '${CNV_DEFAULT_CATALOG_SETTLE}' must be smaller than CNV_DEFAULT_CATALOG_PROBE_TIMEOUT '${CNV_DEFAULT_CATALOG_PROBE_TIMEOUT}'"
    exit 1
fi


function add_pullsecret() {
  local REGISTRY=$1
  local USERNAME=$2
  local PASSWORD=$3

  oc extract secret/pull-secret -n openshift-config --keys=.dockerconfigjson --to=/tmp --confirm

  jq --arg reg "$REGISTRY" --arg user "$USERNAME" --arg pass "$PASSWORD" \
     '.auths[$reg] = {auth: ($user + ":" + $pass | @base64)}' \
     /tmp/.dockerconfigjson > /tmp/.dockerconfigjson.new

  oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson=/tmp/.dockerconfigjson.new

  rm /tmp/.dockerconfigjson /tmp/.dockerconfigjson.new
}


# oc get has no deadline of its own, so bound it: an apiserver that accepts
# connections but stops answering would otherwise hold the barrier open past
# MGMT_CONVERGENCE_TIMEOUT. oc wait is already bounded by its own --timeout.
OC_REQUEST_TIMEOUT="60s"

# Longest a single oc wait inside the convergence barrier may block. Without a
# cap the first one parks for the whole remaining window, so the loop around it
# never comes back round and the stuck-node check below never gets a turn.
MGMT_CONVERGENCE_POLL_SECONDS=60

# A pool keeps reporting Updated=True for its previous configuration until the
# MCO renders the new MachineConfigs, so first check that the ones created by
# CNV's virt-platform-autopilot have reached their pool. The autopilot labels
# them, so ask the apiserver for the ones belonging to each pool that exists
# rather than matching names here: a role no pool is named after, such as one
# the autopilot renders for a pool this cluster does not have, then never holds
# the barrier open.
# Any failed query returns non-zero, so an unanswered apiserver reads as "not
# applied" rather than as "nothing left to apply".
function autopilot_configs_applied() {
  local pools pool configs config applied
  pools="$(oc get mcp -o name --request-timeout="${OC_REQUEST_TIMEOUT}")" || return 1
  while read -r pool; do
    [[ -n "${pool}" ]] || continue
    pool="${pool##*/}"
    configs="$(oc get machineconfig -o name --request-timeout="${OC_REQUEST_TIMEOUT}" \
      -l "machineconfiguration.openshift.io/role=${pool},${MGMT_AUTOPILOT_MC_SELECTOR}")" || return 1
    [[ -n "${configs}" ]] || continue
    applied="$(oc get mcp "${pool}" -o jsonpath='{.status.configuration.source[*].name}' --request-timeout="${OC_REQUEST_TIMEOUT}")" || return 1
    while read -r config; do
      [[ -n "${config}" ]] || continue
      config="${config##*/}"
      if ! tr ' ' '\n' <<<"${applied}" | grep -qx "${config}"; then
        echo "MachineConfigPool ${pool} has not applied ${config} yet"
        return 1
      fi
    done <<<"${configs}"
  done <<<"${pools}"
}

# $1 is how long to wait for the pools to finish updating.
function management_nodes_settled() {
  autopilot_configs_applied &&
    oc wait mcp --all --for=condition=Updated=True --timeout="$1" >/dev/null &&
    oc wait mcp --all --for=condition=Updating=False --timeout=0s >/dev/null &&
    oc wait mcp --all --for=condition=Degraded=False --timeout=0s >/dev/null &&
    oc wait node --all --for=condition=Ready --timeout=0s >/dev/null
}

function dump_management_state() {
  oc get mcp -o wide --request-timeout="${OC_REQUEST_TIMEOUT}" || true
  oc get nodes -o wide --request-timeout="${OC_REQUEST_TIMEOUT}" || true
  oc get machineconfig --request-timeout="${OC_REQUEST_TIMEOUT}" || true
}

# Enough to tell an unhealthy node from a merely slow one without fetching
# must-gather afterwards. The daemon runs on the node, so its log is usually
# unreachable once that node is NotReady; ask anyway, since it is there when the
# kubelet is up and the node is unready for some other reason.
function dump_node_state() {
  local node="$1" pod
  oc describe node "${node}" --request-timeout="${OC_REQUEST_TIMEOUT}" || true
  pod="$(oc -n openshift-machine-config-operator get pod -l k8s-app=machine-config-daemon \
    --field-selector "spec.nodeName=${node}" -o name --request-timeout="${OC_REQUEST_TIMEOUT}")" || return 0
  [[ -n "${pod}" ]] || return 0
  oc -n openshift-machine-config-operator logs "${pod}" -c machine-config-daemon \
    --tail=200 --request-timeout="${OC_REQUEST_TIMEOUT}" || true
}

# Every node reboots during the rollout, so a short NotReady window is expected;
# one that never ends is not. While the MCO waits on such a node its pool stays
# Updating with Degraded=False, so none of the conditions the barrier checks
# ever reports it and the step spends the whole MGMT_CONVERGENCE_TIMEOUT on a
# node that is not coming back. Track how long each node has been NotReady and
# give up on the first one to outlast the grace period. Per node, because a
# rolling reboot moves NotReady from one to the next and no single node should
# hold it for long.
declare -A NOTREADY_SINCE=()
STUCK_NODE=""

function stuck_node() {
  local nodes line node ready
  STUCK_NODE=""
  (( MGMT_CONVERGENCE_NODE_NOTREADY_GRACE > 0 )) || return 1
  # An unanswered apiserver leaves the recorded streaks alone rather than
  # clearing them, so a node cannot win a fresh grace period off a failed query.
  nodes="$(oc get nodes --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"="}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}')" || return 1
  while read -r line; do
    [[ -n "${line}" ]] || continue
    node="${line%%=*}"
    ready="${line##*=}"
    if [[ "${ready}" == "True" ]]; then
      unset "NOTREADY_SINCE[${node}]"
      continue
    fi
    : "${NOTREADY_SINCE[${node}]:=${SECONDS}}"
    if (( SECONDS - NOTREADY_SINCE[${node}] >= MGMT_CONVERGENCE_NODE_NOTREADY_GRACE )); then
      echo "Node ${node} has been NotReady for $(( SECONDS - NOTREADY_SINCE[${node}] ))s, longer than MGMT_CONVERGENCE_NODE_NOTREADY_GRACE=${MGMT_CONVERGENCE_NODE_NOTREADY_GRACE}s"
      STUCK_NODE="${node}"
      return 0
    fi
  done <<<"${nodes}"
  return 1
}

# The MachineConfigs created by virt-platform-autopilot (psi kernel argument,
# swap) make the MCO reboot every node of their pools, and HyperConverged
# Available says nothing about that rollout. Masters are schedulable here and
# host hosted control plane pods including etcd, so a rollout that is still in
# flight takes the hosted cluster down mid-test. Wait for it to finish and for
# the nodes to stay settled for a quiet period, so a rollout starting late is
# caught too.
function wait_for_management_nodes() {
  local deadline=$(( SECONDS + MGMT_CONVERGENCE_TIMEOUT ))
  local stable_since="" timeout remaining
  echo "Waiting up to ${MGMT_CONVERGENCE_TIMEOUT}s for the management nodes to settle on their MachineConfigs"
  while (( SECONDS < deadline )); do
    # Sample the rollout in bounded steps rather than blocking out the whole
    # remaining window in one oc wait, so stuck_node gets a turn each round.
    # During the quiet period only take an instant reading, so that anything
    # going unhealthy restarts it.
    remaining=$(( deadline - SECONDS ))
    if (( remaining > MGMT_CONVERGENCE_POLL_SECONDS )); then
      timeout="${MGMT_CONVERGENCE_POLL_SECONDS}s"
    else
      timeout="${remaining}s"
    fi
    if [[ -n "${stable_since}" ]]; then
      timeout=0s
    fi
    if management_nodes_settled "${timeout}"; then
      stable_since="${stable_since:-${SECONDS}}"
      if (( SECONDS - stable_since >= MGMT_CONVERGENCE_QUIET_PERIOD )); then
        echo "Management nodes stayed settled for ${MGMT_CONVERGENCE_QUIET_PERIOD}s"
        return 0
      fi
    else
      stable_since=""
      if stuck_node; then
        echo "Error: management node ${STUCK_NODE} is not coming back from the MachineConfig rollout"
        dump_management_state
        dump_node_state "${STUCK_NODE}"
        return 1
      fi
    fi
    sleep 15
  done
  echo "Error: management nodes did not settle within ${MGMT_CONVERGENCE_TIMEOUT}s"
  dump_management_state
  return 1
}

# Name of the CatalogSource this step creates when it has to serve CNV itself.
CNV_PRERELEASE_CATALOG_NAME="cnv-prerelease-catalog-source"

# OLM publishes one PackageManifest per package per catalog, labelled with the
# catalog it came from, so this answers "does that catalog carry CNV" without
# creating anything or parsing a catalog image.
function cnv_package_present() {
  oc get packagemanifest -l "catalog=$1" -n openshift-marketplace -o name \
    --request-timeout="${OC_REQUEST_TIMEOUT}" 2>/dev/null |
    grep -qx 'packagemanifest.packages.operators.coreos.com/kubevirt-hyperconverged'
}

function cnv_package_channels() {
  oc get packagemanifest -l "catalog=$1" -n openshift-marketplace \
    --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.items[?(@.metadata.name=="kubevirt-hyperconverged")].status.channels[*].name}' \
    2>/dev/null | tr ' ' '\n' | sed '/^$/d'
}

function cnv_package_default_channel() {
  oc get packagemanifest -l "catalog=$1" -n openshift-marketplace \
    --request-timeout="${OC_REQUEST_TIMEOUT}" \
    -o jsonpath='{.items[?(@.metadata.name=="kubevirt-hyperconverged")].status.defaultChannel}' \
    2>/dev/null
}

# $1 catalog, $2 the channel this step would have hardcoded. Keep the hardcoded
# one when the catalog really offers it, so an unchanged lane subscribes to
# exactly what it subscribed to before, and otherwise take the catalog's own
# default channel. The channel names CNV uses embed the OpenShift minor
# ("nightly-5.2"), so they stop existing a minor before the catalog does; asking
# the catalog is the difference between installing an older build and a
# subscription OLM can never resolve.
# Writes the channel to stdout, so everything else has to go to stderr.
function resolve_cnv_channel() {
  local catalog="$1" preferred="$2" channels default
  channels="$(cnv_package_channels "${catalog}")"
  if [[ -z "${channels}" ]]; then
    echo "Error: catalog ${catalog} advertises no channels for kubevirt-hyperconverged" >&2
    return 1
  fi
  if [[ -n "${preferred}" ]] && grep -qxF -- "${preferred}" <<<"${channels}"; then
    echo "${preferred}"
    return 0
  fi
  if [[ -n "${preferred}" ]]; then
    echo "Channel ${preferred} is not offered by ${catalog}; it offers: $(tr '\n' ' ' <<<"${channels}")" >&2
  fi
  default="$(cnv_package_default_channel "${catalog}")"
  if [[ -n "${default}" ]] && grep -qxF -- "${default}" <<<"${channels}"; then
    echo "Falling back to the default channel of ${catalog}: ${default}" >&2
    echo "${default}"
    return 0
  fi
  echo "Error: catalog ${catalog} offers no usable channel for kubevirt-hyperconverged (defaultChannel: '${default:-<none>}')" >&2
  return 1
}

# A docker config for the registries this step's catalog images live in, or
# nothing for one that needs no credentials. Printed as a path, so the caller
# removes it. Runs with tracing off: the step runs under set -x, which would
# otherwise put the credential in a public build log.
function catalog_auth_file() {
  set +x
  local image="$1" registry user pass file
  if [[ "${image}" == *"brew"* ]]; then
    registry="brew.registry.redhat.io"
    user="${BREW_IMAGE_REGISTRY_USERNAME}"
    pass="$(cat "${BREW_IMAGE_REGISTRY_TOKEN_PATH}")"
  elif [[ "${image}" == *"quay.io/openshift-cnv"* ]]; then
    registry="quay.io/openshift-cnv"
    user="openshift-cnv+openshift_ci"
    pass="$(cat /etc/cnv-nightly-pull-credentials/openshift_cnv_pullsecret)"
  else
    return 0
  fi
  file="$(mktemp)"
  jq -n --arg reg "${registry}" --arg user "${user}" --arg pass "${pass}" \
    '{auths: {($reg): {auth: ($user + ":" + $pass | @base64)}}}' > "${file}"
  echo "${file}"
}

# Whether a catalog image is published at all. Asked before the pre-release path
# commits to rewriting the cluster pull secret and sitting through a
# MachineConfig rollout for an image that was never built. --filter-by-os keeps
# a manifest list from reading as an error.
function catalog_image_exists() {
  local image="$1" auth rc=0
  auth="$(catalog_auth_file "${image}")"
  if [[ -n "${auth}" ]]; then
    oc image info --filter-by-os=linux/amd64 --registry-config "${auth}" "${image}" >/dev/null 2>&1 || rc=$?
    rm -f "${auth}"
  else
    oc image info --filter-by-os=linux/amd64 "${image}" >/dev/null 2>&1 || rc=$?
  fi
  return "${rc}"
}

# Subscribe from the catalog the cluster ships. Its index is built for this
# OpenShift version but keeps the channels of earlier ones, so when CNV has not
# been published for this version yet, resolve_cnv_channel lands on the newest
# one that was - the previous version, served by a catalog that is already
# there and needs no credentials.
function select_default_catalog() {
  CNV_CATALOG_SOURCE="redhat-operators"
  # The gangway channel names a build in a pre-release catalog, so it has never
  # applied to this path and still does not.
  CNV_PREFERRED_CHANNEL="stable"
}

# Build the pre-release catalog and subscribe from that. $1 is "required", to
# fail the step when it cannot be had, or "optional", to return non-zero so the
# caller can fall back.
function select_prerelease_catalog() {
  local requirement="$1" image channel
  if [ -z "${CNV_PRERELEASE_CATALOG_IMAGE}" ] || [ -z "${CNV_SUBSCRIPTION_CHANNEL}" ]
  then
    image="quay.io/openshift-cnv/nightly-catalog:$(ocp_version)"
    channel="nightly-$(ocp_version)"
  else
    image="${CNV_PRERELEASE_CATALOG_IMAGE}"
    channel="${CNV_SUBSCRIPTION_CHANNEL}"
  fi
  if [[ "${requirement}" == "optional" ]] && ! catalog_image_exists "${image}"
  then
    echo "No pre-release CNV catalog is published at ${image}"
    return 1
  fi
  if ! create_cnv_catalog_source "${image}"
  then
    [[ "${requirement}" == "optional" ]] || exit 1
    return 1
  fi
  CNV_CATALOG_SOURCE="${CNV_PRERELEASE_CATALOG_NAME}"
  CNV_PREFERRED_CHANNEL="${channel}"
}

# Whether the catalog the cluster already ships carries CNV. A catalog that is
# still starting has no PackageManifests yet, so a single query right after the
# install would read as "absent" and send every lane down the pre-release path.
# Wait for it to report READY and give it a settling period after that before
# concluding the package is genuinely not there, and give up on a catalog that
# never becomes READY rather than waiting for a subscription that cannot resolve.
function default_catalog_has_cnv() {
  local catalog="$1"
  local deadline=$(( SECONDS + CNV_DEFAULT_CATALOG_PROBE_TIMEOUT ))
  local ready_since="" state=""
  while (( SECONDS < deadline )); do
    if cnv_package_present "${catalog}"; then
      echo "kubevirt-hyperconverged package found in the ${catalog} catalog"
      return 0
    fi
    state="$(oc get catalogsource "${catalog}" -n openshift-marketplace \
      --request-timeout="${OC_REQUEST_TIMEOUT}" \
      -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)"
    if [[ "${state}" == "READY" ]]; then
      ready_since="${ready_since:-${SECONDS}}"
      if (( SECONDS - ready_since >= CNV_DEFAULT_CATALOG_SETTLE )); then
        echo "CatalogSource ${catalog} has been READY for ${CNV_DEFAULT_CATALOG_SETTLE}s and still serves no kubevirt-hyperconverged package"
        return 1
      fi
    else
      ready_since=""
    fi
    sleep 10
  done
  echo "Gave up after ${CNV_DEFAULT_CATALOG_PROBE_TIMEOUT}s waiting for kubevirt-hyperconverged in ${catalog} (last CatalogSource state: '${state:-<none>}')"
  return 1
}

# Point ${CNV_PRERELEASE_CATALOG_NAME} at $1 and block until it serves. The
# registries these images live in are not in the cluster's pull secret, and
# adding them rewrites it, which the MCO then rolls out to every node.
function create_cnv_catalog_source() {
  local image="$1" catalog_state=""

  if [[ "${image}" == *"brew"* ]]; then
    # Add brew registry pull secret
    add_pullsecret "brew.registry.redhat.io" "${BREW_IMAGE_REGISTRY_USERNAME}" "$(cat "${BREW_IMAGE_REGISTRY_TOKEN_PATH}")"

    # Deploy IDMS for brew registry
    cat <<EOF | oc apply -f -
apiVersion: config.openshift.io/v1
kind: ImageDigestMirrorSet
metadata:
  name: brew-idms
spec:
  imageDigestMirrors:
  - mirrors:
    - brew.registry.redhat.io
    source: registry.redhat.io
EOF
  elif [[ "${image}" == *"quay"* ]]; then
    # Add quay registry pull secret for cnv nightly channel
    QUAY_USERNAME=openshift-cnv+openshift_ci
    QUAY_PASSWORD=$(cat /etc/cnv-nightly-pull-credentials/openshift_cnv_pullsecret)
    add_pullsecret "quay.io/openshift-cnv" "${QUAY_USERNAME}" "${QUAY_PASSWORD}"
  fi

  # Wait for MCPs to reach stable state after pull secret change
  # MCPs may already be updated or may need to update - just ensure they're stable
  oc wait mcp master worker --for condition=Updated=True --timeout=20m

  # Create a catalog source for the pre-release builds
  cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${CNV_PRERELEASE_CATALOG_NAME}
  namespace: openshift-marketplace
spec:
  sourceType: grpc
  image: ${image}
  displayName: OpenShift Virtualization Pre-Release Catalog
  publisher: Red Hat
  updateStrategy:
    registryPoll:
      interval: 8h
EOF

  # A catalog whose image does not exist leaves the subscription permanently
  # unresolvable, and nothing downstream says so: the CSV loop below only
  # reports "can't get the CSV yet" for its full 30 minutes and then dies with
  # no CSV to describe. Fail here, where the reason is still on screen. The
  # per-minor nightly catalogs lag their OCP branch, so this is the first thing
  # to break when a lane moves to a new one.
  echo "Waiting for CatalogSource ${CNV_PRERELEASE_CATALOG_NAME} to serve ${image}"
  for _ in $(seq 60); do
    catalog_state="$(oc get catalogsource "${CNV_PRERELEASE_CATALOG_NAME}" -n openshift-marketplace \
      -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)"
    if [[ "${catalog_state}" == "READY" ]]; then
      break
    fi
    sleep 10
  done
  if [[ "${catalog_state}" != "READY" ]]; then
    echo "Error: CatalogSource ${CNV_PRERELEASE_CATALOG_NAME} never became READY (last state: '${catalog_state:-<none>}')"
    oc get catalogsource "${CNV_PRERELEASE_CATALOG_NAME}" -n openshift-marketplace -o yaml || true
    oc get pods -n openshift-marketplace -l "olm.catalogSource=${CNV_PRERELEASE_CATALOG_NAME}" -o wide || true
    oc describe pods -n openshift-marketplace -l "olm.catalogSource=${CNV_PRERELEASE_CATALOG_NAME}" || true
    # A caller that can fall back subscribes from another catalog, so do not
    # leave a broken one behind for OLM to keep retrying.
    oc delete catalogsource "${CNV_PRERELEASE_CATALOG_NAME}" -n openshift-marketplace --ignore-not-found || true
    return 1
  fi

  # READY only says the gRPC endpoint answers; OLM still has to turn its
  # contents into PackageManifests, and the Subscription cannot resolve until
  # it has.
  echo "Waiting for the kubevirt-hyperconverged package to appear in ${CNV_PRERELEASE_CATALOG_NAME}"
  for i in $(seq 60); do
    if cnv_package_present "${CNV_PRERELEASE_CATALOG_NAME}"; then
      echo "kubevirt-hyperconverged package found in ${CNV_PRERELEASE_CATALOG_NAME}"
      return 0
    fi
    echo "Try ${i}/60: kubevirt-hyperconverged not available yet. Retrying in 10s"
    sleep 10
  done
  echo "Error: catalog ${CNV_PRERELEASE_CATALOG_NAME} serves ${image} but never published a kubevirt-hyperconverged package"
  oc get packagemanifest -n openshift-marketplace -l "catalog=${CNV_PRERELEASE_CATALOG_NAME}" || true
  oc get catalogsource "${CNV_PRERELEASE_CATALOG_NAME}" -n openshift-marketplace -o yaml || true
  oc delete catalogsource "${CNV_PRERELEASE_CATALOG_NAME}" -n openshift-marketplace --ignore-not-found || true
  return 1
}

# Get yq tool
YQ="/tmp/yq"
curl -L -o ${YQ} https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64
chmod +x ${YQ}

# Dynamically get CNV catalog image and channel that were provided to the job via gangway API
CNV_PRERELEASE_CATALOG_IMAGE=$(curl -s https://prow.ci.openshift.org/prowjob?prowjob="${PROW_JOB_ID}" |\
  ${YQ} e '.spec.pod_spec.containers[0].env[] | select(.name == "CNV_PRERELEASE_CATALOG_IMAGE") | .value')
CNV_SUBSCRIPTION_CHANNEL=$(curl -s https://prow.ci.openshift.org/prowjob?prowjob="${PROW_JOB_ID}" |\
  ${YQ} e '.spec.pod_spec.containers[0].env[] | select(.name == "CNV_CHANNEL") | .value')

# The kubevirt tests require wildcard routes to be allowed
oc patch ingresscontroller -n openshift-ingress-operator default --type=json -p '[{ "op": "add", "path": "/spec/routeAdmission", "value": {wildcardPolicy: "WildcardsAllowed"}}]'

# Make the masters schedulable so we have more capacity to run VMs
CONTROL_PLANE_TOPOLOGY=$(oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}')
if [[ ${CONTROL_PLANE_TOPOLOGY} != "External" ]]
then
  oc patch scheduler cluster --type=json -p '[{ "op": "replace", "path": "/spec/mastersSchedulable", "value": true }]'
fi

# In case of nested-mgmt topology where there's only one worker node, we need to label it as a master
# in order to get some kubevirt components to be scheduled. This is needed since CNV 4.17.0+
if [[ $(oc get nodes --no-headers | wc -l) -eq 1 ]]
then
	NODENAME=$(oc get nodes -o jsonpath='{.items[].metadata.name}')
	oc label node ${NODENAME} node-role.kubernetes.io/control-plane=
fi

# Pick the catalog to subscribe from, then the channel to ask it for, instead of
# assuming both. Every catalog here is keyed to the OpenShift minor, and a minor
# reaches CI before either catalog is published for it, so each mode names a
# preference and what to do when it is not there:
#
#   redhat-operators               the released operator, falling back to the
#                                  pre-release catalog when this version has no
#                                  released CNV yet
#   cnv-prerelease-catalog-source  the pre-release build, or fail
#   auto                           the pre-release build for this version if it
#                                  exists, otherwise the newest CNV the cluster's
#                                  own catalog still carries, which is the
#                                  previous version
#
# auto is the mode with no version in it, so a lane set to it keeps working
# across a branch cut without anyone editing the config, and returns to this
# version's build on its own once that is published.
CNV_CATALOG_SOURCE=""
CNV_PREFERRED_CHANNEL=""

case "${CNV_SUBSCRIPTION_SOURCE}" in
redhat-operators)
  echo "Checking whether the redhat-operators catalog carries kubevirt-hyperconverged"
  if default_catalog_has_cnv redhat-operators
  then
    select_default_catalog
  elif [ "${CNV_ALLOW_PRERELEASE_FALLBACK}" != "true" ]
  then
    echo "Error: redhat-operators does not carry kubevirt-hyperconverged and CNV_ALLOW_PRERELEASE_FALLBACK is 'false'"
    oc get catalogsource -n openshift-marketplace || true
    oc get packagemanifest -n openshift-marketplace -l "catalog=redhat-operators" || true
    exit 1
  else
    echo "WARNING: this lane asked for redhat-operators, which does not carry kubevirt-hyperconverged on this cluster"
    echo "WARNING: installing a pre-release CNV build instead; this is not the generally available operator"
    select_prerelease_catalog required
  fi
  ;;
cnv-prerelease-catalog-source)
  select_prerelease_catalog required
  ;;
auto)
  if ! select_prerelease_catalog optional
  then
    echo "Falling back to the catalog this cluster ships, which carries the newest CNV released before this OpenShift version"
    if ! default_catalog_has_cnv redhat-operators
    then
      echo "Error: no pre-release CNV catalog for $(ocp_version), and redhat-operators carries no kubevirt-hyperconverged either"
      oc get catalogsource -n openshift-marketplace || true
      exit 1
    fi
    select_default_catalog
  fi
  ;;
esac

CNV_RELEASE_CHANNEL="$(resolve_cnv_channel "${CNV_CATALOG_SOURCE}" "${CNV_PREFERRED_CHANNEL}")"
echo "Subscribing to kubevirt-hyperconverged from catalog ${CNV_CATALOG_SOURCE}, channel ${CNV_RELEASE_CHANNEL}"

oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-cnv
EOF

CILIUM_AAQ_POLICY="${SHARED_DIR}/cilium-network-policy-aaq-allow-kube-apiserver.yaml"
if [[ -f "${CILIUM_AAQ_POLICY}" ]]; then
  oc apply -f "${CILIUM_AAQ_POLICY}"
fi

oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-cnv-group
  namespace: openshift-cnv
spec:
  targetNamespaces:
  - openshift-cnv
EOF

cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  labels:
    operators.coreos.com/kubevirt-hyperconverged.openshift-cnv: ''
  name: kubevirt-hyperconverged
  namespace: openshift-cnv
spec:
  channel: ${CNV_RELEASE_CHANNEL}
  installPlanApproval: Automatic
  name: kubevirt-hyperconverged
  source: ${CNV_CATALOG_SOURCE}
  sourceNamespace: openshift-marketplace
EOF

sleep 30

RETRIES=30
CSV=
for i in $(seq ${RETRIES}); do
  if [[ -z ${CSV} ]]; then
    CSV=$(oc get subscription -n openshift-cnv kubevirt-hyperconverged -o jsonpath='{.status.installedCSV}')
  fi
  if [[ -z ${CSV} ]]; then
    echo "Try ${i}/${RETRIES}: can't get the CSV yet. Checking again in 30 seconds"
    sleep 30
  fi
  if [[ $(oc get csv -n openshift-cnv ${CSV} -o jsonpath='{.status.phase}') == "Succeeded" ]]; then
    echo "CNV is deployed"
    break
  else
    echo "Try ${i}/${RETRIES}: CNV is not deployed yet. Checking again in 30 seconds"
    sleep 30
  fi
done

if [[ $(oc get csv -n openshift-cnv ${CSV} -o jsonpath='{.status.phase}') != "Succeeded" ]]; then
  echo "Error: Failed to deploy CNV"
  # Resource names are case sensitive, so the uppercase "CSV" this used to pass
  # to oc was not a type it knows: under set -e the first call aborted the block
  # and no diagnostics were printed at all. An empty CSV also means the
  # subscription never resolved, in which case the objects worth dumping are the
  # subscription and the catalog behind it rather than a CSV never created.
  if [[ -n "${CSV}" ]]; then
    echo "CSV ${CSV} YAML"
    oc get csv "${CSV}" -n openshift-cnv -o yaml || true
    echo
    echo "CSV ${CSV} describe"
    oc describe csv "${CSV}" -n openshift-cnv || true
  else
    echo "Subscription kubevirt-hyperconverged never reported an installedCSV"
    oc get subscription kubevirt-hyperconverged -n openshift-cnv -o yaml || true
    oc get installplan -n openshift-cnv || true
    oc get csv -n openshift-cnv || true
    oc get catalogsource -n openshift-marketplace || true
    oc get catalogsource "${CNV_CATALOG_SOURCE}" -n openshift-marketplace -o yaml || true
    oc get packagemanifest -n openshift-marketplace -l "catalog=${CNV_CATALOG_SOURCE}" || true
    oc get pods -n openshift-marketplace -o wide || true
  fi
  exit 1
fi

# Deploy HyperConverged custom resource to complete kubevirt's installation
oc create -f - <<EOF
apiVersion: hco.kubevirt.io/v1beta1
kind: HyperConverged
metadata:
  name: kubevirt-hyperconverged
  namespace: openshift-cnv
spec:
  featureGates:
    enableCommonBootImageImport: false
  logVerbosityConfig:
    kubevirt:
      virtLauncher: 8
      virtHandler: 8
      virtController: 8
      virtApi: 8
      virtOperator: 8
  resourceRequirements:
    storageWorkloads:
      limits:
        memory: 4Gi
        cpu: "2"
      requests:
        memory: 1Gi
        cpu: "500m"
EOF

oc wait hyperconverged -n openshift-cnv kubevirt-hyperconverged --for=condition=Available --timeout=45m

# CNV is installed, but the MachineConfig rollout it triggers may still be in
# flight. Do not let the step report success until the management nodes are back.
# A hosted management cluster has no MachineConfigPools to wait for.
if [[ ${CONTROL_PLANE_TOPOLOGY} != "External" ]]
then
  wait_for_management_nodes
fi

# CDI auto-detects only volumeMode=Block for gp3-csi in its StorageProfile, and a
# DataVolume that asks for Filesystem without naming its access modes then has
# nothing to take them from and never binds. Advertise Filesystem as well so such
# a DataVolume can bind, but keep Block first: CDI picks the first claimPropertySet
# for a DataVolume that names no volumeMode at all, and on gp3-csi a Filesystem
# root disk is an image file that CDI sizes to the free space of the PVC's
# filesystem and KubeVirt resizes again on every start of the domain. A guest that
# reboots out of its Ignition first boot then comes back to a smaller disk than the
# GPT that first boot grew to the end of, and drops into the dracut emergency shell.
if oc get storageprofile gp3-csi &>/dev/null; then
  echo "Patching gp3-csi StorageProfile to also advertise Filesystem volumeMode"
  oc patch storageprofile gp3-csi --type=merge -p \
    '{"spec":{"claimPropertySets":[{"accessModes":["ReadWriteOnce"],"volumeMode":"Block"},{"accessModes":["ReadWriteOnce"],"volumeMode":"Filesystem"}]}}'
fi

echo "Installing VM console logger in order to aid debugging potential VM boot issues"
oc apply -f https://raw.githubusercontent.com/davidvossel/kubevirt-console-debugger/main/kubevirt-console-logger.yaml


if [ "$(oc get infrastructure cluster -o=jsonpath='{.status.platformStatus.type}')" == "Azure" ];
then
  # Pin cpuModel to Broadwell in case of Azure cluster, to avoid discrepancies between the cluster nodes
  PATCH_COMMAND="oc patch hco kubevirt-hyperconverged -n openshift-cnv --type=json -p='[{\"op\": \"add\", \"path\": \"/spec/defaultCPUModel\", \"value\": \"Broadwell\"}]'"
  MAX_RETRIES=5
  for ((i=1; i<=MAX_RETRIES; i++)); do
    echo "Attempt $i of $MAX_RETRIES..."
    if eval $PATCH_COMMAND; then
      echo "Patch succeeded."
      exit 0
    else
      echo "Patch failed. Retrying in 2 seconds..."
      sleep 2
    fi
  done

  echo "Patch failed after $MAX_RETRIES attempts."
  exit 1
fi
