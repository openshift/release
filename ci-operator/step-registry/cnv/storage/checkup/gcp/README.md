# CNV storage checkup on GCP

The GCP periodic runs the checkup shipped with CNV on an OCP 5.1 nightly.
It runs Mondays at 09:00 UTC on `openshift-org-gcp` with three VM-capable
`c3-standard-8` workers in one zone. The CNV installer resolves the `4.99` /
`dev-preview` catalog from the current [CNV CI version mapping](https://github.com/openshift-cnv/cnv-ci/blob/master/version-mapping.json).
The [ci-operator configuration](../../../../../config/openshift/release/openshift-release-main__cnv-storage-checkup.yaml)
defines the inputs and the schedule.

The job selects `hyperdisk-balanced` (`pd.csi.storage.gke.io`). CDI imports
the golden image on RWO storage and publishes it through
`csi-gce-pd-vsc-images`. The checkup VM uses a shared `ReadWriteMany` block
boot disk. The VM snapshot check requires the boot disk's CSI snapshot to be
ready and to use `csi-gce-pd-vsc`. The `vm-disk-snapshots.json` artifact
records the boot PVC, access mode, volume mode, and snapshot class.

The runner resolves the checkup image from the installed CNV CSV and creates the
checkup namespace, RBAC, ConfigMap, and Job. Success requires all ten concurrent
boots and the other checkup operations, including live migration, VM snapshot,
and restore. The VMI, checkup, and Kubernetes Job deadlines are 3, 10, and 15
minutes respectively.

The post steps collect the logs, result ConfigMap, JUnit, and storage diagnostics,
then hold the cluster for two hours of debugging before cleanup and teardown.
[CNV-102195](https://redhat.atlassian.net/browse/CNV-102195) tracks the VM snapshot
failure after live migration with persistent vTPM.
