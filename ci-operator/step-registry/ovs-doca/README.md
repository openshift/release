# OVS-DOCA on OCP 5.0 ARM64: native CI image build

Experimental, DNM coverage for building a DOCA-enabled worker OS image in
ci-operator, installing workers with a normal MachineConfig, and validating
the resulting package/runtime/software-forwarding state.

Native ARM image-build routing follows
[openshift/release#89252](https://github.com/openshift/release/pull/89252)
and uses `images.items[].node_architecture: arm64`. No externally prebuilt
custom DOCA image or personal Quay repository is required.

## Pipeline

1. Resolve the stock release from the `ocp-arm64/5.0` integration stream and
   the RHCOS build input from `ocp-arm64/5.0:rhel-coreos-10`.
2. Build `pipeline:ovs-doca-rhcos` natively on ARM64. The build checks the
   architecture, exact DOCA RPM and absence of stock OVS before committing.
3. Pass the built image through an explicit image dependency into
   `${SHARED_DIR}/ovs-doca-ci-image`.
4. `ovs-doca-conf-worker-os` writes a worker-role install-time MachineConfig
   selecting that image through `spec.osImageURL`.
5. Install three stock control-plane nodes and two DOCA workers on AWS.
6. `ovs-doca-validate-node-package` validates both workers.
7. Tear down the cluster through `ipi-aws-post`. There is no hold step or
   cluster-credential publication step.

The stock release payload is not rebuilt, `include_built_images` is not
enabled, and control-plane nodes are not selected by the DOCA MachineConfig.
No MachineOSConfig, on-cluster layering or automatic cached-flow workaround
is used.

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

AWS instances in this test have no NVIDIA offload NIC. A pass is not proof
of hardware offload, full conformance, reboot resilience or an unassisted
MachineOSConfig upgrade. The previously observed persistent Geneve-drop
defect is not fixed or automatically mitigated by this test.

## Rehearsals

Build-only rehearsal first (does not create an AWS test cluster):

```text
/pj-rehearse pull-ci-rh-ecosystem-edge-nvidia-ci-main-5.0-arm-ovs-doca-images
```

After inspecting the successful native image build, separately request
installation and validation:

```text
/pj-rehearse pull-ci-rh-ecosystem-edge-nvidia-ci-main-5.0-arm-ovs-doca-e2e-aws-arm-doca-day0
```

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
