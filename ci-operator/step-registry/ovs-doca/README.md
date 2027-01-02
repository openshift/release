# OVS-DOCA on OCP 5.0 ARM64: native CI image build

Experimental, DNM coverage for building a DOCA-enabled worker OS image in
ci-operator, installing workers with a normal MachineConfig, and validating
the resulting package/runtime/software-forwarding state.

Native ARM image-build routing follows
[openshift/release#89252](https://github.com/openshift/release/pull/89252)
and uses `images.items[].node_architecture: arm64`. No externally prebuilt
custom DOCA image or personal Quay repository is required.

## Pipeline

1. Resolve the fixed published OCP 5.0 ARM64 nightly described below. Reject
   a different payload or different RHCOS/CLI/test-tool component digests.
2. Build `pipeline:ovs-doca-rhcos` natively on ARM64. The build checks the
   architecture, exact DOCA RPM and absence of stock OVS before committing.
3. Pass the built image through an explicit image dependency into
   `${SHARED_DIR}/ovs-doca-ci-image`.
4. `ovs-doca-conf-worker-os` writes a worker-role install-time MachineConfig
   selecting that image through `spec.osImageURL`.
5. Install three stock control-plane nodes and two DOCA workers on AWS.
6. `ovs-doca-validate-node-package` validates both workers. A failure stops
   the test phase; conformance must not run on an unverified deployment.
7. As the final test stage, run `openshift-e2e-test` with
   `TEST_SUITE=openshift/conformance/parallel` on an ARM64 test pod.
8. Tear down the cluster through `ipi-aws-post`, including after test failure.
   There is no hold step or
   cluster-credential publication step.

The stock release payload is not rebuilt, `include_built_images` is not
enabled, and control-plane nodes are not selected by the DOCA MachineConfig.
No MachineOSConfig, on-cluster layering or automatic cached-flow workaround
is used.

## Matched stock-versus-DOCA comparison

The two tests in the same variant form a fresh A/B pair:

- `e2e-aws-arm-doca-day0`: native CI-built DOCA image on workers only, the
  existing DOCA worker checks, then parallel conformance.
- `e2e-aws-arm-stock-conformance`: stock OVS and the unmodified stock worker
  OS image, then the same parallel conformance suite. No DOCA MachineConfig
  is applied to this cluster. Shared CI image-build targets may still build
  the comparison image; the stock cluster never consumes it.

Both request three control-plane nodes and two workers, all ARM64
`m6g.xlarge`, in `us-east-2`, with one availability zone and explicit RHEL 10
OS-stream selection. Actual zones are recorded in node artifacts; identical
instance types do not imply identical physical hardware placement.

Fixed inputs:

- Published release: `5.0.0-0.nightly-arm64-2026-12-29-095637`.
- Payload digest: `sha256:1b82e015728103cee1cb79ad64f06d3c9e533a1a74164447261caa29d3f1cc40`.
- RHCOS 10 base: `sha256:0a964c0c7a06f226b1312b6048973632cade31b7e2dec16d4debfb9e87f9520a`.
- RHCOS build: `10.2.20261228-1`; kernel:
  `6.12.0-211.86.1.el10_2.aarch64`; kubelet: `v1.36.7`.
- Conformance tools: `sha256:9427c7e2a06882426f73a6b2a235d31a28438d4b420ab833745ca655306b895b`.
- CLI: `sha256:c9e74f444eea5417855b2a3345a195507bf853001d8941525d71b352b7f023f4`.

The release-controller API supports version ranges, not a direct named-nightly
field in this configuration. A two-second range selects exactly the already
published release above. A mandatory pre-install step then checks its name,
payload digest and component digests, with no fallback to a newer release.
The image recipe uses the fixed RHCOS digest directly instead of a moving
ImageStreamTag or a `FROM` alias that CI could substitute.

These RHCOS, CLI and test-tool digests match the December 29 conformance run.
The earlier run used a CI-assembled payload snapshot; its `docker-builder`
component differed from this published nightly. This is therefore a new
controlled comparison, not a claim of bit-for-bit replay of the old payload.

Before conformance, both jobs check the five-node topology, architecture,
instance types, region, OS/kernel/kubelet versions, readiness and MCD state.
Host checks verify the actual booted image digest, package identity, active
OVS services, and that the running executable matches the installed one.
Stock workers and both control planes must be free of DOCA. DOCA workers
must boot that job's CI-built image. Only an eligible cohort writes
`ab-cohort-valid.json`; a mismatch stops the run before conformance.

Compare primary test failures/skips and the separate monitor reports,
especially OVS long-poll intervals, sandbox/CNI errors, pod startup events
and alerts. The previous job was green despite failed monitor records, so
job color alone must not be used as an all-clear. One A/B pair is evidence,
not proof that every observed difference is caused by DOCA.

## Known pitfalls (found in A/B attempts 1 and 2)

- Do not set `OSSTREAM` or `OS_IMAGE_STREAM` on these jobs. The shared
  `rhcos-conf-osstream` step in `ipi-aws-pre` patches
  `spec.osImageStream` onto both MachineConfigPools, and the bootstrap
  machine-config-controller then fatals (exit 255) with
  `cannot override MachineConfig osImageURL and set MachineConfigPool
  spec.osImageStream.name simultaneously` when the DOCA worker
  MachineConfig sets `spec.osImageURL`. This killed both DOCA-arm
  installs deterministically. A pre-install guard now fails the job if
  either variable is set, and the cohort check verifies no pool carries
  `osImageStream`.
- Single quotes cannot nest: inside the `oc debug ... -- chroot /host
  bash -ec '...'` script, `printf '\n'` is re-parsed by the step shell
  into `printf n`, which emits `n` with no newline and corrupts the
  JSON/marker extraction (`}nOSTREE_END`). Use a bare `echo` inside the
  chroot script instead.
- `ipi-conf-aws` shuffles zones (`sort -R`) before applying
  `ZONES_COUNT`, so `ZONES_COUNT: "1"` gives each arm a random, possibly
  different zone. Both arms use `ZONES_COUNT: "3"` so zone exposure is
  identical and does not confound the comparison.

## Image contents and limitations

The public-source lab recipe installs DOCA 3.5.0 for RHEL 10 / ARM64, removes
stock OVS, replaces the required RDMA dependencies, installs the DOCA SELinux
policy, and preserves/restores collectx and OVS runtime directories across
the OSTree image commit.

This recipe uses Rocky 10.2 vault dependencies with signature-checking
exceptions. It is not a supported customer package-source recommendation,
and its compatibility must be revisited if the RHCOS userspace changes.

Expected worker package: `doca-openvswitch-3.5.0052-1.el10.aarch64`.
Expected banner includes `DOCA 3.5`.

The node check validates service health, package replacement, version/banner,
datapath registration, disabled hardware offload, collectx restoration and
software forwarding through an isolated OVS bridge. Its two distinct
namespace-to-host veth pairs force test traffic to traverse OVS rather than
using a direct namespace-to-namespace link. Temporary resources are cleaned
up, and pre-existing test names cause a refusal rather than deletion.

AWS instances in this test have no NVIDIA offload NIC. The 22 worker checks
alone are not a conformance result: the separate final conformance stage must
also pass. Neither stage proves hardware offload, reboot resilience or an
unassisted MachineOSConfig upgrade. The previously observed persistent
Geneve-drop defect is not fixed or automatically mitigated by this test.

The conformance stage uses the standard OpenShift parallel conformance suite
with no custom `TEST_SKIPS` and without disabling external tests. It retains
the earlier ARM64 suite-retrieval exception for the
`vsphere-csi-driver-operator` extension binary, which is not relevant to this
AWS test. This is an extension-extraction exception, not a custom suite skip.
The overall job has a six-hour timeout; the shared conformance step keeps
its standard four-hour timeout. Do not report a suite-retrieval failure as
a completed conformance run.

## Rehearsals

Build-only rehearsal first (does not create an AWS test cluster):

```text
/pj-rehearse pull-ci-rh-ecosystem-edge-nvidia-ci-main-5.0-arm-ovs-doca-images
```

After inspecting the successful native image build, request installation,
worker validation and finally conformance:

```text
/pj-rehearse pull-ci-rh-ecosystem-edge-nvidia-ci-main-5.0-arm-ovs-doca-e2e-aws-arm-doca-day0
```

For the matched pair, request both exact job names in a single command:

```text
/pj-rehearse pull-ci-rh-ecosystem-edge-nvidia-ci-main-5.0-arm-ovs-doca-e2e-aws-arm-doca-day0 pull-ci-rh-ecosystem-edge-nvidia-ci-main-5.0-arm-ovs-doca-e2e-aws-arm-stock-conformance
```

The first successful run on December 28, 2026 covered native building,
installation and worker checks only. Conformance was added afterward; that
earlier green run is not evidence of a conformance pass. The new rehearsal
creates a fresh cluster and executes all stages in order.

Do not push new commits while a rehearsal is running; a head change can
cancel rehearsals. Keep the experiment DNM and on merge hold until its
results and customer-readiness limitations have been reviewed.

## Reusing the MachineConfig step

An image built in the same CI job is supplied through the shared image
file. An externally built image can instead be supplied through
`OVS_DOCA_LAYERED_IMAGE`; the shared image file takes precedence if present.
Either image must be bootable and pullable using the target nodes' registry
trust and authentication. The shared file contains only a pullspec, never
credentials.
