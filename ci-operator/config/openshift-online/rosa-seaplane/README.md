# Pinned tooling build-root proof

The main configuration reuses a published `rosa-regional-platform-ci` tooling
image by digest. Its one-instruction build-root Dockerfile preserves the custom
tools while avoiding the package installation steps in `ci/Containerfile`.
CI still creates a small root wrapper and a source image containing the checkout.

The `images` target continues to build the repository's `ci/Containerfile`, and
publication continues through the existing postsubmit. Ordinary checks run with
the pinned tooling, not the newly built candidate image. Validating candidate
tool functionality and advancing the pin are separate follow-up operations.

## Artifact provenance

Pinned pull specification:

```text
quay-proxy.ci.openshift.org/openshift/ci@sha256:34d994ac318d7f2d9a67e47c5376d55a8177cff51b4747c275dfeb382da6e6a5
```

The successful [publishing run 2135007259841794048][publisher] built this digest
from rosa-seaplane commit `db582cd2fa11f8d50a70edc82e12d0f9bd8c6463` and promoted
it at 13:59 UTC on December 21, 2026. Its [operator log][publication-log] records
the output digest and successful promotion; its [result][publication-result]
records the full source commit. This was published as `latest`, not as a Git or
commit-specific image tag.

The Containerfile at that source commit is identical to the one at the base
commit of the original 40-minute run.

The successful [integration-v2 run 2135029100098621440][consumer] used this image
on December 21, 2026. Its public [ImageStream records][streams] map
`ci_rosa-regional-platform-ci_latest` to this digest, and its [pod records][pods]
record the same digest in both the test container specification and runtime
`imageID`. This is evidence of a successful CI pull and execution at that time;
it does not establish current registry availability or successful PR checks
with the changed build root. Registry access from a developer workstation is
not required to inspect these records.

## Fixed-source comparison

Before merging, run the ordinary checks with both the original and proposed
configurations against identical source refs. To reproduce the source inputs
from [the original 40-minute images run][baseline], use:

- Repository: `openshift-online/rosa-seaplane`.
- Base ref: `6c2275e2c21634de338ed63c658ec69c3464f2dd` (not `main`).
- Base SHA: `6c2275e2c21634de338ed63c658ec69c3464f2dd`.
- PR: `1203`, head SHA: `45783fcbe7e617a49be9af7ffae28cf3de5cf9f5`.

Pin these values in the ci-operator job specification or the source workdir
extra-ref of a release-PR rehearsal, for both comparison runs. The original root
builder uses `base_ref`, not `base_sha`, so leaving `base_ref: main` would let it
build a moving Containerfile. Pinning only the release configuration commit does
not freeze the component checkout. The root wrapper does not copy repository
files; the `src` image must clone and merge the specified base and PR SHAs.
Compare the checked-out source trees as well as recording their commits.

Run these existing targets in both configurations:

- `terraform-validate`
- `helm-lint`
- `check-helm-locks`
- `check-docs`
- `check-e2e-pins`
- `check-rendered-files`
- `unit-tests`

Also run `[images]` with the proposed configuration to check that the retained
tooling-image build still succeeds. Neither comparison requires promotion or
provisioning an E2E environment.

Record the release configuration commit, source refs, checkout tree, input image
digest, resulting root/src digests, build logs, JUnit results, and step timings.
The root log must show the pinned `FROM` without reinstalling tools. Test pods
will run the derived `src` digest, not the original tooling digest; retain the
build chain linking those artifacts. Compare scheduling, image preparation,
and execution time separately, preferably on the same build cluster.

The existing integration result establishes artifact provenance only. Passing
PR-check rehearsals and measured runtime improvement remain acceptance criteria
for this change.

[consumer]: https://prow.ci.openshift.org/view/gs/test-platform-results-public/logs/periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration-v2/2135029100098621440
[publisher]: https://prow.ci.openshift.org/view/gs/test-platform-results-public/logs/branch-ci-openshift-online-rosa-seaplane-main-images/2135007259841794048
[publication-log]: https://gcs.ci.openshift.org/gcs/test-platform-results-public/logs/branch-ci-openshift-online-rosa-seaplane-main-images/2135007259841794048/artifacts/ci-operator.log
[publication-result]: https://gcs.ci.openshift.org/gcs/test-platform-results-public/logs/branch-ci-openshift-online-rosa-seaplane-main-images/2135007259841794048/finished.json
[streams]: https://gcs.ci.openshift.org/gcs/test-platform-results-public/logs/periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration-v2/2135029100098621440/artifacts/build-resources/imagestreams.json
[pods]: https://gcs.ci.openshift.org/gcs/test-platform-results-public/logs/periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration-v2/2135029100098621440/artifacts/build-resources/pods.json
[baseline]: https://prow.ci.openshift.org/view/gs/test-platform-results-public/pr-logs/pull/openshift-online_rosa-seaplane/1203/pull-ci-openshift-online-rosa-seaplane-main-images/2135043696251375616
