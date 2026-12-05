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
