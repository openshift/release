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

Use the existing UBI Python 3.11 image pattern and install the native build
dependencies and pinned uv in a project build root. Preserve existing Prow
pre-commit and security jobs. Give the tests a writable home and collect reports
from ci-operator's injected `ARTIFACT_DIR` (default `/tmp/artifacts` outside CI).
Enable reports only when `ARTIFACT_DIR` is set so local
test execution keeps its current behavior.

This delivery prepares the optional presubmit and report support. Removing the
GitHub workflow and changing branch protection remain gated on a passing Prow
run. No Jenkins operations are involved. Jira details were unavailable because
the CLI lacked authentication and the browser failed to load the issue.
