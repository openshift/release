# mco-conf-day2-apiserver-gomemlimit

Injects the `GOMEMLIMIT` environment variable into the `kube-apiserver`
container on every control-plane node (default: `4GiB`).

kube-apiserver runs as a Burstable static pod with no memory limit and no
`GOMEMLIMIT`, so its Go heap growth is invisible to node memory pressure.
Perfscale measurements on 16GB masters show a steady-state working set of
~1.8–2.1GB that grows past 3.4GB RSS under benchmark churn, while node-wide
memory events stall etcd WAL fsyncs (the +43% `etcdWALFsyncLatency_avg`
regressions). `GOMEMLIMIT` makes the Go runtime bound its total footprint by
spending more GC CPU instead of more memory, which addresses the root cause
rather than the symptom.

## How it works

* The step rewrites `/etc/kubernetes/manifests/kube-apiserver-pod.yaml` on
  each master, deriving the new manifest from the live pod spec (JSON is a
  YAML subset) with runtime-only fields stripped and the env var added.
* The manifest is delivered base64-encoded on the `oc debug` command line
  and read back for a byte-for-byte comparison — never piped through the
  debug pod's stdin, which can truncate and leave kubelet with an invalid
  manifest (this deleted all three kube-apiservers simultaneously in
  rehearsal 2134331975593365504).
* Masters are patched **one at a time**: the step waits for each
  kube-apiserver pod to be Ready with the env var before patching the next,
  and if a pod does not come back within
  `MCO_CONF_DAY2_APISERVER_GOMEMLIMIT_NODE_READY_TIMEOUT` (default 300s)
  the original manifest is restored from the backup and the step fails.
  With two apiservers always running, the API (and therefore `oc debug`)
  stays available for rollback.
* kubelet recreates the static pod when the manifest changes — no reboot.
* The step then watches for drift for a bounded window
  (`MCO_CONF_DAY2_APISERVER_GOMEMLIMIT_DRIFT_TIMEOUT`, default 10m) and
  re-applies the patch if cluster-kube-apiserver-operator re-renders the
  manifest without it.
* The original manifest of each master is preserved in the shared directory
  as `kube-apiserver-pod.<node>.orig.yaml`.

## Caveats

This is a CI experiment, not a supported production configuration: the static
pod manifest is owned by cluster-kube-apiserver-operator, which does not
expose a `GOMEMLIMIT` knob today. The durable fix belongs in that operator.
Run this step **after** `mco-conf-day2-kernel-watermarks` (or any other
MachineConfig-applying step) so operator activity triggered by MachineConfig
updates does not immediately revert the manifest.
