#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail
set -x

if [ ! -f "${SHARED_DIR}/nested_kubeconfig" ]; then
  exit 1
fi
export KUBECONFIG="${SHARED_DIR}/nested_kubeconfig"

wait_for_gpu_package() {
  local deadline=$((SECONDS + 300))
  while (( SECONDS < deadline )); do
    if oc get packagemanifest gpu-operator-certified -n openshift-marketplace --request-timeout=10s >/dev/null; then
      return 0
    fi
    sleep 5
  done
  printf 'Timed out waiting for gpu-operator-certified in openshift-marketplace\n' >&2
  return 1
}

cluster_version=$(oc get clusterversion version -o jsonpath='{.status.desired.version}')
if [[ ! "${cluster_version}" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\. ]]; then
  printf 'Cannot determine the OpenShift major and minor version from %s\n' "${cluster_version}" >&2
  exit 1
fi
major=${BASH_REMATCH[1]}
minor=${BASH_REMATCH[2]}

if ! wait_for_gpu_package; then
  # Follow the same rule as ci-tools. Its GetPreviousVersionSimple helper in pkg/api/version.go
  # uses an explicit override for 5.0 → 4.22
  case "${major}.${minor}" in
    5.0)
      # OpenShift 5.0 follows 4.22 in the supported upgrade path.
      catalog_version=4.22
      ;;
    *.0)
      printf 'No fallback catalog version is defined for OpenShift %s.%s\n' "${major}" "${minor}" >&2
      exit 1
      ;;
    *)
      catalog_version="${major}.$((minor - 1))"
      ;;
  esac

  oc apply -f - <<EOF
kind: CatalogSource
apiVersion: operators.coreos.com/v1alpha1
metadata:
  name: certified-operators-gpu
  namespace: openshift-marketplace
spec:
  displayName: Certified Operators gpu
  image: registry.redhat.io/redhat/certified-operator-index:v${catalog_version}
  priority: -100
  publisher: Red Hat
  sourceType: grpc
  updateStrategy:
    registryPoll:
      interval: 10m0s
EOF
  oc wait catalogsource/certified-operators-gpu -n openshift-marketplace \
    --for='jsonpath={.status.connectionState.lastObservedState}=READY' --timeout=3m
  wait_for_gpu_package
fi

oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: nvidia-gpu-operator
EOF

oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: nvidia-gpu-operator-group
  namespace: nvidia-gpu-operator
spec:
  targetNamespaces:
  - nvidia-gpu-operator
EOF

channel=$(oc get packagemanifest gpu-operator-certified -n openshift-marketplace -ojsonpath='{.status.channels[0].name}')
catalog=$(oc get packagemanifest gpu-operator-certified -n openshift-marketplace -ojsonpath='{.status.catalogSource}')
oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: gpu-operator-certified
  namespace: nvidia-gpu-operator
spec:
  channel: ${channel}
  installPlanApproval: Automatic
  name: gpu-operator-certified
  source: ${catalog}
  sourceNamespace: openshift-marketplace
EOF

CSVName=""
for ((i=1; i<=60; i++)); do
  output=$(oc get sub gpu-operator-certified -n nvidia-gpu-operator -o jsonpath='{.status.currentCSV}' >> /dev/null && echo "exists" || echo "not found")
  if [ "$output" != "exists" ]; then
    sleep 2
    continue
  fi
  CSVName=$(oc get sub gpu-operator-certified -n nvidia-gpu-operator -o jsonpath='{.status.currentCSV}')
  if [ "$CSVName" != "" ]; then
    break
  fi
  sleep 10
done

_apiReady=0
echo "* Using CSV: ${CSVName}"
for ((i=1; i<=20; i++)); do
  sleep 30
  output=$(oc get csv -n nvidia-gpu-operator $CSVName -o jsonpath='{.status.phase}' >> /dev/null && echo "exists" || echo "not found")
  if [ "$output" != "exists" ]; then
    continue
  fi
  phase=$(oc get csv -n nvidia-gpu-operator $CSVName -o jsonpath='{.status.phase}')
  if [ "$phase" == "Succeeded" ]; then
    _apiReady=1
    break
  fi
  echo "Waiting for CSV to be ready"
done

if [ $_apiReady -eq 0 ]; then
  echo "nvidia-gpu-operator subscription could not install in the allotted time."
  exit 1
fi
echo "nvidia-gpu-operator installed successfully"

dcgm_image=nvcr.io/nvidia/cloud-native/dcgm:3.3.3-1-ubi9
dcgm_tester=dcgmproftester12
oc get csv -n nvidia-gpu-operator $CSVName -o jsonpath='{.metadata.annotations.alm-examples}' | jq '.[0]'  > /tmp/clusterpolicy.json
if (( major >= 5 )); then
  dcgm_image=nvcr.io/nvidia/cloud-native/dcgm:4.7.0-ubi10
  dcgm_tester=dcgmproftester13
  # Select the RHEL 10 driver for OpenShift 5 and later (NVIDIA-1652).
  driver_patch='[
    {"op": "add", "path": "/spec/driver/version", "value": "615.71.10"},
    {"op": "add", "path": "/spec/driver/image", "value": "driver"},
    {"op": "add", "path": "/spec/driver/repository", "value": "nvcr.io/nvidia"}
  ]'
  oc patch --local -f /tmp/clusterpolicy.json --type=json \
    --patch "${driver_patch}" -o json | oc apply -f -
else
  oc apply -f /tmp/clusterpolicy.json
fi

#https://docs.nvidia.com/datacenter/cloud-native/openshift/23.9.2/troubleshooting-gpu-ocp.html#verify-the-nvidia-driver-deployment
oc wait ClusterPolicy --for=condition=Ready --timeout=15m --all

while read -r name _ _ _; do
  gpu_info=$(oc debug node/"${name}" -- chroot /host bash -c 'lspci -nnv' | grep -i nvidia)

  if [[ -z "$gpu_info" ]]; then
    exit 1  # Exit with error if NVIDIA GPU is not found
  fi
done < <(oc get node --no-headers)

oc create namespace cuda-test
IMAGE=$(oc get clusterversion version -ojsonpath='{.status.desired.image}')
TOOLS_IMAGE=$(oc adm release info ${IMAGE} --image-for=tools)
echo "$TOOLS_IMAGE"
cat <<EOF | oc apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: cuda-test-workload
  namespace: cuda-test
spec:
  replicas: 5
  progressDeadlineSeconds: 900
  selector:
    matchLabels:
      app: cuda-test-workload
  template:
    metadata:
      labels:
        app: cuda-test-workload
    spec:
      tolerations:
        - key: nvidia.com/gpu
          operator: Exists
          effect: NoSchedule
      containers:
        - name: ${dcgm_tester}
          image: ${dcgm_image}
          command: ["/bin/sh", "-ec"]
          args:
            - |
              while true; do
                /usr/bin/${dcgm_tester} --no-dcgm-validation -t 1004 -d 300
                touch /tmp/dcgm-ready
                sleep 30
              done
          readinessProbe:
            exec:
              command: ["/bin/sh", "-c", "test -f /tmp/dcgm-ready"]
          resources:
           limits:
              nvidia.com/gpu: 1
EOF
oc rollout status deployment/cuda-test-workload -n cuda-test --timeout=15m
