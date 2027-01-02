# ROSA Cluster Lease

This namespace manages pre-provisioned ROSA clusters for operator e2e testing.

**This is NOT a Hive ClusterPool.** ROSA clusters are provisioned through OCM
(not the OpenShift installer), so Hive ClusterPool CRDs cannot be used. Instead,
this uses ConfigMaps as lightweight state tracking for lease management.

## How it works

- Each ROSA cluster is represented by a ConfigMap with labels for type, env,
  region, version, and availability status
- Prow jobs claim clusters via optimistic concurrency (CAS with `oc replace`)
- A periodic controller is the single owner of lease status: it provisions,
  health checks, replaces, scales, and recovers stale leases from crashed jobs
- A separate periodic health job is report-only: it observes and records
  diagnostics but never mutates a lease, so it cannot race the controller

## ConfigMap labels

- `rosa-cluster-lease/managed: "true"` - managed by the controller
- `rosa-cluster-lease/status` - `available`, `in-use`, `provisioning`, `maintenance`, `error`
- `rosa-cluster-lease/type` - cluster type (e.g., `classic-sts`)
- `rosa-cluster-lease/env` - OCM environment (`staging`, `integration`)
- `rosa-cluster-lease/region` - cloud provider region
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

## Capacity mode

The controller supports static and autoscaled capacity. The
`autoscaling-enabled` flag in `rosa-cluster-lease-config` selects the mode and
can be overridden for one controller run with `AUTOSCALING_ENABLED`.

- Static mode reads the explicit `desired-clusters` list from
  `rosa-cluster-lease-config`.
- Autoscaling mode reads pool policies from
  `rosa-cluster-lease-autoscaling-config`. Each policy is keyed by cluster
  `type` and OCM `env` and defines a deterministic name prefix, cluster
  settings, minimum and maximum replicas, scale-up and scale-down utilization
  thresholds, and observation windows.

The controller queries the hosted-mgmt Thanos API for the peak percentage of
usable clusters that were in use during each observation window. It changes a
pool by at most one cluster per reconciliation, except when bootstrapping a
pool to its minimum. It waits for provisioning to settle before making another
utilization-based decision, and decommissioning continues to wait until a
cluster is no longer in use. Scale-down never retires the last usable member,
even when maintenance or error members satisfy the numeric minimum. A pool with
no usable capacity holds its current size so health reconciliation can recover
it, unless it is below its configured minimum, in which case the controller
bootstraps it to that minimum.

The metrics the Grafana dashboard tracks and the metrics the scale decision
consumes are the same series, but a metrics outage only degrades the decision —
it never aborts the reconcile. At the start of each autoscaling run the
controller probes whether the lease label series are queryable. When they are
not (Thanos unreachable, or the kube-state-metrics label allowlist missing),
scale-up falls back to the instantaneous utilization computed from the live
lease ConfigMaps, while scale-down fails closed and holds, since it destroys
real clusters. The scale decision is also made only after health, refresh, and
replacement have reconciled cluster statuses for the run, so usable capacity is
counted on a post-reconciliation snapshot rather than a pre-reconciliation one.
Retirement of a cluster that is no longer desired is serialized against a
concurrent checkout by a single compare-and-swap (`available` -> `retiring`); a
pre-acquisition pool recount keeps sequential retirements in one run from
dropping a pool below its minimum.

Every controller run writes a per-`(type, env)` summary of current lease status
counts to the controller log and `controller-report.txt`, regardless of whether
static or autoscaled capacity is enabled. Use the global `DRY_RUN=true` flag
when no controller mutations should be made.

## Step registry refs

- `rosa-cluster-lease-checkout` - claim a cluster for testing
- `rosa-cluster-lease-checkin` - return a cluster after testing
- `rosa-cluster-lease-health` - periodic report-only health check (controller owns status)
- `rosa-cluster-lease-controller` - full lifecycle controller
- `rosa-cluster-lease-e2e-workflow` - operator e2e workflow using leased clusters

## Jira

- [ROSAENG-59268](https://redhat.atlassian.net/browse/ROSAENG-59268)
