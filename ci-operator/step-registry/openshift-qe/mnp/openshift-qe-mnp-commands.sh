#!/bin/bash
# Proxy settings and Elasticsearch credentials must never be traced.
set +x
set -euo pipefail

if [[ -f "${SHARED_DIR}/proxy-conf.sh" ]]; then
  # shellcheck disable=SC1090
  source "${SHARED_DIR}/proxy-conf.sh"
fi

OVERRIDE_ITERATIONS=${OVERRIDE_ITERATIONS:-80}
VLANS=${VLANS:-8}
NAMESPACES_PER_VLAN=${NAMESPACES_PER_VLAN:-10}
PODS_PER_NAMESPACE=${PODS_PER_NAMESPACE:-8}
NETPOL_PER_NAMESPACE=${NETPOL_PER_NAMESPACE:-10}
for sizing_var in OVERRIDE_ITERATIONS VLANS NAMESPACES_PER_VLAN PODS_PER_NAMESPACE NETPOL_PER_NAMESPACE; do
  if [[ ! ${!sizing_var} =~ ^[1-9][0-9]{0,8}$ ]]; then
    echo "ERROR: ${sizing_var} must be a positive integer with at most nine digits." >&2
    exit 1
  fi
done
if (( VLANS > 255 || OVERRIDE_ITERATIONS > VLANS * NAMESPACES_PER_VLAN )); then
  echo "ERROR: VLANS must not exceed 255 and OVERRIDE_ITERATIONS must not exceed VLANS * NAMESPACES_PER_VLAN." >&2
  exit 1
fi

E2E_VERSION=${E2E_VERSION:-master}
REPO_URL=https://github.com/cloud-bulldozer/e2e-benchmarking.git
if [[ "${E2E_VERSION}" == "default" ]]; then
  E2E_VERSION=$(git --no-pager ls-remote --tags --refs "${REPO_URL}" | awk -F'refs/tags/' '{print $2}' | sort -V | tail -n 1)
  if [[ -z "${E2E_VERSION}" ]]; then
    echo "ERROR: No upstream e2e-benchmarking tags found; set E2E_VERSION to a branch or tag containing the MNP wrapper alias." >&2
    exit 1
  fi
fi

# The ephemeral CI pod owns this directory; preserve any proxy EXIT trap.
WORKDIR=$(mktemp -d /tmp/openshift-qe-mnp.XXXXXX)
mkdir -p "${ARTIFACT_DIR}"
export KUBE_DIR="${WORKDIR}"
git clone --depth 1 --branch "${E2E_VERSION}" "${REPO_URL}" "${WORKDIR}/e2e-benchmarking"
cd "${WORKDIR}/e2e-benchmarking/workloads/kube-burner-ocp-wrapper"

if ! grep -Fq 'multi-network-policy' run.sh; then
  echo "ERROR: The selected upstream e2e-benchmarking run.sh lacks the multi-network-policy alias. Merge the upstream MNP wrapper PR before running this Prow job, then select a branch or tag containing it with E2E_VERSION." >&2
  exit 1
fi

ES_SECRETS_PATH=${ES_SECRETS_PATH:-/secret}
ES_USERNAME=$(cat "${ES_SECRETS_PATH}/username")
ES_PASSWORD=$(cat "${ES_SECRETS_PATH}/password")
ES_HOST=search-ocp-qe-perf-scale-test-elk-hcm7wtsqpxy7xogbu72bor4uve.us-east-1.es.amazonaws.com
if [[ -f "${ES_SECRETS_PATH}/host" ]]; then
  ES_HOST=$(cat "${ES_SECRETS_PATH}/host")
fi
export ES_SERVER="https://${ES_USERNAME}:${ES_PASSWORD}@${ES_HOST}"

KUBE_BURNER_VERSION=${KUBE_BURNER_VERSION:-default}
KUBE_BURNER_URL=${KUBE_BURNER_URL:-}
QPS=${QPS:-20}
BURST=${BURST:-20}
UUID=$(uuidgen)
WORKLOAD=multi-network-policy
ITERATIONS=${OVERRIDE_ITERATIONS}
PROFILE_TYPE=${PROFILE_TYPE:-both}
EXTRA_FLAGS=${EXTRA_FLAGS:-"--timeout=1h"}
EXTRA_FLAGS+=" --vlans=${VLANS} --namespaces-per-vlan=${NAMESPACES_PER_VLAN}"
EXTRA_FLAGS+=" --pods-per-namespace=${PODS_PER_NAMESPACE} --netpol-per-namespace=${NETPOL_PER_NAMESPACE}"
EXTRA_FLAGS+=" --local-pods=1 --pod-selectors=1 --remotes-namespaces=1 --remotes-pods=1"
EXTRA_FLAGS+=" --single-ports=1 --port-ranges=0 --cidrs=0"
EXTRA_FLAGS+=" --gc-metrics=false --profile-type=${PROFILE_TYPE} --local-indexing"
export KUBE_BURNER_VERSION KUBE_BURNER_URL QPS BURST UUID WORKLOAD ITERATIONS EXTRA_FLAGS

RUN_EXIT_CODE=0
./run.sh || RUN_EXIT_CODE=$?

# Keep partial metrics on failures without copying kubeconfigs or environment files.
ARCHIVE_EXIT_CODE=0
if [[ -d "collected-metrics-${UUID}" ]]; then
  cp -r "collected-metrics-${UUID}" "${ARTIFACT_DIR}/" || ARCHIVE_EXIT_CODE=$?
else
  echo "WARNING: No collected-metrics-${UUID} directory was produced." >&2
fi
if [[ -f "kube-burner-ocp-${UUID}.log" ]]; then
  cp "kube-burner-ocp-${UUID}.log" "${ARTIFACT_DIR}/" || ARCHIVE_EXIT_CODE=$?
fi

if (( RUN_EXIT_CODE != 0 )); then
  exit "${RUN_EXIT_CODE}"
fi
exit "${ARCHIVE_EXIT_CODE}"
