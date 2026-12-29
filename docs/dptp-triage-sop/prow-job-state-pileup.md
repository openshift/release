# Prow Job State Pileup

## Alert binding

| Field | Value |
|-------|-------|
| **Alerts** | `TriggeredProwJobsPileup`, `SchedulingProwJobsPileup`, `Controller backlog is not being drained` |
| **Cluster** | `core-ci` |
| **Rules** | [`ci-alerts_prometheusrule.yaml`](../../clusters/core-ci/openshift-user-workload-monitoring/mixins/prometheus_out/ci-alerts_prometheusrule.yaml) — `prow` group; definitions in [`prow_alerts.libsonnet`](../../clusters/core-ci/openshift-user-workload-monitoring/mixins/_prometheus/prow_alerts.libsonnet) |
| **Pileup thresholds** | More than **450 triggered** or **300 scheduling** jobs continuously for **5 minutes**. |
| **Severity** | Triggered pileup and controller backlog are **critical**. Scheduling pileup is a **warning**. |
| **Related** | Build farm Pending / pressure — [`build-farm-scheduling-pressure.md`](build-farm-scheduling-pressure.md). |

## What “pileup” means

**`triggered`**: jobs accepted by Prow but not yet running—often backlog before scheduling assigns a cluster.

**`scheduling`**: jobs assigned/placed into scheduling state but not yet fully running pods—often overlaps with build-farm capacity / plank concurrency pressure.

## Prerequisites

- **`oc`** access to **`core-ci`** for the Prow Deployments in namespace **`ci`**.
- Access to Grafana Explore in **`ci-monitoring`** on **`core-ci`**.

## Diagnose on-cluster (`core-ci`)

### 1) Controller health and recent restarts

```bash
CTX=core-ci

oc --context "$CTX" get deploy -n ci prow-controller-manager sinker deck tide horologium
oc --context "$CTX" get pods -n ci -l 'app=prow,component=prow-controller-manager' -o wide
oc --context "$CTX" logs -n ci deploy/prow-controller-manager --tail=200 \
  | grep -iE 'error|fail|backoff' || true
```

### 2) Workqueue depth

In Grafana Explore, use the **`thanos-query`** data source for the metrics evaluated by the **`ci-metrics`** Thanos Ruler. See the [data source configuration](../../clusters/core-ci/ci-monitoring/grafana.yaml).

**Query** `workqueue_depth{job=~"crier|prow-controller-manager",clusterName="core-ci",namespace="ci",name=~"crier.*|plank"}`

The alert fires when workqueue depth stays above 80 for 20 minutes and the rolling 20-minute peak stays above 100 for the same interval.

For a queue named **`plank`**, use the **`prow-controller-manager`** logs from step 1. Plank runs inside that Deployment. For a queue named **`crier.*`**, use the **`crier`** Deployment logs. See [`prow-controller-manager.yaml`](../../clusters/core-ci/prow/03_deployment/prow-controller-manager.yaml) and [`crier.yaml`](../../clusters/core-ci/prow/03_deployment/crier.yaml).

Gather both controllers' logs from the same window.

### 3) Count triggered vs scheduling jobs (Prometheus)

Run these queries against **`thanos-query`** in Grafana Explore.

```promql
sum(prowjobs{job="prow-controller-manager", clusterName="core-ci", namespace="ci", state="triggered"})
sum(prowjobs{job="prow-controller-manager", clusterName="core-ci", namespace="ci", state="scheduling"})
```

Confirm values breach rule thresholds above during the incident window.

### 4) Pending / unscheduled jobs (symptom → build farms)

If **`scheduling`** dominates, follow [`build-farm-scheduling-pressure.md`](build-farm-scheduling-pressure.md) **per build cluster**—Pending pods in **`ci`** namespace drive plank slots.

### 5) GitHub / hook saturation (when `triggered` grows)

If **`hook-apps`** or **`ghproxy`** incidents coincide, check:

```bash
oc --context "$CTX" get pods -n ci -l 'component in (hook-apps,ghproxy)' -o wide
oc --context "$CTX" logs -n ci deploy/hook-apps --tail=150
oc --context "$CTX" logs -n ci deploy/ghproxy --tail=150
```

Cross-reference [`ghproxy-too-many-pending-alerts.md`](ghproxy-too-many-pending-alerts.md).

## Configuration knobs (read-only triage first)

- **`max_concurrency`** (global running job cap): [`core-services/prow/02_config/_config.yaml`](https://github.com/openshift/release/blob/main/core-services/prow/02_config/_config.yaml).
- **Per-repo burst limits** live under same Prow config tree—coordinate changes via **`openshift/release`** PR; do **not** hot-edit production without process.

## Fix patterns

1. **Build farm capacity**: relieve Pending / node pressure (autoscaler, MachineSets) per build-farm SOP.
2. **Stuck controller**: capture logs from the Deployment that owns the stuck queue and restart only after two operators agree. For a `plank` queue, use `prow-controller-manager`:

   ```bash
   oc --context "$CTX" rollout restart deploy/prow-controller-manager -n ci
   oc --context "$CTX" rollout status deploy/prow-controller-manager -n ci
   ```

   For a `crier.*` queue, use `crier` with the same log capture and approval:

   ```bash
   oc --context "$CTX" rollout restart deploy/crier -n ci
   oc --context "$CTX" rollout status deploy/crier -n ci
   ```

3. **External dependency** (GitHub outage): wait / reduce trigger volume—communicate in **`#ops-testplatform`**.
4. **Bad config change**: revert offending Prow **`ConfigMap`** / **`Horologium`** periodic only via normal GitOps flow.

## Verify

- Grafana: **`triggered`** / **`scheduling`** counts fall below historical baseline and alert clears.
- **`workqueue_depth`** returns to normal.

## Escalation

Sustained pileup with **merge queue impact** → **`@dptp-triage`** with Grafana screenshots + **`oc`** logs bundle (`prow-controller-manager`, `sinker`, build-farm Pending snapshot).
