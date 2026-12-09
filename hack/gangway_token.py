#!/usr/bin/env python3
import argparse
import os
from datetime import datetime, timezone

def build_yaml(group_name: str) -> str:
    secret_name = f"api-token-secret-{datetime.now(timezone.utc):%d-%m-%Y}"
    return f"""apiVersion: v1
kind: Namespace
metadata:
  labels:
    ci.openshift.io/gitops-managed: 'true'
  name: {group_name}
  annotations:
    argocd.argoproj.io/sync-options: Prune=false,Delete=confirm
    openshift.io/description: Service Accounts for {group_name}
    openshift.io/display-name: {group_name} CI
---
apiVersion: v1
kind: ServiceAccount
metadata:
  labels:
    ci.openshift.io/gitops-managed: 'true'
  name: periodic-job-bot
  namespace: {group_name}
---
apiVersion: v1
kind: Secret
metadata:
  labels:
    ci.openshift.io/gitops-managed: 'true'
  name: {secret_name}
  namespace: {group_name}
  annotations:
    kubernetes.io/service-account.name: periodic-job-bot
type: kubernetes.io/service-account-token
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  labels:
    ci.openshift.io/gitops-managed: 'true'
  name: secret-owner
  namespace: {group_name}
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    resourceNames: ["{secret_name}"]
    verbs:
      - get
      - create
      - update
      - patch
      - delete
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  labels:
    ci.openshift.io/gitops-managed: 'true'
  name: secret-owner-{group_name}
  namespace: {group_name}
subjects:
  - kind: Group
    apiGroup: rbac.authorization.k8s.io
    name: {group_name}
roleRef:
  kind: Role
  apiGroup: rbac.authorization.k8s.io
  name: secret-owner
"""

def main():
    parser = argparse.ArgumentParser(description="Generate OpenShift YAML for a new Gangway token owner.")
    parser.add_argument("-g", "--group", dest="group", required=True, help="Name of the group/namespace (e.g. logging-qe)")
    parser.add_argument("-o", "--output", default=None, help="Output file path (defaults to clusters/core-ci/gangway-tokens/{group}/admin_rbac.yaml)")
    args = parser.parse_args()

    group = args.group
    repo_root = os.getcwd()

    if args.output:
        out_path = args.output
    else:
        out_path = os.path.join(repo_root, "clusters", "core-ci", "gangway-tokens", group, "admin_rbac.yaml")

    yaml_content = build_yaml(group)
    os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    try:
        with open(out_path, "x", encoding="utf-8") as f:
            f.write(yaml_content)
    except FileExistsError:
        parser.error(f"{out_path} already exists; edit the existing manifest to rotate its token explicitly")
    print(f"Generated YAML file at: {out_path}")

    gangway_path = os.path.join(repo_root, "clusters", "app.ci", "prow", "03_deployment", "gangway.yaml")
    entry = (
        f"  - kind: ServiceAccount\n"
        f"    namespace: {group}\n"
        f"    name: periodic-job-bot\n"
    )

    if os.path.exists(gangway_path):
        with open(gangway_path, 'r', encoding="utf-8") as gw_file:
            content = gw_file.read()

        if f"namespace: {group}" in content:
            print(f"Entry for namespace '{group}' already exists in: {gangway_path}. Skipping append.")
        else:
            with open(gangway_path, "a", encoding="utf-8") as gw_file:
                gw_file.write(entry)
            print(f"Appended ServiceAccount entry to: {gangway_path}")
    else:
        print(f"Warning: {gangway_path} not found. Skipping append step.")

if __name__ == "__main__":
    main()
