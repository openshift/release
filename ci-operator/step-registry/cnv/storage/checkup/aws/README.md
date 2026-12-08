# CNV storage checkup on AWS

The initial integration targets CNV builds from `main`. The calling ci-operator
configuration selects the OCP payload, CNV catalog image/channel, worker sizing,
cloud profile, and schedule. These registry components do not pin a product
version. Release configurations can reuse them when coverage is cascaded later.
The other periodics are tracked separately. [Azure PR #89611](https://github.com/openshift/release/pull/89611) · [GCP PR #89612](https://github.com/openshift/release/pull/89612)
The initial job follows the existing `cnv-dev-preview-konflux` development lane:
`CNV_VERSION=4.99` and `CNV_OPERATOR_CHANNEL=dev-preview`. With
`CNV_CATALOG_SOURCE=cnv-iib-catalog`, the installer resolves the current catalog
from [CNV CI's version mapping](https://github.com/openshift-cnv/cnv-ci/blob/master/version-mapping.json)
on every run. The mapping is updated independently of this configuration. An
explicit `CNV_CATALOG_IMAGE` overrides it for a reproducible rehearsal.
The selected mapping must contain a non-empty image pullspec. A missing, null,
or malformed entry fails catalog resolution before a CatalogSource is created.
If publication of the development catalog is broken, restore the mapping or
explicitly select a valid development image for the rehearsal.

## Flow

1. Provision OCP and prepare VM-capable workers using the platform's existing steps.
2. Install/configure the desired storage backend, when additional setup is needed.
3. Install CNV using the selected product build.
4. `cnv-storage-checkup-prepare` waits for CNV, KVM capacity, StorageProfile metadata,
   and CNV-managed golden images. It selects an explicit `CHECKUP_STORAGE_CLASS`,
   otherwise the virtualization default, otherwise the Kubernetes default. A
   missing or ambiguous effective default fails preparation.
5. `cnv-storage-checkup-snapshot-sources` prepares snapshot-backed golden images.
6. `cnv-storage-checkup-run` resolves its image from the prepared installed-CSV
   context, creates a dedicated namespace and permissions, and runs the shipped
   checkup through its ConfigMap/Job interface. The Namespace, RBAC, ConfigMap,
   and Job manifests are in the run ref's `CHECKUP_*_MANIFEST` defaults, separate
   from the execution script. The script substitutes only the namespace, image,
   timeout, storage class, and checkup parameters.
   A run-specific ClusterRole lets the checkup service account list CDI instances
   at startup for version reporting.
7. `cnv-storage-checkup-gather` collects diagnostics after the checkup runner
   finishes, including on failure.
8. `cnv-storage-checkup-debug-hold` keeps the cluster available for inspection.
   `cnv-storage-checkup-cleanup` removes the namespace and its cluster-scoped role
   and bindings, followed by platform teardown.

## AWS workflow

`cnv-storage-checkup-aws` combines the common checkup steps with the AWS
provisioning, nested virtualization enablement, and teardown steps. The caller
supplies the cluster profile, VM-capable instance types, and CNV catalog and
channel inputs. Preparation checks for advertised KVM capacity.

The product checkup defaults to ten concurrent VMs. The job explicitly sets
`CHECKUP_NUM_VMS=10` to exercise the concurrent-boot scale check in the
[OpenShift Virtualization CSI certification policy](https://docs.redhat.com/en/documentation/red_hat_software_certification/2026/html/red_hat_openshift_software_certification_policy_guide/assembly-specialized-certifications-for-openshift-badges_openshift-sw-cert-policy-products-managed).
The first AWS ten-VM rehearsal exceeded the EBS per-volume snapshot rate.
Worker sizing must account for guest memory,
virtualization overhead, boot-source imports, and CNV.

The job asserts its CSI provisioner. The snapshot step patches the selected
StorageProfile to use snapshot-backed DataImportCron boot
sources. It waits for every managed golden-image DataSource to reference a ready
VolumeSnapshot before running the checkup. CDI can restore many VM volumes from
one prepared snapshot instead of creating a temporary snapshot of the same
source PVC for each clone.
The failed AWS run selected `gp3-csi`, whose StorageProfile reported
`cloneStrategy=snapshot` and `dataImportCronSourceFormat=pvc`; its managed
DataSources referenced PVCs.
The job also requires VM snapshot and restore.

For ODF or HPP, insert backend installation and default-class configuration
before installing CNV so CDI imports the golden images to the selected backend.
A workflow `pre` override replaces the entire list; include provisioning and
CNV installation in that list as well.

### Live migration coverage

Earlier rehearsals selected `gp3-csi`, whose VM disks were nonshared, so the
checkup skipped live migration. The weekly job selects shared VM disks.

[CDI's StorageClass capabilities](https://github.com/kubevirt/containerized-data-importer/blob/2711c053918b325c1fa0b3981d27e92ec83d63e9/pkg/storagecapabilities/storagecapabilities.go#L78-L95)
include RWX block for AWS EBS `io2`.

The job creates `checkup-ebs-io2` with `type: io2` and runs the workers in one
availability zone for EBS Multi-Attach. It sets the virtualization default
before CNV imports golden images.

`CHECKUP_REQUIRE_LIVE_MIGRATION=true` requires the checkup's migration completion
result and a matching KubeVirt success event for the migration in the checkup
namespace. The job requires this evidence and a successful VM snapshot and
restore. The snapshot failure after live migration is tracked in
[CNV-102195](https://redhat.atlassian.net/browse/CNV-102195).

## Results and artifacts

The runner requires Job completion, a successful result ConfigMap, and non-skipped
PVC binding, VM boot, clone, hotplug, and concurrent boot results. Migration must
be reported; its capability-dependent outcome is preserved. Add backend-specific
assertions through `CHECKUP_EXPECTED_RESULTS`, a JSON object of result names and
regular expressions. For example, a backend expected to support migration can
require `{"vmLiveMigration":"migration completed"}`. Required missing fields fail
validation, including fields named in this expectations object. Confirm the
shipped product's result schema when defining the job's coverage expectations.

### Main job expectations

Each job that runs the shipped checkup configures `CHECKUP_EXPECTED_RESULTS` to require these complete
lines in the multiline result values:

| Result | Required line |
| --- | --- |
| `status.result.vmSnapshot` | `ReadyToUse=true` |
| `status.result.vmRestore` | `Complete=true` |

Missing, empty, skipped, or unsuccessful snapshot/restore results fail these
expectations. The expressions allow generated resource names, timestamps, and
durations to vary. These checks supplement the runner's required Job completion,
successful overall result, empty failure reason, and core operation results.
They match the result format observed in the successful manual CNV 5.0.0 run.
The job sets `CHECKUP_EXPECTED_PROVISIONER` to `ebs.csi.aws.com`. Preparation
fails if the selected class uses a different driver. The resolved class and provisioner
are captured in the run context.

The job requires a successful migration and VM snapshot and restore. It also
requires positive results for PVC binding, golden-image boot, hotplug and
unplug, and ten concurrent VM boots. The runner requires the checkup's overall
success and an empty failure reason.

### Timeout budgets

Timeout inputs accept positive durations in hours, minutes, or seconds. The VMI
timeout must be shorter than the checkup timeout, which must be shorter than the
Job deadline. The Job deadline starts when the Job is created. It is
capped at 2100 seconds to leave at least five minutes for setup and reporting
within the 40-minute runner timeout. Invalid timeouts and result
expressions are rejected before creating checkup resources. Failed API reads
retain the last complete result document so that a failing JUnit report can
still be written.
Job status reads retry transient API failures until the Job deadline and retain
the last complete Job document in the artifacts.

The AWS lane uses these budgets.

| Input | Cloud job value |
| --- | --- |
| `CHECKUP_VMI_TIMEOUT` | `6m` |
| `CHECKUP_TIMEOUT` | `10m` |
| `CHECKUP_JOB_TIMEOUT_SECONDS` | `900` (15 minutes) |
| `CHECKUP_POST_GATHER_HOLD_SECONDS` | `7200` (2 hours) |

The first clone of a freshly imported golden image can wait for an EBS snapshot.
In the initial [AWS ten-VM rehearsal](https://prow.ci.openshift.org/view/gs/test-platform-results-public/pr-logs/pull/openshift_release/87544/rehearse-87544-periodic-ci-openshift-release-main-cnv-storage-checkup-storage-checkup-aws/2118584516665675776),
the first VM booted after about 16 minutes, but four subsequent VMs stalled
while AWS rejected concurrent snapshot requests from the same golden-image EBS
volume. A later [six-VM rehearsal](https://prow.ci.openshift.org/view/gs/test-platform-results-public/pr-logs/pull/openshift_release/87544/rehearse-87544-periodic-ci-openshift-release-main-cnv-storage-checkup-storage-checkup-aws/2118756154845696000)
hit the same limit. AWS advises
[at least 15 seconds between concurrent snapshots](https://docs.aws.amazon.com/ec2/latest/devguide/errors-overview.html).
The shipped checkup has no setting to space its VM creation requests. A
[four-VM rehearsal](https://prow.ci.openshift.org/view/gs/test-platform-results-public/pr-logs/pull/openshift_release/87544/rehearse-87544-periodic-ci-openshift-release-main-cnv-storage-checkup-storage-checkup-aws/2118636387866513408)
passed within the 30-minute checkup budget. The AWS snapshot-backed boot-source
setup moves source snapshot creation into the preparation phase. A later ten-VM
rehearsal completed the checkup in 317 seconds with the 30-minute budget. The
default ten-minute budget was tried before this setup and failed while the first
PVC-backed golden-image snapshot was pending. With snapshot-backed boot sources,
the [AWS rehearsal](https://prow.ci.openshift.org/view/gs/test-platform-results-public/pr-logs/pull/openshift_release/87544/rehearse-87544-periodic-ci-openshift-release-main-cnv-storage-checkup-storage-checkup-aws/2124828233328234496)
reached live migration, then timed out after three minutes waiting for the VM snapshot.
Each parent job retains a five-hour limit, including installation and teardown.

### Interactive debugging

The job retains checkup resources until cleanup using
`CHECKUP_SKIP_TEARDOWN=always`. Open the `test` container for
`cnv-storage-checkup-debug-hold` in Prow after the gather step finishes.
The step logs when the two-hour window starts. From that container, inspect
the checkup namespace and logs using the installed cluster's credentials.

```bash
ns=$(cat "${SHARED_DIR}/cnv-storage-checkup-namespace")
oc -n "$ns" get job,pods,vm,vmi,pvc
oc -n "$ns" logs --timestamps job/storage-checkup -c storage-checkup
```

### Collected artifacts

Artifacts include the installed CSV, cloud, selected class/provisioner, product
versions, result ConfigMap, validation details, JUnit, workload state, checkup
logs, and events. The gather step runs before platform teardown, including on
failure.

Storage diagnostics also include PVs, PVCs, DataVolumes, CDI clone/import sources,
CSI snapshots and snapshot contents, and VM snapshot contents. The golden-image
namespace is collected as well as the checkup namespace because cross-namespace
clones create their source snapshots there. These storage objects are written as
JSON with managed fields and credential-related annotations removed before they
reach the artifact directory. In particular, CDI clone tokens must be removed so
Prow does not discard the whole PVC or DataVolume artifact.

`junit_storage_checkup.xml` reports execution, result validity, each core
operation, and each configured expectation separately. A reported migration
outcome without migration completion is shown as skipped with the original
reason; a stricter migration expectation still fails when completion is required.
Missing or invalid required results produce failed testcases. Setup, execution,
and result-validation failures are distinguished in
`storage-checkup-summary.json`, which also includes the prepared context,
per-check outcomes, and available runtime image IDs from the checkup Pod.
The CSV pullspec and runtime image IDs are retained separately because a
multi-architecture image index can resolve to a different platform digest.

## Initial periodic configuration

The [AWS configuration](../../../../../config/openshift/release/openshift-release-main__cnv-storage-checkup.yaml)
uses a shared profile, three VM-capable workers, and ten checkup VMs.

| Job | Profile | Worker type | Expected CSI provisioner | Schedule |
| --- | --- | --- | --- | --- |
| AWS | `openshift-org-aws` | `m8i.4xlarge` | `ebs.csi.aws.com` | Mondays 03:00 UTC |

The job selects the OCP 5.1 nightly stream and resolves the CNV development
build separately.

The job adds the existing CNV CI Brew and Konflux credentials to the cluster pull
secret before CNV installation using a helper pinned to a reviewed CNV CI commit.
Generated Prow jobs live under `ci-operator/jobs/openshift/release/`.
