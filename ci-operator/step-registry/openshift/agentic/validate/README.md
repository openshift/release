# Agentic PR validation

`openshift-agentic-prepare-validation` captures the intended behavior of one PR
and writes a checked plan. `openshift-agentic-validate` runs that plan against the
workflow's disposable cluster. `openshift-agentic-validate-tools` runs a plan against
CI-built tools in an isolated workspace. Both publish evidence, results, Markdown
and JUnit.

The production Python runner lives beside this file. Its supervisor and relay
entrypoints share the registry component so rehearsal discovery resolves them
to the existing reference.
Both registry steps are owned by test platform through the `dptp` owner alias.

## Prebuilt runner image

The release repository's `agentic-validation-image` CI variant builds the runner
from the production helper and promotes it to `ci/agentic-validation:latest`
after merge. CI also publishes a commit-specific tag. The rehearsal and
component jobs consume the published image so the code running with Jira and
model credentials comes from the merged release repository. A rehearsal of
registry changes does not rebuild the Python runner.

The runner installs Python 3.12, bash, Git, diffutils, gzip and jq on the
existing nested-podman image and copies `oc` from the CLI image. The supervisor
runs the command container by its immutable local image ID.

## Preparation

1. `tested_pull_request` validates the repository, PR number and tested SHAs from
   `JOB_SPEC`. `capture_pull_request` fetches its title, description and exact diff.
2. `capture_issue` reads each linked issue's summary and description from
   `https://redhat.atlassian.net`. Validation instructions and acceptance criteria
   are read from that text. A retrieval failure is recorded and PR fallback is
   attempted; an overall deadline remains fatal.
3. `generate_plan` requests schema-constrained JSON for focused checks, attaches
   trusted source metadata, validates every check, and computes the plan hash.
   Ready plans rejected by validation receive at most two correction attempts.
   Correction feedback repeats the selected scope and exact source-page URLs
   alongside the rejected field; it does not repeat private issue bodies.
   Plans declaring unresolved gaps remain fatal and are not forced into readiness.
   Readiness means that the plan is executable; installation and runtime
   prerequisites are verified by execution, not by planning.
   Response-schema constraints require nonempty check fields and restrict
   citations to captured page URLs, with optional criteria or section suffixes.
   The validator independently requires the captured Jira issue URL
   for Jira checks and the captured PR URL for PR checks. Inferred checks cite
   one of those captured pages; site roots and unrelated pages are rejected.
   Product prerequisites exclude model access, image publication and CI setup.
   Plans allow up to six assumptions, six prerequisites per check and twelve
   product actions per check; generation and validation enforce these bounds.
   The citation pattern permits the complete page path and section even when
   a structured-output backend treats its regex as a full-string match. It
   excludes quotes and line breaks so decoding can terminate the JSON string.
   PR Git revisions identify CI source; deployed image identities are supplied by
   the execution supervisor and must not be invented during planning.
4. `write_plan` writes `validation.json`, `validation.md` and public source
   references to SHARED_DIR and the artifact directory. Private source bodies and
   unchecked model-supplied gaps are not published.

Plans describe issue requirements, so source issues must be suitable for public
CI artifacts even though the raw issue bodies are not published.

Jira requirements take precedence over PR inferences. Each check identifies its
requirement source, prerequisites, actions, expected observation and evidence.
Empty plans, ambiguous scope and incomplete issue coverage stop preparation.

`VALIDATION_SCOPE` can explicitly select a public deliverable within a broader
issue or epic. Requirements within that deliverable remain mandatory. The scope
is captured in trusted source metadata, included in the plan hash, and rendered
in both the plan and result report. A scoped pass does not establish completion
of the entire epic. Without this setting, preparation covers the whole issue.
Rejection reports distinguish unsupported fields, a plan not marked ready, and
unresolved gaps without publishing private rejected source text.

`VALIDATION_INCLUDE_DIFF` defaults to `true` for component PRs. The release-repo
rehearsals set it to `false`: their diff defines the CI runner rather than the
installed router product under test. Planning still retrieves Jira and the PR's
concrete product procedure. `sources.diff_included` records this explicit choice
in the plan hash, Markdown and execution reports. This avoids treating the
planner's own source code or prompt examples as product validation actions.

## Execution and reporting

Both phases print a startup message immediately. Preparation logs source-capture
and model-generation progress, then prints the checked `validation.md` plan or
a safe failure reason. Raw Jira descriptions, model prompts and credentials are
kept out of the log.

1. `load_plan` checks the hash, rendered Markdown and job revision.
2. `prepare_cluster` flattens the target kubeconfig and verifies that a ready
   container runs the tested payload component digest. Execution receives those
   verified namespace, Pod and container identities as discovery context. The
   tools path stages the named executables in a private directory, records their
   digests in `tools.json`, and mounts them read-only at `/tools`. Neither path
   executes a staged tool in the supervisor. A plan is bound to its execution mode.
3. `Execution.run_command` first checks generated shell with `bash -n` inside the
   sandbox. Syntax errors are retained in `command-rejections.json` and returned
   for repair; they are not product observations or pass/fail evidence. A check
   with rejected shell needs a new observation before recording a product result.
   Valid commands run with a bound and publish sanitized output.
   Command text is retained before execution; command timeouts
   preserve partial output and an unable-to-verify result. The execution prompt
   states the 90-second command deadline and requires shorter individual waits.
   `Execution.record_result` accepts one immutable outcome per
   check and verifies that its referenced evidence exists and belongs to it.
4. `finalize` fills in unexecuted checks and writes JSON, Markdown and JUnit from
   the same outcomes. Product failures take precedence over unfinished checks.
   Only complete passing checks without a runner error produce exit code zero.
   It also prints `report.md` to the build log on success or failure, including
   the overall outcome, each check's observations, evidence paths and any runner
   error. The artifacts retain `report.md`, `results.json` and command evidence.

The execution agent does not fetch more issues or change the implementation.
Results are pass, fail or unable to verify; reports describe the limits of the
observations, including requirements inferred without Jira.

## Job settings and limits

The configurable inputs are model endpoint and model IDs, credential locations,
the payload component to verify, the execution turn limit and the overall deadline.
Jira's origin is fixed. There is no custom acceptance-field setting or token-budget
setting. Model requests have fixed implementation limits of 512 KiB input,
16,384 output tokens for preparation and 4,096 output tokens for execution.
The preparation limit includes reasoning and the complete structured plan;
truncated responses cannot pass. Metrics retain the limit and service-reported
token usage.
Preparation requests allow 180 seconds for reasoning and the structured plan;
execution requests allow 90 seconds. The overall phase deadlines still apply.

Model HTTP 429 responses retry the same inference request at most three times,
waiting 60, 120 and 240 seconds, or longer when `Retry-After` requests it.
Both seconds and HTTP dates are supported. A requested wait above 300 seconds
stops the run; the overall phase deadline still applies during waits.
Retries are logged and counted in metrics. Other HTTP errors fail immediately.
Commands are executed only after a complete successful model response, so
retrying inference does not repeat a cluster command.

`VALIDATION_EXECUTE_REASONING_EFFORT` optionally sends the standard
`reasoning_effort` field for a supporting execution model. Empty omits the field;
planning is unaffected. The selected effort is recorded in metrics, and the
fixed response limit is unchanged.

Both steps default to `NVIDIA-Nemotron-3-Super-120B-A12B-BF16`.
The corporate endpoint passed native tool calling, a unique tool-result round
trip and schema-constrained output checks with the CI credential. The client
uses standard `tool_choice=auto`: execution still requires native calls while
checks remain, complete responses and observations for every result. A prose-only
response cannot pass. Forced tool selection exhausted the output limit on this
endpoint; automatic selection returned complete native calls within that limit.

`VALIDATION_PREPARE_TEMPERATURE` and `VALIDATION_EXECUTE_TEMPERATURE` default to
`1`; the corresponding `VALIDATION_PREPARE_TOP_P` and `VALIDATION_EXECUTE_TOP_P`
default to `0.95`, following the selected model's
[model card](https://huggingface.co/nvidia/NVIDIA-Nemotron-3-Super-120B-A12B-BF16).
Each field can be empty to use provider defaults. Temperature accepts 0 through 2;
top_p accepts values greater than 0 through 1. Metrics retain the selected fields,
and logs identify the model and each request without printing reasoning traces.
The credential is provisioned as `test-platform-infra/agent-validation-model/token`.

The same credential group must contain `ca-bundle`, obtained from Red Hat's
official corporate CA distribution. `VALIDATION_MODEL_CA_FILE` defaults to that
mounted file. The model client adds it to system trust and continues to verify
certificates and hostnames. The corporate CA stays in the credential store and
outside generated command containers. Set this parameter empty when using an
endpoint that needs only the system CA bundle.

`VALIDATION_TIMEOUT_SECONDS` is measured in **seconds**:

| Phase | Default | Meaning |
|---|---:|---|
| Prepare | 600 | 10 minutes, including source retrieval |
| Execute | 2700 | 45 minutes for the complete execution |
| Each sandbox command | 90 | Fixed command deadline |

The registry step timeout leaves extra time for reporting and cleanup. The
execution agent has at most 40 model turns by default. Requests reject redirects
and non-HTTPS endpoints. Native Chat Completions function tools are required for
execution; a text-only answer cannot pass.

Preparation requires `json_schema` response formatting. Execution requests required
native function calls, binds check-ID enums to the captured plan, and exposes result
recording only after command evidence exists. The sandbox checks for `oc` and `diff`
and creates `/work/evidence` for command scratch files; report evidence is still
captured separately by the supervisor.

## Cluster and credential boundaries

Generated commands run in a networkless, read-only nested container with dropped
capabilities, no-new-privileges, resource limits, and bounded writable tmpfs mounts.
The 512 MiB `/work` mount accommodates the router extension's compressed archive
and extracted executable; the command container remains limited to 1 GiB memory.
Only the target kubeconfig and API-broker Unix socket are mounted. The supervisor
retains model and registry credentials; preparation alone receives Jira credentials.
Registry authentication is passed explicitly to payload inspection and image pulls.
The broker permits CONNECT only to the assigned API's pre-resolved addresses.

The broker does not isolate workloads created through the cluster API. Those
workloads retain the assigned cluster's network access and API permissions.
The optional AWS consumer uses ordinary IPI networking; it does not establish
infrastructure-level egress isolation for privileged or host-networked workloads.

## Verification

The manual, optional `aws-ipi` job in
`ci-operator/config/openshift/release/openshift-release-main__agentic-rehearsal.yaml`
installs an OpenShift 5.1 nightly on AWS with `ipi-aws` and the
`openshift-org-aws` cluster profile. Its current case is NE-2126 / router PR #867:
the router test extension must be a raw gzip-compressed executable.
After cluster installation, the job runs the generic
`openshift-agentic-prepare-validation` and `openshift-agentic-validate` references.
The preparation step captures the Jira issue and PR procedure; the execution
agent generates commands to check the selected requirements. The router's
archive path, packaging expectations and test-discovery assertions belong to
that example procedure. The reusable steps contain no extension-specific checks.
Execution uses the installed cluster's kubeconfig and verifies the deployed
`haproxy-router` payload digest. The inherited `ipi-aws` post chain gathers and
destroys the cluster, including when validation fails.

The job's explicit scope selects PR #867's packaging deliverable within NE-2126;
it does not attempt to certify every goal of the automation epic.
The optional `prepare` job runs the real Jira preparation reference with the same
scope and no cluster allocation. Use
`/pj-rehearse pull-ci-openshift-release-main-agentic-rehearsal-prepare` to inspect
the plan before starting the full AWS job. A passing preparation job establishes
source capture and plan generation only. The AWS job independently runs both
agentic references against its installed cluster.
Temporarily put a suitable cluster issue's Jira key in the release PR title and
trigger `/pj-rehearse pull-ci-openshift-release-main-agentic-rehearsal-aws-ipi`.
Inspect `sources.json`, `validation.md`, deployment verification, command evidence,
`report.md`, results and JUnit. Restore the title after source capture. The runner
generates Markdown from the issue description; it does not download an existing
`validation.md` attachment. This release job tests the selected nightly's behavior;
it does not build a product component from the release repository's PR diff.

Wait for the runner image to be promoted before starting a rehearsal that needs
new Python code. The runner needs nested Podman and access to the corporate
model endpoint. The ci-tools pilot uses the repository’s usual build cluster,
which currently provides both capabilities. The corporate endpoint requires a
trusted CA.

## Project image workflow

`openshift-agentic-validate-images` is the optional ci-tools presubmit. The
planner reads the PR and its diff and selects an image for each check from the
repository’s ci-operator project image definitions. The execution step waits
for the ordinary `images` job to publish those images in the shared
ci-operator namespace. It verifies that each published image matches the
pipeline digest and records the pull specs in `images.json`. If the image job
is missing, failed, or does not publish a selected image within the wait limit,
the affected check is unable to verify.

Each invocation uses a fresh networkless container with text fixtures under
`/fixtures` and a writable `/work`. The runner collects arguments, output, and
exit status as evidence. Image execution has no cluster access or credentials.
Changes whose behavior requires a live cluster need the cluster workflow.

## Tools workflow

Use `openshift-agentic-validate-tools` with the CI-built image as the
`VALIDATION_TOOLS_IMAGE` dependency. Set `VALIDATION_TOOLS` to the executable
basenames and `VALIDATION_TOOLS_DIR` to their directory in the image. The
supervisor copies the executables from a stopped container without running it.
The existing CLI rehearsal uses this path to test a released `ci-operator-prowgen`
with local fixtures. The tools sandbox receives no
payload image, kubeconfig, API broker, or provisioning credentials.

The tools workflow uses Granite for structured planning and Qwen at low
reasoning effort for execution. Job authors can override the model settings.

The release repository's manual `cli-smoke` rehearsal uses the published prowgen
binary and demonstrates the two WAVE phases with a small configuration fixture.
The `ci-tools` job instead runs the binary built from the PR under test.

## Optional component pilot

Add the `agentic-validation` base image to the component's CI config, using the
commit-specific tag for the pilot. In a manual job with `optional: true` and
`always_run: false`, use the component's existing ephemeral-cluster workflow.
Set `VALIDATION_COMPONENT` to the payload tag built from the component PR and
run both WAVE references after provisioning. Keep the workflow's teardown steps.

Start with one public Jira requirement and compare a known-broken payload with
the fixed PR payload using the same acceptance criteria. Review the plan and
expected observations, verify the deployed digest and inspect the evidence and
teardown for both runs before treating the pilot outcome as reliable.

Live corporate-model probes verified schema-constrained planning from Jira and
real-container pass/fail observations with retained evidence. Plan quality and
complete acceptance-criterion coverage still need review; these probes are not a
known-broken/fixed demonstration on an OpenShift cluster.
