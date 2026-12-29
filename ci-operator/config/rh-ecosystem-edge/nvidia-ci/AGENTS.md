# nvidia-ci reporting rules

These instructions apply only to the `rh-ecosystem-edge/nvidia-ci` configuration in
this repository. Do not apply them to other component repositories.

- The repository-wide Slack rule in
  `core-services/prow/02_config/rh-ecosystem-edge/nvidia-ci/_prowconfig.yaml`
  reports `failure`, `error`, and `aborted` postsubmits and periodics to
  `#wg-nvidia-gpu-nno-operator-ci`. Do not add `presubmit` to
  `job_types_to_report`.
- Presubmit alerts are opt-in per test. Every nvidia-ci presubmit must include the
  reporter configuration below except presubmits whose generated job name ends in
  `-images`, `-lint`, or `-unit-test`. Leave those exceptions without
  `reporter_config`; in particular, do not set `images.reporter_config`.
- For a scheduled test that also generates a presubmit, set
  `report_presubmit: true` so both job types report.
- When adding a new `nvidia-gpu-operator-e2e-<variant>` test, include this
  reporter configuration in its source test entry:

```yaml
reporter_config:
  channel: '#wg-nvidia-gpu-nno-operator-ci'
  job_states_to_report:
  - failure
  - error
  - aborted
```

- Edit only `ci-operator/config/rh-ecosystem-edge/nvidia-ci/`; never hand-edit
  `ci-operator/jobs/rh-ecosystem-edge/nvidia-ci/`. Run `make update` and commit
  the source and generated changes together.
- Before submitting, verify that generated `reporter_config.slack` blocks use the
  channel and states above, appear on every non-excluded presubmit, and do not
  appear on generated `images`, `lint`, or `unit-test` presubmits.
