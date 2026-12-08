#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail
set -x

# Make the masters schedulable so we have more capacity to run ODF and VMs
CONTROL_PLANE_TOPOLOGY=$(oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}')
if [[ ${CONTROL_PLANE_TOPOLOGY} != "External" ]]
then
  oc patch scheduler cluster --type=json -p '[{ "op": "replace", "path": "/spec/mastersSchedulable", "value": true }]'
fi

echo "Preparing nodes"
oc label nodes node-role.kubernetes.io/worker='' --selector='node-role.kubernetes.io/control-plane' --overwrite
oc label nodes cluster.ocs.openshift.io/openshift-storage='' --selector='node-role.kubernetes.io/worker' --overwrite

oc apply -f - <<EOF
apiVersion: local.storage.openshift.io/v1
kind: LocalVolume
metadata:
  name: local-block
  namespace: openshift-local-storage
spec:
  nodeSelector:
    nodeSelectorTerms:
    - matchExpressions:
        - key: cluster.ocs.openshift.io/openshift-storage
          operator: In
          values:
          - ""
  storageClassDevices:
    - storageClassName: localblock
      volumeMode: Block
      devicePaths:
        - /dev/vda
EOF

oc wait LocalVolume/local-block -n openshift-local-storage --for=condition=Available --timeout=15m

oc apply -f - <<EOF
apiVersion: ocs.openshift.io/v1
kind: StorageCluster
metadata:
 name: ocs-storagecluster
 namespace: openshift-storage
spec:
 manageNodes: false
 monDataDirHostPath: /var/lib/rook
 # ODF replaces the whole resources block of a daemon when either requests or
 # limits is set instead of merging per field, so CPU and memory must both be
 # listed explicitly. Memory matches the balanced-profile defaults (identical
 # across ODF 4.18-4.22); CPU keeps the newer ODF limits with zeroed requests.
 resources:
   mon:
     requests:
       cpu: "0"
       memory: 2Gi
     limits:
       cpu: 999m
       memory: 2Gi
   mgr:
     requests:
       cpu: "0"
       memory: 1.5Gi
     limits:
       cpu: 1999m
       memory: 3Gi
 storageDeviceSets:
 - count: 3
   dataPVCTemplate:
     spec:
       accessModes:
       - ReadWriteOnce
       resources:
         requests:
           storage: "1"
       storageClassName: localblock
       volumeMode: Block
   name: ocs-deviceset
   placement: {}
   portable: false
   replica: 1
   resources:
     requests:
       cpu: "0"
       memory: 5Gi
     limits:
       cpu: 1999m
       memory: 5Gi
EOF

oc wait StorageCluster/ocs-storagecluster -n openshift-storage --for=condition=Available --timeout=30m

# Setting ocs-storagecluster-ceph-rbd the default storage class
for item in $(oc get sc --no-headers | awk '{print $1}'); do
	oc annotate --overwrite sc "$item" storageclass.kubernetes.io/is-default-class='false'
done
oc annotate --overwrite sc ocs-storagecluster-ceph-rbd storageclass.kubernetes.io/is-default-class='true'
echo "ocs-storagecluster-ceph-rbd is set as default storage class"
