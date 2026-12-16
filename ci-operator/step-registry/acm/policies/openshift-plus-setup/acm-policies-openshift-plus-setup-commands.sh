#!/bin/bash
set -x
set -o nounset
set -o errexit
set -o pipefail

export KUBECONFIG=${SHARED_DIR}/kubeconfig

# create the policies namespace
oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: policies
EOF

# cd to writeable directory
cd /tmp/

# apply the configure subscription admin policy
# copied from https://github.com/stolostron/policy-collection/blob/main/community/CM-Configuration-Management/policy-configure-subscription-admin-hub.yaml
oc apply -f - <<EOF
apiVersion: policy.open-cluster-management.io/v1
kind: Policy
metadata:
  name: policy-configure-subscription-admin-hub
  namespace: policies
  annotations:
    policy.open-cluster-management.io/standards: NIST SP 800-53
    policy.open-cluster-management.io/categories: CM Configuration Management
    policy.open-cluster-management.io/controls: CM-2 Baseline Configuration
spec:
  remediationAction: enforce
  disabled: false
  policy-templates:
    - objectDefinition:
        apiVersion: policy.open-cluster-management.io/v1
        kind: ConfigurationPolicy
        metadata:
          name: policy-configure-subscription-admin-hub
        spec:
          remediationAction: enforce
          severity: low
          object-templates:
            - complianceType: musthave
              objectDefinition:
                apiVersion: rbac.authorization.k8s.io/v1
                kind: ClusterRole
                metadata:
                  name: open-cluster-management:subscription-admin
                rules:
                - apiGroups:
                  - app.k8s.io
                  resources:
                  - applications
                  verbs:
                  - '*'
                - apiGroups:
                  - apps.open-cluster-management.io
                  resources:
                  - '*'
                  verbs:
                  - '*'
                - apiGroups:
                  - ""
                  resources:
                  - configmaps
                  - secrets
                  - namespaces
                  verbs:
                  - '*'
            - complianceType: musthave
              objectDefinition:
                apiVersion: rbac.authorization.k8s.io/v1
                kind: ClusterRoleBinding
                metadata:
                  name: open-cluster-management:subscription-admin
                roleRef:
                  apiGroup: rbac.authorization.k8s.io
                  kind: ClusterRole
                  name: open-cluster-management:subscription-admin
                subjects:
                - apiGroup: rbac.authorization.k8s.io
                  kind: User
                  name: kube:admin
                - apiGroup: rbac.authorization.k8s.io
                  kind: User
                  name: system:admin
---
apiVersion: policy.open-cluster-management.io/v1
kind: PlacementBinding
metadata:
  name: binding-policy-configure-subscription-admin-hub
  namespace: policies
placementRef:
  name: placement-policy-configure-subscription-admin-hub
  kind: PlacementRule
  apiGroup: apps.open-cluster-management.io
subjects:
- name: policy-configure-subscription-admin-hub
  kind: Policy
  apiGroup: policy.open-cluster-management.io
---
apiVersion: apps.open-cluster-management.io/v1
kind: PlacementRule
metadata:
  name: placement-policy-configure-subscription-admin-hub
  namespace: policies
spec:
  clusterConditions:
  - status: "True"
    type: ManagedClusterConditionAvailable
  clusterSelector:
    matchExpressions:
      - {key: name, operator: In, values: ["local-cluster"]}
EOF

# apply managedclusterset binding
oc apply -f - <<EOF
apiVersion: cluster.open-cluster-management.io/v1beta2
kind: ManagedClusterSetBinding
metadata:
  name: default
  namespace: policies
spec:
  clusterSet: default
EOF

sleep 60

git clone https://github.com/stolostron/policy-collection.git

# Record the checked-out policy-collection revision so run evidence can
# attribute policy content (the lane consumes this fork's main unpinned;
# deploy.sh publishes a Channel/Subscription against the remote URL, so the
# clone HEAD is the only locally observable revision - the deployed content
# is whatever the remote main resolves at reconciliation time, which can
# differ if main moves in between). INTEROP-9646.
cd policy-collection
echo "POLICY_COLLECTION_CHECKOUT_SHA=$(git rev-parse HEAD)"
echo "POLICY_COLLECTION_ORIGIN=$(git config --get remote.origin.url)"
cd ..

# Workaround for ACM-38256 / INTEROP-9486: fix OCP 5.0 semver handling in machine-sets.yaml
# The check gt $ocpversion.Minor 15 fails on 5.0 (Minor 0). Add Major check so 5.0
# lanes get correct security group and subnet names (-node, -lb, subnet-private).
# Idempotent: only patches if old pattern exists.
if grep -qF 'gt $ocpversion.Minor 15' policy-collection/policygenerator/policy-sets/community/openshift-plus-setup/machine-sets.yaml; then
  sed -i 's/{{- if gt $ocpversion.Minor 15 }}/{{- if or (gt $ocpversion.Major 4) (gt $ocpversion.Minor 15) }}/g' policy-collection/policygenerator/policy-sets/community/openshift-plus-setup/machine-sets.yaml
  echo "Patched machine-sets.yaml for OCP 5.0 semver handling"
fi

cd policy-collection/deploy/
echo 'y' | ./deploy.sh -p policygenerator/policy-sets/community/openshift-plus-setup -n policies -u https://github.com/stolostron/policy-collection.git -a openshift-plus-setup

echo "$(oc get policies -A)"

# wait for storage nodes to be ready
RETRIES=60
for try in $(seq "${RETRIES}"); do
  if [[ $(oc get nodes -l cluster.ocs.openshift.io/openshift-storage= | grep Ready -c) == 6 ]]; then
    echo "storage worker nodes Ready"
    break
  else
    if [ $try == $RETRIES ]; then
      echo "Error storage nodes failed to become Ready."
      exit 1
    fi
    echo "Try ${try}/${RETRIES}: Storage nodes are not ready yet. Checking again in 30 seconds"
    sleep 30
  fi
done
