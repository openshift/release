# CNV storage checkup

The Azure periodic runs the checkup shipped with CNV on an OCP 5.1 nightly.
It runs Mondays at 06:00 UTC on `openshift-org-azure` with three VM-capable
`Standard_D16s_v5` workers. The CNV installer resolves the `4.99` / `dev-preview`
catalog from the current [CNV CI version mapping](https://github.com/openshift-cnv/cnv-ci/blob/master/version-mapping.json).
The [ci-operator configuration](../../../../config/openshift/release/openshift-release-main__cnv-storage-checkup.yaml)
defines the inputs and the schedule.

The job configures `checkup-azurefile-nfs` (`file.csi.azure.com`, `Premium_LRS`,
NFS with `nconnect=4`) as the virtualization default before installing CNV.
The golden-image and VM disk PVCs use shared `ReadWriteMany` filesystem volumes.
CDI uses PVC-backed golden images and `copy` clones. The checkup still exercises
VM snapshot and restore. The job configures the `Broadwell` guest CPU model and
requires at least two eligible KVM workers for live migration.

The runner resolves the checkup image from the installed CNV CSV and creates the
checkup namespace, RBAC, ConfigMap, and Job. It uses an 18-minute VMI timeout,
a 33-minute checkup timeout, and a 35-minute Kubernetes Job deadline within
the 40-minute runner step. Success requires all ten concurrent boots and the
other checkup operations, including live migration, snapshot, and restore.

The post steps collect the checkup logs, result ConfigMap, JUnit, and storage
diagnostics before removing the checkup namespace and tearing down the cluster.
The [passing Azure rehearsal](https://prow.ci.openshift.org/view/gs/test-platform-results-public/pr-logs/pull/openshift_release/87544/rehearse-87544-periodic-ci-openshift-release-main-cnv-storage-checkup-storage-checkup-azure/2127320165497442304)
verified this configuration through cleanup and teardown.
