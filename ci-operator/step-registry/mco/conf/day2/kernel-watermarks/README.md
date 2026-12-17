# mco-conf-day2-kernel-watermarks

Creates a day-2 `MachineConfig` that writes two kernel reclaim tunables to
`/etc/sysctl.d/75-kernel-reclaim-watermarks.conf` on the nodes of the given
MachineConfigPools (default: `master`):

* `vm.watermark_scale_factor` (default `125`, kernel default `10`) — width of
  the gaps between the min/low/high watermarks, expressed as a fraction of
  managed memory (125 → 1.25%). Raising it makes kswapd start reclaiming
  earlier and more gradually.
* `vm.min_free_kbytes` (default `262144` = 256MB, kernel default ~0.4% of RAM,
  e.g. ~66MB on a 16GB node) — the floor of free memory the kernel tries to
  maintain.

With the kernel defaults the whole background-reclaim band on a 16GB node is
roughly 27MB wide, so a transient multi-GB anonymous allocation (kube-apiserver
watch-cache churn, OVS flow churn, etcd operations, …) drops the node straight
through all watermarks into direct reclaim. Direct reclaim in the allocation
and writeback path is what stalls etcd WAL fsyncs (observed: p99 fsync spiking
from ~6ms to 140ms, etcd read-only ranges taking 600ms+, liveness probes
failing) while page-cache thrashing forces major faults. Raising both values
converts that cliff into gradual background reclaim.

The step waits for the target pools to reach `Updated` and then verifies the
values are live on every node of the pools before the job continues.
