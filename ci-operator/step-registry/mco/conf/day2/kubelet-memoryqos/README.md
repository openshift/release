# mco-conf-day2-kubelet-memoryqos

Enables kubelet MemoryQoS **tiered memory reservation** on control-plane
nodes by dropping a `KubeletConfiguration` fragment into
`/etc/openshift/kubelet.conf.d/80-memory-qos.conf`:

```yaml
memoryReservationPolicy: TieredReservation
```

Since kubelet 1.37 (OCP 5.1/5.2 payloads) the `MemoryQoS` feature gate is
Beta and enabled by default, but the default `memoryReservationPolicy`
(`None`) writes nothing. `TieredReservation` makes kubelet set:

* `memory.low` on the `kubepods-burstable.slice` QoS cgroup equal to the
  sum of the pod memory requests in that tier
* `memory.min` on Guaranteed pods' cgroups

`memoryThrottlingFactor` stays `null`, so **no `memory.high` is ever
written** — pods without limits remain uncapped, which is a requirement
for etcd (a `memory.max`/`memory.high` on etcd risks an OOM kill of the
quorum member).

## Why

The perfscale etcd WAL fsync investigations showed etcd's page cache
(bolt DB + WAL) being reclaimed under node memory pressure, stalling
fsyncs. Tiered reservation protects the whole Burstable tier — etcd,
kube-apiserver and the other control-plane pods — from node-level
reclaim and BestEffort churn.

## Caveats

* **Tier-level, not per-pod**: memory pages inside the Burstable tier
  still compete with each other (the kernel still prefers file pages
  over anonymous ones under pressure), so etcd's bolt pages remain
  exposed to in-tier reclaim against, e.g., a growing kube-apiserver
  heap. It complements per-pod floors (`memory.min`/`memory.low` written
  node-side) rather than replacing them.
* Node-wide by design (upstream kubernetes/kubernetes#140246): every
  Burstable pod on the node gets the tier protection; there is no
  per-pod opt-in.
* The MachineConfig triggers one rolling reboot per master (kubelet
  configuration change).

## Delivery

The drop-in directory (`--config-dir=/etc/openshift/kubelet.conf.d`,
GA since k8s 1.35) merges fragments into the MCO-rendered base config;
maps (like `featureGates`) merge rather than replace, so the OpenShift
gate set is preserved. The step verifies both the effective
`memoryReservationPolicy` through each node's `/configz` and a non-zero
`memory.low` on the Burstable slice of every master, then writes a junit.
