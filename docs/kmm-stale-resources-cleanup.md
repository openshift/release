# KMM AWS stale-resource cleanup

The `periodic-rh-ecosystem-edge-kmm-stale-resources-cleanup` periodic job runs
at `14:00 UTC`, outside the current KMM schedule. It invokes the existing
`core-services/ipi-deprovision/aws.sh` implementation in KMM-scoped mode and
uses the `aws-edge-infra` AWS credentials plus the hosted-mgmt Hive credential
bundle.

## Safety model

The job protects every `spec.clusterMetadata.infraID` belonging to a
`rh-ecosystem-edge-*` Hive `ClusterDeployment`. It only considers VPCs whose
`Name` tag starts with `rh-ecosystem-edge-` and whose owned Kubernetes cluster
tag is absent from that protected inventory.

An orphan candidate is first marked with:

```text
rh-ecosystem-edge/kmm-cleanup-candidate-at=<UTC timestamp>
```

The same candidate must remain absent from Hive for the configured grace period
(24 hours by default). The initial job configuration is mark-only/audit mode;
it does not delete AWS resources. Deletion requires an explicit configuration
change setting `KMM_CLEANUP_APPLY=true`.

When enabled, the job deletes ELBv2 and Classic Load Balancers in the orphaned
VPC first, then runs `openshift-install destroy cluster` using the orphaned
infra ID. This lets the installer remove the remaining VPC dependencies,
including Elastic IPs, NAT gateways, subnets, route tables, and the VPC itself.

## Required resources and secrets

No new secret value is needed for the first, audit-only version:

1. `cluster-secrets-aws-edge-infra` is the existing AWS credential bundle used
   by KMM. Its AWS identity must be allowed to describe the AWS resources in
   the KMM account and region(s), and to create and delete the candidate marker
   tag (`ec2:CreateTags` and `ec2:DeleteTags`).
2. `hive-hive-credentials` is the existing hosted-mgmt credential bundle. It
   contains the hosted-mgmt `ci/hive` service-account kubeconfig and is already
   distributed to non-application CI clusters.

Before enabling deletion, the AWS identity behind `cluster-secrets-aws-edge-infra`
must additionally allow the ELB delete actions and the EC2 delete/detach/release
actions used by `openshift-install destroy cluster`.

If the job is later changed to submit terminal Hive objects for normal
deprovisioning, it must use a dedicated hosted-mgmt service account rather than
the read-only `hive` bundle. That account will need a separate kubeconfig bundle
and tightly scoped permissions to inspect and delete only
`rh-ecosystem-edge-*` ClusterDeployments. That write path is not enabled here.
