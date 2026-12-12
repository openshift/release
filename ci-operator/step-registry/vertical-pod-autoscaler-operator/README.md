# VPA ART staging tests

ART CI variants install the latest VPA ART candidate for an OpenShift Y-stream
and run the operator repository's existing `make e2e-olm-ci SUITE=full-vpa`
command on that stream. They do not build or deploy CI operator or operand
images. These daily periodics are not OpenShift payload acceptance gates.

## Version coverage

The current `release-5.0__art` variant covers amd64 OpenShift 5.0 nightlies.

For another Y-stream, use the matching operator release branch and configure the
cluster release, `VPA_ART_STREAM`, `VPA_ART_FBC_IMAGE`, and autoscaler test checkout
for that stream. Check that the image repository paths in the install and gather
steps match ART's layout for that release.

## Build selection

`VPA_ART_FBC_IMAGE` selects ART's published stream-tracking reference for the
target Y-stream. The reference follows this pattern, with `<stream>` replaced by
the OpenShift major.minor version:

```
quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc:ocp__<stream>__ose-vertical-pod-autoscaler-rhel9-operator
```

`VPA_ART_STREAM` identifies the target stream. The install step checks that the
cluster version matches it.

The install step resolves that reference once and uses its immutable digest for
the CatalogSource. The FBC's `com.redhat.art.nvr` label identifies the catalog
build. Its `com.redhat.art.bundle.pullspec` label identifies the expected bundle.
After OLM installation, the InstallPlan's bundle lookup must match that bundle
and the installed CSV. A different bundle fails setup instead of running tests
against an older or unrelated build.

For a reproduction, override `VPA_ART_FBC_IMAGE` with a recorded digest or a
specific timestamped ART tag. There is no existing-catalog or build fallback.
The stable channel is used within the selected FBC. The CatalogSource must report
`READY` before the Subscription is created. Transient `ResolutionFailed`
conditions are retried within the installation timeout. An `InstallPlanFailed`
condition still fails setup immediately. On timeout, the last Subscription status
is printed for diagnosis.

## Staging access

The shared `merge-stage-registry-credentials` step adds credentials from the
`openshift-qe/mirror-registry` collection to the cluster pull secret. The install
step mirrors only the VPA bundle, operator, and operand repositories from
`registry.redhat.io` to the same paths in `registry.stage.redhat.io`. It waits
for the MachineConfigPools to apply the new rendered configuration.

These steps change cluster-wide registry configuration and can roll nodes. Use a
disposable CI cluster, not a shared development cluster. Stage credentials must
be available to the job. Credentials are never included in the build records.

## Results and build identities

The install and post-test gather steps each publish `tested-images.json`:

- `catalog`: requested reference, pinned multi-arch digest, platform digest, ART
  NVR, and Subscription channel.
- `operator`: expected and installed bundle references, CSV name, and CSV version.
- `expected_images`: image references from the installed CSV.
- `images`: observed per-component pod image references and runtime imageIDs.
- `image_builds`: bundle/operator/operand image build labels and digests queried
  from staging. Runtime imageIDs can be platform digests rather than manifest-list
  digests, so they are recorded separately from the requested image references.
- `cluster`: OpenShift version and payload image.
- `tests`: operator and autoscaler test-source commits and suite name.
- `complete` and `missing`: whether all identities were collected. Missing
  identities fail the gather step rather than silently passing without provenance.

The intended catalog and bundle are recorded before cluster installation so
setup failures retain the candidate's identity. The post step gathers OLM
resources, controller resources, pods, events, and component logs before the
normal IPI teardown. `test-source.json` also records the test-source commits in
the test step's artifacts. The autoscaler checkout is supplied through the
existing `AUTOSCALER_TMP` hook so the test harness uses that exact checkout.

Job and test names remain stable across ART rebuilds. Build identities are in
artifacts and step logs. This configuration does not add Sippy ingestion of these
fields or automatically gate ART promotion.
