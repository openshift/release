# Manifest-driven PR evals

The opt-in `openshift-claude-agent-eval-manifest` workflow reads `evals.yaml`
at the root of the repository under test. After one ci-operator job enrolls
that repository, contributors add evals through its manifest, eval YAMLs,
and cases, without another openshift/release test entry for each eval.

This implements the independent manifest PR workflow for PIXAA-23. The new
workflow uses a Python runner; the existing `openshift-claude-agent-eval`
workflow retains its original commands and environment interface unchanged.
PIXAA job/image wiring and seed evals/docs are separate tasks. Existing
workflow migration and periodic/manual eval execution are out of scope.

## Manifest contract

`manifest_runner.py` validates the contract; there is no separate JSON schema.

```yaml
evals:
- config: sdlc/plugins/sdlc-core/evals/eval-foo.yaml
  eval_cases_dir: sdlc/plugins/sdlc-core/evals/cases/foo
  run: pr
  parallelism: 5
  max_turns: 2500
  setup_script: sdlc/plugins/sdlc-core/evals/scripts/setup-foo.sh
  triggers:
  - sdlc/plugins/sdlc-core/
  - evals.yaml
```

`config`, `run`, `parallelism`, and `max_turns` are required; the latter two
are positive integers. `setup_script` and `eval_cases_dir` are optional.
`run` accepts `pr`, `periodic`, or `manual`. This workflow executes only `pr`
entries; other recognized modes are logged and skipped, without setup or model
calls. A manifest containing only non-PR entries is a successful no-op.
`triggers` is a nonempty list of literal paths for `run: pr`; it is
optional for other modes. Unknown modes are invalid. `evals: []` is valid.
Unknown fields, duplicate YAML keys/configs, invalid types, missing paths,
and paths escaping the repository fail before any model calls.

Paths are relative to the repository root, without `./` or `..`. Triggers
use OR semantics and match complete path segments: `skills/foo` and
`skills/foo/` both match that path and its descendants, but not
`skills/foobar/` or `skills/foo-2/`. A file trigger such as `evals.yaml`
does not match `evals.yaml.bak`.
They are not globs or regular expressions. Include configs, cases, setup,
and shared dependencies as appropriate. Include `evals.yaml` explicitly if
manifest edits should trigger an eval; it has no implicit trigger behavior.

Changed files come from Prow and GitHub, not from Git history in the
checkout. Prow's `JOB_SPEC` names the repository and each pull request head
the job tested (`refs.org`, `refs.repo`, `refs.pulls[].number/.sha`). For
each pull request the runner reads `GET /repos/{owner}/{repo}/pulls/{number}`,
fails unless its `head.sha` is the commit the job tested and, when `JOB_SPEC`
names `refs.base_ref`, its `base.ref` is still that branch, then lists
`GET /repos/{owner}/{repo}/pulls/{number}/files` (100 per page), the endpoint
Prow's `run_if_changed` uses. Renames include both paths, as with
`git diff --no-renames`; deletions count as changes; paths are relative to
the repository root. GitHub lists at most 3,000 files per pull request: a
larger pull request, or a listing shorter than the pull request's
`changed_files`, is an error rather than a partial selection, and so is a
head or base that changes while the files are read. A batch job selects from
the union of every pull request's files.

GitHub compares a pull request head with its merge base on the base branch,
not with the merged checkout the job tests. The lists usually agree. GitHub
may list more (e.g. a change the base branch already contains), which can
run an extra eval. It can also miss a path: if the base branch renamed a file
after the pull request branched and the pull request edits that file, GitHub
lists the old path while the merged checkout changes the renamed one, so an
eval triggered only by the new path is not selected. Rebasing the pull
request onto the current base branch closes the gap. Conservative selection
for base-side renames is not implemented.

A missing or invalid `JOB_SPEC` or a failed lookup is an error, reported in
JUnit before harness installation, setup, or Claude calls; rate-limited and
transient failures are retried a bounded number of times. No match exits 0
with a zero-test JUnit file, without setup, harness installation, or Claude
calls.

The API calls authenticate with the token at `GITHUB_TOKEN_PATH`; redirects
are followed only within `https://api.github.com`, so the token is never sent
to another host or over plain HTTP. GitHub
answers 404 for a private repository the token cannot read, so a 404 fails
with a message naming `GITHUB_TOKEN_PATH`: the token must be able to read the
consumer repository's pull requests. Public repositories also work without a
token, subject to a low shared rate limit.

Rehearsals never diff the wrong repository. The changes considered are those
of the ref Prow checks out as the working directory: the first `JOB_SPEC` ref
with `workdir: true`, otherwise `refs`. A pj-rehearse rehearsal sets `refs` to
the openshift/release pull request and adds the consumer repository as a
`workdir` extra ref without pull requests, so it has no PR diff for the
consumer: the runner logs `NO-PR` and selects nothing, exiting 0 with a
zero-test JUnit file. The openshift/release pull request's files are never
matched against the consumer's triggers. A green rehearsal therefore shows
only that the step starts and selects; it does not run the harness. Hidden
(private) jobs are never rehearsed.

### Changed-case selection

`eval_cases_dir` is optional. Omit it to run the complete dataset whenever an
eval is selected; providing it enables the case selection behavior below.

After triggers select an eval, `eval_cases_dir` allows case-only changes to
select exact case IDs via `--cases`. IDs are sorted, deduplicated names of
immediate subdirectories, including cases with changed nested fixtures.
The directory must match the eval YAML's `dataset.path`, resolved relative
to the base config at the root of its `extends` chain (e.g. `cases/foo` in the
example). The eval YAML is not rewritten.

The provisional policy, pending task-owner confirmation, is:

- Only individual cases change: run those cases.
- A trigger-matching change is outside individual cases: run the full dataset.
- For an already-selected eval, edits to the manifest, setup script, original
  config, or any inherited base/intermediate config force a full run, even when
  those paths are absent from its triggers.
- Shared files or removed/renamed case directories force a full run. Removing
  a fixture inside a surviving case selects that case. A missing entire
  `eval_cases_dir` is a configuration error.
- Without `eval_cases_dir`, run the full dataset.

The field adds no implicit triggers. Unrelated changes do not force a full
run. This policy lives in `select_cases()` so it can be revised independently.
Changing a base or intermediate config does not select an eval; add every
configuration file that should trigger an eval to that entry's `triggers`.

## Configuration ownership

The manifest owns parallelism and setup. Setup runs once per selected eval
from the repository root; stdout becomes that eval's `EVAL_SNAPSHOT_DIR`.
Write setup diagnostics to stderr. Each eval receives a fresh environment.

**Turn-limit clarification:** `max_turns` currently limits the outer Claude
session running `/eval-run`. The ticket
says "per case", but the current harness exposes no per-case max-turns
argument. Strict per-case enforcement requires a coordinated harness change.

The harness receives the original eval YAML. Its `models.skill` supplies
`--model`; budget, timeout, judges, thresholds, permissions, effort, and
dataset remain harness-owned. In case mode, `execution.max_budget_usd` limits
each case invocation, not total CI spend or judge/orchestrator calls.
`CLAUDE_MODEL` chooses the outer orchestrator model.

The manifest runner resolves `agent-eval-harness` at job start: the latest
published release from the public GitHub `releases/latest` API — never the
moving `main` branch, which may be broken mid-development. The API call uses
the mounted `GITHUB_TOKEN` when present, only to lift unauthenticated rate
limits. `EVAL_HARNESS_REVISION` overrides the resolution with an exact release
tag such as `v1.62.0`, e.g. to bisect a harness regression across releases;
unset means latest. Branches and commit SHAs are rejected. The runner makes a
shallow clone of exactly the resolved tag (`git clone --depth 1 --branch
<tag>`), verifies the checkout is that tag's commit, and uses that checkout
for configuration resolution, the Claude plugin, and regression scoring. The
resolved tag and its commit SHA are recorded in `runner/harness-install.log`,
so every run stays traceable to an exact commit. The runner resolves
selected configs with the harness's `load_raw()` and `EvalConfig.from_yaml()`
APIs, so `extends`, inherited values, list merging, and `!replace` follow the
harness's rules. Resolution happens once, at preflight; the orchestrator runs
with write access to the checkout, so scoring uses the preflight thresholds
rather than re-reading the eval YAML. The original overlay path remains the
eval identity and the `/eval-run --config` argument. Preflight also records the
harness's `EvalConfig.eval_name()` (the skill under test, else `name`, else the
file stem), because the harness scores, reports, and preflights a run under
`AGENT_EVAL_RUNS_DIR/<eval_name>/<run_id>`.

The harness resolves relative `extends` references from each file and resolves
`dataset.path` from the base config at the root of the chain. Every config in
the resolved chain must be an existing file inside the consumer checkout.
Selected configs are preflighted after the harness checkout is prepared and
before any setup script or model call. A malformed manifest or failed Git diff
still fails before harness preparation; a config overlay error is reported
after harness preparation, with a per-eval `config-resolution.log`.

`thresholds`, when present, must map judge names to mappings of scoring limits.
Omit it or use `{}` for no thresholds; null and other non-mapping shapes are
rejected during config preflight, before setup or model calls. The harness
still interprets the scoring limits. Configs use the harness loader whether or
not they contain `extends`.

The new step exposes no legacy scheduling/runner overrides. `EVAL_DISCOVER`,
an explicit non-default `EVAL_CONFIG`, and `EVAL_EXTRA_ARGS` are rejected.
Other legacy runner overrides do not override manifest/eval settings.
Existing jobs continue to use the unchanged `openshift-claude-agent-eval` workflow.

## CI integration

Select `workflow: openshift-claude-agent-eval-manifest` and supply its
`claude-ai-helpers` image with the consumer repository's files at
`EVAL_WORKDIR`: the directory containing `evals.yaml` and the files it
references. No Git metadata or history is required; changed files come from
`JOB_SPEC` and the GitHub API, and Git is used only to clone the harness. An
unset or empty `EVAL_WORKDIR` defaults to the current working directory; set
it explicitly when the checkout is elsewhere. Relative overrides resolve from
the starting directory. The runner does not search for another checkout or
fall back to `/opt/ai-helpers`.
No `EVAL_MANIFEST` flag is needed.

This workflow supports presubmit jobs, including Tide batch runs of a required
presubmit. Prow job configuration controls
whether PR creation, new commits on an open PR, or a manual test request
starts a job. Manually triggering a presubmit still uses `run: pr`; it does
not require a manifest `run: manual` mode. Postsubmit and periodic jobs are
not supported by this runner.

The job uses `skip_if_only_changed` for broad filtering and the manifest for
precise selection. Skills are Markdown, so do not exclude all `*.md` files.
The step reuses the existing Vertex/GitHub credential mounts, Python/PyYAML,
and `/opt/ai-helpers/plugins/prow-agent/scripts/extract_metrics.py` for AutoDL.
This extractor remains an image dependency, independent of the checkout path.

## Results

JUnit names and failure diagnostics render XML 1.0-illegal characters as visible
`\uNNNN` escapes. The writer re-parses the XML before publishing it; raw
diagnostics remain unchanged in the JSON summary and logs.

Evals run sequentially; parallelism applies to cases within each eval.
Each gets a unique run ID. Artifact directory names combine the config basename
and a path hash, so configs with the same basename remain separate:

```text
ARTIFACT_DIR/
  junit_claude-eval.xml
  claude-session-metrics-autodl.json  # when metrics are available
  evals-summary.html
  evals-summary.json
  runner/harness-install.log
  claude-sessions.tar               # when Claude sessions exist
  evals/<artifact_name>/
    config-resolution.log
    report-summary.html
    summary.yaml
    run_result.json
    claude-eval.log
    setup.log                       # if setup ran
    regression.log                  # if scoring ran
    metrics.log                     # if metrics extraction was attempted
    eval-run.tar
    stray-runs.tar                  # only if the harness-named run was missing
```

The static index links available artifacts and reports selected evals as passed,
failed, or not run. No matching evals and configuration errors also produce an
index. HTML reports retain the `-summary.html` suffix for Prow display.
`evals-summary.json` is the agent-readable summary (`schema_version: 1`). It
contains the overall `status`, counts (`selected`, `passed`, `failed`, `not_run`),
runner/reporting `errors`, and an `evals` array with each config, artifact name,
run ID, status, failure, directory, available artifact paths, and `warnings`: the
deduplicated Python warnings the harness emitted while loading the config (empty
when none; also printed as `WARN` lines). Warnings never change a status. Paths are raw
paths relative to the summary directory, not URLs. Missing run IDs, failures,
and directories are `null`; missing files are omitted. Status is `failed` when
any eval or runner/reporting error fails, `not_run` while selected evals remain
unattempted, `passed` when all selected evals pass, or `no_evals` when none were
selected without errors. It is written for no-match and configuration failures
too. Generating this summary makes no model calls.
The HTML index renders that JSON with a deterministic template. It reuses the
colors, typography, status chips, cards, and theme controls from the
[agent-eval-harness report template](https://github.com/opendatahub-io/agent-eval-harness/blob/3c4165bbfdd4a20f4472eec9c1c85e62f5167fba/skills/eval-run/scripts/report.py)
(Apache-2.0; see the repository LICENSE), with layout changes for multiple evals.
The template, CSS, and scripts are bundled into the commands file and rendered
inline; the report needs no CDN, network fetch, or model call. Detailed harness
reports remain unchanged. To re-render a saved summary beside its artifacts:

```sh
python3 hack/claude-agent-eval/eval_report.py /path/to/evals-summary.json /path/to/evals-summary.html
```

When embedded in Prow's HTML lens, the index uses the lens's artifact path to
open files and directories in the OpenShift artifact browser in a new tab.
When opened directly or downloaded with its artifacts, links remain relative.
The eval's child processes receive its own directory as `ARTIFACT_DIR`; setup
scripts can write additional diagnostic files there. JUnit and AutoDL metrics
remain aggregated at the job root.

Each archive contains only the current eval's harness run under `run/`, including
partial results on failure. It uses an uncompressed `.tar` so CI artifact
processing preserves the filename used by the index. Other evals and historical
runs are not archived.
Files for stages that never ran are absent; the index only links existing files.
JUnit contains one testcase per attempted eval, not per dataset case.

After all evals, the runner archives the Claude projects directory
(`$CLAUDE_CONFIG_DIR/projects`, else `~/.claude/projects`) to
`claude-sessions.tar` at the job root, best effort, and the
`openshift-claude-post` step then writes `continue-session-summary.html`
so a session can be resumed locally with `/ci:continue-session <prow-url>`.

Setup/process failures, incomplete results, and failed deterministic harness
regression checks fail the eval; subsequent evals still run. Any failure
fails the step. Deadline-expired evals are recorded as failures. SIGTERM/SIGINT
stop scheduling and terminate child processes while preserving available artifacts
when possible. Collection or archive failures fail that eval, retain existing
logs, and allow subsequent evals to run.
Ordinary unexpected exceptions also fail the affected eval. Success requires
completed execution and finalization; an empty error list alone is insufficient.
Report writers are attempted independently, and reporting errors fail the step.
Diagnostics UTF-8 cannot encode are published escaped, and a failed write
leaves no `.tmp` file behind.
After the orchestrator exits, the runner reads the run only from
`AGENT_EVAL_RUNS_DIR/<eval_name>/<run_id>`, the directory the harness's own
`score.py` and `report.py` use. A link there is followed if it stays inside the
runs directory. Directories the orchestrator created under another guessed name
(for example the config `name`), whether links or `cp -r` copies, never identify
the run; when the expected directory is missing, the failure lists them and
their contents are archived as `stray-runs.tar` for diagnosis only. The regression check reads `summary.yaml` from that verified physical
run directory and applies the thresholds resolved at preflight with the
cloned harness's `detect_regressions()` rules; an eval YAML edited during the
run cannot change its own verdict. Missing summaries or thresholded judges
still fail the eval. If the step deadline passes before scoring, the eval
fails as deadline-expired rather than as a scorer timeout.
Before scoring, `run_result.json` must show that the harness ran exactly the
preflight-resolved config chain, `models.skill` model, skill, and case set:
the requested `--cases`, or every subdirectory of `dataset.path` for a full
run. An edited copy of the config, missing or unexpected cases, a non-`case`
execution mode, or any absent field fails the eval.
Python emits AutoDL metrics for orchestrator and harness model usage;
metrics failures remain warnings and do not replace the eval verdict.
An unreadable, truncated, or non-mapping `run_result.json` and non-integer
turn counts are logged as warnings; the orchestrator rows are still written and
the affected harness counts are treated as unavailable.
Harness model rows count only turns explicitly attributed to that model. Missing
or null counts omit the row's `num_turns` field (unavailable); explicit zero counts
remain `"0"`. The `int64` schema stays unchanged: AutoDL columns are optional,
and omission does not claim zero turns. Do not coalesce missing counts to zero
when displaying or averaging per-model turns. Any run-total turns not covered
by known model counts appear
once in an accounting-only row with an empty `model` and
`terminal_reason: unattributed_turns`, without additional cost, tokens, or duration.
The original availability information remains in `run_result.json`. When no run
total is available, only known model counts are emitted. Known counts are never
replaced by a smaller or inconsistent run total. A known zero run total is also
preserved once when all per-model counts are unavailable.

The [AutoDL format](https://github.com/openshift/origin/blob/4bf055776bfdbd08af6e622ce20104f9600716b1/pkg/dataloader/types.go)
defines optional schema columns and string-valued rows. The
[loader](https://github.com/neisw/ci-data-loader/blob/ecb7ce971901f4a8f472c74cab944e02d48a4951/big_query_loader.go#L754)
uploads only present row fields; its schema columns are nullable. Unknown counts
therefore use omission rather than a nonnumeric `"unavailable"` value.

## Development and validation

Edit `eval_config.py`, `manifest_runner.py`, `eval_plan.py`, `eval_changes.py`,
`eval_regression.py`, or `eval_metrics.py`, then run `sync_commands.py`.
It packages these sources into the manifest step's
commands script only; it does not read or write the existing workflow's
commands script. ci-operator ships a commands script's contents, not sibling
Python files from release/hack.
The shell unpacks the files and forwards signals; Python owns orchestration.
This avoids a runtime source download or a shared-image change. Packaging
the runner in an image later would allow removing this generator.

```bash
python3 hack/claude-agent-eval/sync_commands.py
python3 hack/claude-agent-eval/sync_commands.py --check
bash hack/claude-agent-eval/test-container.sh
pylint --rcfile=hack/.pylintrc --ignore=lib,image-mirroring --persistent=n hack
# Optional repo-wide metadata and ci-operator config/registry checks
# (not needed for eval-only Python edits).
make registry-metadata
make validate-step-registry
```

Container tests default to the promoted `claude-ai-helpers:latest` CI image;
set `EVAL_TEST_IMAGE` to an immutable digest to reproduce a particular run.
Set `CONTAINER_ENGINE=docker` to use Docker instead of Podman.
`test-container.sh` runs `run-tests.sh` in that image. The
`claude-agent-eval-unit` presubmit runs the same script, in the same image,
on openshift/release pull requests that change this directory or the
manifest step. The tests run
with network disabled, fake Claude/harness executables, no mounted credentials,
and real Python; they make no model calls and need no fake GNU `timeout`.
The entry point runs from a workdir without `.git`. Its GitHub API calls are
answered by `testing/fake_github.py`, which the test-only
`testing/sitecustomize.py` routes urllib's `OpenerDirector.open` to when that
directory is on `PYTHONPATH` and `EVAL_TEST_GITHUB_FIXTURE` names a fixture;
the runner and its bundle contain no test hook. In-process tests inject the
fake as the API client's opener.
They cover the distributed manifest entry point, eval/case selection,
per-eval setup, and failure reporting. These offline tests do not establish
that the workflow works end to end in Prow with the real harness and models.

For a fast local run (Python 3.9+ and PyYAML):
`python3 -m unittest discover -s hack/claude-agent-eval -p 'test_*.py' -v`.
Run pylint against all of `hack`, as CI does. The separate Python validation
image currently uses Python 3.14 and unpinned pylint; older local versions
may miss checks enforced by CI.

The offline suite uses a fake harness API. Separately, run the contract suite
against a real harness release checkout to verify overlays with the real
parser:

```bash
python3 hack/claude-agent-eval/real_harness_contract.py --harness-checkout /path/to/agent-eval-harness
```

Run the contract suite with Python 3.11+ and the harness's core dependencies
(PyYAML, Jinja2, and truststore). It checks the checkout sits exactly at a
release tag (or at `EVAL_HARNESS_REVISION` when set) and makes no API/model
calls. The default offline suite does not fetch the harness.
