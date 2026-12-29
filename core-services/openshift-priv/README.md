OpenShift Private
=================

This folder contains configuration that is required to mirror images and propagate
`ci-operator` config changes to private forks in `openshift-priv` organization.

`_whitelist.yaml` lists repositories that are mirrored even though they do not build
official images (`whitelist`). It also lists `openshift-priv` repositories whose
`ci-operator` configuration is maintained by hand (`preserve`). The config mirror does not
delete preserved repositories, and fails if one of them is also mirrored.

`openshift-priv/release` is preserved. It holds private copies of release payload
periodics, with schedules that never fire, so they can be triggered on demand through
gangway against embargoed payloads.

The jobs mirror the blocking jobs of each OCP nightly release stream (the non-optional
`verify` entries in `core-services/release-controller/_releases/release-ocp-X.Y.json`,
excluding the multi-job analysis jobs). Each config is named after its public source:

- `openshift/release` `main__<variant>` becomes `openshift-priv/release` `main__<variant>`,
  so `periodic-ci-openshift-release-main-nightly-4.22-e2e-aws-ovn-serial` becomes
  `periodic-ci-openshift-priv-release-main-nightly-4.22-e2e-aws-ovn-serial`.
- Tests from other repositories become `main__<repo>-<branch>-<variant>`, so
  `periodic-ci-openshift-hypershift-release-4.22-periodics-e2e-aws-ovn-conformance` becomes
  `periodic-ci-openshift-priv-release-main-hypershift-release-4.22-periodics-e2e-aws-ovn-conformance`.

The copies set `cron: 0 0 31 2 *` and drop `reporter_config`, so they never run on a
schedule and never report to Slack. Trigger them through gangway, overriding the payload
under test with `RELEASE_IMAGE_LATEST` (and `RELEASE_IMAGE_INITIAL` for upgrade jobs, which
the release controller would otherwise set to the previous accepted payload).

MicroShift blocking jobs are not mirrored. Their steps rely on the MicroShift source tree
and only rebase onto the payload under test when the prow job ID names a nightly.
