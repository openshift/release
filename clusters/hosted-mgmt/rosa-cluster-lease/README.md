# ROSA Cluster Lease

This namespace manages pre-provisioned ROSA clusters for operator e2e testing.

**This is NOT a Hive ClusterPool.** ROSA clusters are provisioned through OCM
(not the OpenShift installer), so Hive ClusterPool CRDs cannot be used. Instead,
this uses ConfigMaps as lightweight state tracking for lease management.

## How it works

- Each ROSA cluster is represented by a ConfigMap with labels for type, env,
  region, version, and availability status
- Prow jobs claim clusters via optimistic concurrency (CAS with `oc replace`)
- A periodic controller provisions, health checks, and replaces clusters
- Stale leases from crashed jobs are automatically recovered

## ConfigMap labels

- `rosa-cluster-lease/managed: "true"` - managed by the controller
- `rosa-cluster-lease/status` - `available`, `in-use`, `provisioning`, `maintenance`, `error`
- `rosa-cluster-lease/type` - cluster type (e.g., `classic-sts`)
- `rosa-cluster-lease/env` - OCM environment (`staging`, `integration`)
- `rosa-cluster-lease/region` - AWS region
- `rosa-cluster-lease/version` - OCP minor version (e.g., `4.22`)

## Metrics

A namespace-scoped `kube-state-metrics` deployment watches only ConfigMaps in
this namespace and exposes the allowlisted lease labels through
`kube_configmap_labels`. The hosted-mgmt platform Prometheus scrapes that
metric every 30 seconds and provides the historical time series. Lease
ConfigMaps remain the only source of truth and do not store metric history.

Kubernetes label names are converted to Prometheus label names. For example,
`rosa-cluster-lease/status` becomes
`label_rosa_cluster_lease_status`. Queries must select
`label_rosa_cluster_lease_managed="true"` to exclude the configuration
ConfigMap and other non-inventory ConfigMaps in the namespace.

For example:

```promql
# Current number of clusters in use
count by (
  label_rosa_cluster_lease_type,
  label_rosa_cluster_lease_env
) (
  kube_configmap_labels{
    namespace="rosa-cluster-lease",
    label_rosa_cluster_lease_managed="true",
    label_rosa_cluster_lease_status="in-use"
  }
)

# Average concurrent usage during the last 24 hours
avg_over_time((
  count by (
    label_rosa_cluster_lease_type,
    label_rosa_cluster_lease_env
  ) (
    kube_configmap_labels{
      namespace="rosa-cluster-lease",
      label_rosa_cluster_lease_managed="true",
      label_rosa_cluster_lease_status="in-use"
    }
  )
  or
  0 * count by (
    label_rosa_cluster_lease_type,
    label_rosa_cluster_lease_env
  ) (
    kube_configmap_labels{
      namespace="rosa-cluster-lease",
      label_rosa_cluster_lease_managed="true"
    }
  )
)[24h:30s])

# Maximum concurrent usage during the last 24 hours
max_over_time((
  count by (
    label_rosa_cluster_lease_type,
    label_rosa_cluster_lease_env
  ) (
    kube_configmap_labels{
      namespace="rosa-cluster-lease",
      label_rosa_cluster_lease_managed="true",
      label_rosa_cluster_lease_status="in-use"
    }
  )
  or
  0 * count by (
    label_rosa_cluster_lease_type,
    label_rosa_cluster_lease_env
  ) (
    kube_configmap_labels{
      namespace="rosa-cluster-lease",
      label_rosa_cluster_lease_managed="true"
    }
  )
)[24h:30s])

# Number of distinct clusters used during the last 24 hours
count by (
  label_rosa_cluster_lease_type,
  label_rosa_cluster_lease_env
) (
  max_over_time(kube_configmap_labels{
    namespace="rosa-cluster-lease",
    label_rosa_cluster_lease_managed="true",
    label_rosa_cluster_lease_status="in-use"
  }[24h])
)
```

These metrics describe inventory occupancy. Checkout demand metrics such as
waiters, wait duration, and timeouts require separate instrumentation in the
checkout path.

## Step registry refs

- `rosa-cluster-lease-checkout` - claim a cluster for testing
- `rosa-cluster-lease-checkin` - return a cluster after testing
- `rosa-cluster-lease-health` - periodic health check
- `rosa-cluster-lease-controller` - full lifecycle controller
- `rosa-cluster-lease-e2e-workflow` - operator e2e workflow using leased clusters

## Jira

- [ROSAENG-59268](https://redhat.atlassian.net/browse/ROSAENG-59268)
