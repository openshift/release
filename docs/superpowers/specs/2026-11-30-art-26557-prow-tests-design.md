# ART-26557: art-tools tests in Prow

Approved in chat on 2026-11-30.

Run the checks currently in art-tools' GitHub Actions workflow in a Prow
presubmit: Python 3.11, uv 0.13.7, `make venv`, `make test`, and a
non-blocking `make audit`. Keep all five package suites, formatting, and import
checks. Publish separate JUnit reports for the parallel package suites.

## Approaches

Use a staged cutover, as approved: introduce an optional presubmit in
openshift/release, verify an actual Prow run, then retire the GitHub workflow and
make the Prow check required. Immediate replacement risks a gap in coverage.
Keep using the existing Make targets rather than duplicating their checks.

## Implementation boundaries

Use a reusable UBI Python 3.11 build-root image with the native build
dependencies and uv 0.13.7 preinstalled. Preserve existing Prow
pre-commit and security jobs. Give the tests a writable home and collect reports
from ci-operator's injected `ARTIFACT_DIR` (default `/tmp/artifacts` outside CI).
Enable reports only when `ARTIFACT_DIR` is set so local
test execution keeps its current behavior.

This delivery prepares the optional presubmit and report support. Removing the
GitHub workflow and changing branch protection remain gated on a passing Prow
run. No Jenkins operations are involved. Jira details were unavailable because
the CLI lacked authentication and the browser failed to load the issue.

## Reusable image (approved 2026-12-02)

The successful fork rehearsal spent 1m49s building the toolchain image and
6m07s preparing source, including the large release repository. Publish the
same toolchain as a supplemental CI image, `ci/art-tools-build-root:python-3.11`,
using an app.ci BuildConfig. Rebuild on configuration or base-image changes;
unit-test runs import the published image through `build_root.image_stream_tag`.
Retain UID 1001 and writable `/go` for clonerefs.

An inline project image repeats system-package installation on each run.
A published image avoids that work and follows the existing supplemental-image
pattern. Land the image definition in prerequisite PR
https://github.com/openshift/release/pull/89768 and verify it is published before
merging the consumer configuration. Backfill the base ImageStreamTag to app.ci
so the BuildConfig and ImageChange trigger can resolve it.

Keep `make venv` in each PR job so its Python dependencies follow the checked-out
source. Baking a checkout or virtualenv into the toolchain image would couple
image refreshes to art-tools dependency changes; defer that additional cache.
Retain the 2-CPU test limit and all test/lint/audit commands. The source image
still needs to be assembled for each tested revision.
