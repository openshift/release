# Datadog JUnit upload building block

This directory provides a test-runner-independent uploader for Datadog Test
Optimization (formerly CI Visibility). It does not select tests, provision
clusters, or enable any jobs. Presubmits, postsubmits, and periodics can adopt it
in follow-up changes without changing their suite selection or schedule.

## Team-owned credentials

The generic ref has **no credential mount** and no default service or repository.
Each team owns its API key, Datadog organization/site, rotation, and access policy.
Do not reuse another team's key. Use a Datadog **API key**, not an application key.
The key must belong to the configured site; a successful dry run does not prove
authorization to upload.

ci-operator does not support adding `credentials` alongside `ref:` at the call
site. Create a team-owned registry wrapper instead:

1. Copy `datadog-junit-upload-ref.yaml` to the wrapper's directory.
2. Change `as` and `commands` to match the wrapper's registry path.
3. Add that team's credential reference and any team-specific defaults.
4. Symlink the wrapper's commands file to the shared script. Registry loading
   reads the symlink's contents; no download of scripts or execution of
   PR-built test code is required in the credential-bearing container.
5. Add the team's OWNERS and generate registry metadata.

For example, a future `example/datadog-upload` wrapper would use:

```yaml
ref:
  as: example-datadog-upload
  commands: example-datadog-upload-commands.sh
  # Keep the generic ref's image, timeout, best_effort, env, and resources.
  credentials:
  - collection: YOUR_TEAM_COLLECTION
    group: YOUR_TEAM_GROUP
    field: YOUR_API_KEY_FIELD
    as: api-key
    mount_path: /var/run/datadog
```

This is a fragment to apply to the copied ref, not a complete reference.
Create its command symlink from the repository root:

```bash
ln -s ../../datadog/junit/upload/datadog-junit-upload-commands.sh \
  ci-operator/step-registry/example/datadog-upload/example-datadog-upload-commands.sh
```

Mount the key **only in the uploader**, never in the test container or
`SHARED_DIR`. The upload gate controls network activity, not whether ci-operator
mounts credentials at pod startup. Disabling uploads is not a credential access
control. Do not run untrusted setup or test programs in the wrapper.

## Producer contract

The test producer must prepare `${SHARED_DIR}/datadog-junit.tar.gz` before it
exits, even if tests fail. It contains relative paths to JUnit XML reports, with
optional directories. Include root-level preflight reports as well as nested
suite reports. The uploader scans the entire extracted tree, not just `junit/`.

- Only regular files and directories are accepted; links and `..` paths are not.
- The compressed archive must be at most **900 KiB**; expanded content must be at
  most **32 MiB**. Oversized or invalid inputs are skipped with a warning.
- ci-operator shares only flat files through `SHARED_DIR`, with a **1 MiB total
  budget**, including other steps' files. The producer must check the total
  budget before publishing. Do not copy a report directory into `SHARED_DIR`.
- Larger suites need another reviewed handoff mechanism; this archive contract
  must not be used to exceed the shared-data limit.
- Packaging errors must not replace the original test exit status. Reports
  remain in `ARTIFACT_DIR` for normal Prow artifact collection.

An example packaging function for GNU tools follows. Integrate it into the test
runner's **existing EXIT cleanup**, preserving all existing cleanup operations.
Do not replace the test runner with a Datadog-specific copy.

```bash
prepare_datadog_junit() (
  set -euo pipefail
  archive=$(mktemp) || exit 1
  trap 'rm -f "${archive}"' EXIT
  if ! find "${ARTIFACT_DIR}" -type f -name '*.xml' -printf '%P\0' |
    tar -C "${ARTIFACT_DIR}" -czf "${archive}" --null -T -; then
    exit 1
  fi
  size=$(wc -c < "${archive}") || exit 1
  shared_size=$(find "${SHARED_DIR}" -maxdepth 1 -type f \
    ! -name datadog-junit.tar.gz -printf '%s\n' |
    awk '{ size += $1 } END { print size+0 }') || exit 1
  if (( size > 921600 || size + shared_size > 1048576 )); then
    echo "WARNING: JUnit handoff exceeds the shared-data budget" >&2
    exit 0
  fi
  cp "${archive}" "${SHARED_DIR}/datadog-junit.tar.gz" || exit 1
)
```

In the existing cleanup, save `$?` **before** running this function, guard it with
`if ! prepare_datadog_junit; then ...; fi`, complete normal cleanup, and exit
with the saved test status. The example explicitly checks packaging operations
because Bash disables `errexit` in a function called from a conditional.
The producer's handoff must also survive a nonzero exit in the team's
resolved ci-operator job; validate this in the adoption rehearsal.

## Future ci-operator integration

Use the team's wrapper in `post`, not after the runner in the `test` list.
Pending test steps are skipped after a test failure. This phase layout applies
to all three job types; the job's trigger and schedule are unrelated.

```yaml
steps:
  allow_best_effort_post_steps: true
  env:
    DATADOG_CI_UPLOAD: "true"
    DATADOG_CI_SERVICE: your-service
    DATADOG_SITE: datadoghq.eu
    DATADOG_CI_DRY_RUN: "true"
  post:
  - ref: example-datadog-upload
  # Retain ALL original workflow post steps here, in their original order.
```

This is an integration fragment, not a complete job. An explicit `post` list
**replaces**, rather than appends to, the workflow's post list. Resolve the
selected workflow and preserve its gather, deprovision, and platform-specific
cleanup steps. Put the uploader before cleanup to avoid delaying it, unless the
team's workflow requires otherwise.

The wrapper retains `best_effort: true`; the job must also set
`allow_best_effort_post_steps: true` so pod/startup/step-timeout failures do not
change the test verdict. Normal download, validation, and upload failures warn
and exit successfully. A successful step exit can mean **skipped**: check its
log for actual upload confirmation and then verify results in Datadog.

## Configuration and attribution

All parameters and defaults are documented in `datadog-junit-upload-ref.yaml`.
In particular:

- Upload is off by default; a nonempty `DATADOG_CI_SERVICE` is required.
- `DATADOG_SITE` must match the team's key. Empty uses the CLI's US default;
  EU teams should explicitly use `datadoghq.eu`.
- `DATADOG_API_KEY_FILE` points at the wrapper's read-only mount.
- `DATADOG_JUNIT_ARCHIVE` can override the input path.
- `DD_ENV` defaults to `ci`. Separately billed log forwarding is off by default.
- Prow job name, type, build ID, PR number, and `BUILD_URL` are attached when
  available. No artifact bucket is guessed.
- Repository/branch/commit use explicit `DATADOG_GIT_*` overrides, then existing
  `DD_GIT_*` values, then available Prow repository/revision variables. No WMCO,
  default branch, or rehearsal-specific repository is hardcoded.
- For rehearsals or periodics testing another checkout, explicitly provide the
  tested repository, branch, and SHA. Missing metadata is not resolved by
  guessing which `extra_refs` checkout produced the reports.

## Runtime, security, and validation

The script needs Linux amd64, Bash, GNU tar/coreutils (including `timeout` and
`sha256sum`), curl, awk, grep, and find. The ref uses the consuming config's `cli`
image. A different Prow installation must supply an image with these tools.
The official `datadog-ci` Linux x64 binary is pinned to v6.0.0 and checked
against `checksums.txt` from the same release. Downloads and upload have outer
timeouts. Git object metadata upload is disabled.

Outbound HTTPS to GitHub release assets and the team's Datadog intake is
required. Disconnected/restricted jobs require a reviewed mirror or baked image
before adoption. Do not enable them solely because their test cluster is
disconnected while the CI pod happens to have internet access.

For native Prow jobs not using ci-operator, execute this script from a trusted,
pinned checkout or baked image in a separate upload container with the team's
key mount and a report-archive volume. Set `DATADOG_JUNIT_ARCHIVE` explicitly.
ci-operator `post` and `best_effort` are not native Prow container lifecycle
features: the team must arrange execution after failures and preserve the test
verdict itself. No native Prow job is installed by this change.

JUnit contents are test-controlled. Review them for sensitive data before any
external forwarding, even with `DATADOG_CI_LOGS=false`. The uploader disables
shell tracing before reading the key and never writes it into reports or
shared storage. Keep the uploader container isolated from test processes.

Adoption checklist:

1. Review the team-owned key mount and site; leave real secrets out of examples.
2. Run a dry run and confirm the expected report files are processed. This does
   **not** validate API-key authorization or actual ingestion.
3. Run a real upload and confirm the expected service, revision, and results
   appear in the correct Datadog organization.
4. Exercise both passing and failing producers, missing/oversized reports, and
   failed uploads; verify original job status and full cleanup are preserved.
5. Enable the desired jobs only in a separate, team-reviewed adoption PR.

Local shell validation:

```bash
shellcheck ci-operator/step-registry/datadog/junit/upload/datadog-junit-upload-commands.sh
```
