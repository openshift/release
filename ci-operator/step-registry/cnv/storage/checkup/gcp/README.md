# CNV storage checkup on GCP

The `hyperdisk-balanced-skip-snapshot` periodic runs the CNV 5.2 storage checkup
on an OCP 5.2 nightly. It runs Mondays at 09:00 UTC on `openshift-org-gcp` with
three VM-capable `c3-standard-8` workers in one zone. The
[ci-operator configuration](../../../../../config/openshift/release/openshift-release-main__gcp-cnv-storage-checkup.yaml)
pins the CNV nightly catalog and defines the job inputs and schedule.

The job selects `hyperdisk-balanced` (`pd.csi.storage.gke.io`). CDI imports
the golden image on RWO storage and publishes it through
`csi-gce-pd-vsc-images`. The checkup VM uses a shared `ReadWriteMany` block
boot disk.

The runner resolves the checkup image from the installed CNV CSV and creates the
checkup namespace, RBAC, ConfigMap, and Job. Success requires all ten concurrent
boots and the other checkup operations, including live migration. The job
requires explicit skip results for the VM snapshot and restore checks. The VMI,
checkup, and Kubernetes Job deadlines are 3, 10, and 15 minutes respectively.

After the [CNV-102195 fix](https://redhat.atlassian.net/browse/CNV-102195) ships
in the tested catalog, remove the `CHECKUP_CONFIGMAP_MANIFEST` override and
restore the expectations for a ready VM snapshot and completed restore. Set
`CHECKUP_EXPECTED_RWX_BLOCK_SNAPSHOT_CLASS: csi-gce-pd-vsc` again to validate the
VM boot disk's CSI snapshot, and remove `skip-snapshot` from the job name.

The post steps collect the logs, result ConfigMap, JUnit, and storage diagnostics,
then hold the cluster for two hours of debugging before cleanup and teardown.
