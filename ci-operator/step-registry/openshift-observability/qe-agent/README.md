# openshift-observability-qe-agent

Agentic post-step for OpenShift Observability teams that autonomously triages e2e test failures using Claude Code CLI.

When a test step reports failures, the agent reads a context file from `SHARED_DIR` and the JUnit XML reports from pod-local copies in `QE_JUNIT_DIR` — the wrapper relocates them out of `SHARED_DIR` before Claude starts, because `SHARED_DIR` is a 1 MiB Kubernetes Secret that must not grow while the agent runs — then runs Claude with a team-provided skill to diagnose the root cause and — depending on the skill — attempt remediation (re-run failing tests, propose a fix, write a bug report, etc.).

The step is a **no-op** (exits immediately with no cost) when:
- `AGENT_SKILL` is not set
- `SHARED_DIR/qe-agent-context.json` is absent (the test step did not run, skipped the trap, or was killed at its step timeout)
- `has_test_failures` in the context file is `false` (no test failure was recorded: the tests passed, or the step failed before it had test results)

Claude's full session output (stream-json) is captured to a temporary file and never written to the CI build-log or uploaded to GCS. Two derived artifacts are extracted from it and saved to `ARTIFACT_DIR` after the session completes: a cost/usage record and a tool call audit log (see [Audit artifacts](#audit-artifacts)).

---

## Quick Start

1. Tag your test runner image as `obs-tests-runner` and install Claude Code CLI in it
2. Add the `notify_qe_agent` EXIT trap to your test step script
3. Add `openshift-observability-qe-agent` to the `post:` phase of your CI config, followed by the workflow's own post steps (see the warning below)
4. Set `AGENT_SKILL` to your team's skill name

> **Warning**: a test-level `post:` **replaces** the workflow's post phase. List the workflow's own post steps after the qe-agent step, otherwise the `cucushift-installer-rehearse-*` clusters are never deprovisioned (leaked). Look the steps up in the workflow's `*-workflow.yaml`:
>
> ```yaml
> # workflow: cucushift-installer-rehearse-gcp-ipi (aws, azure and aws-ipi-ovn are analogous)
> post:
> - ref: openshift-observability-qe-agent
> - chain: cucushift-installer-rehearse-gcp-ipi-deprovision
>
> # workflow: generic-claim (the cluster is claimed from a pool and released by ci-operator;
> # the workflow's only post step is `chain: gather`, which is optional, see below)
> post:
> - ref: openshift-observability-qe-agent
> ```

See [Setup](#setup) for detailed instructions.

---

## Agent Persona and Purpose

**Role**: Autonomous QE test failure triage agent for OpenShift Observability operators.

**Goals**:
- Diagnose root cause of e2e test failures (product bug, test issue, flaky test, cluster instability)
- Rerun failing tests to confirm reproducibility and detect flakiness
- Apply minimal test fixes for test issues and export them for human review
- Write structured bug reports for product defects
- Attribute each failure to the suspected introducing product and test commit (git-level attribution, candidates only)
- Produce analysis summaries with evidence citations

**Operational context**: Runs as a CI post-step inside an already-provisioned OpenShift test cluster. The environment is ephemeral — the cluster is destroyed after each job. The agent operates non-interactively with no human supervision during execution. All output is written to files for post-run human review.

---

## Why use this step

The traditional workflow for debugging a CI test failure is:

1. Provision a new cluster (~30-45 minutes)
2. Set up the test environment (operators, dependencies, configuration)
3. Run the failing test suite
4. Inspect logs and iterate

End-to-end this typically takes **1-2 hours of cluster time**, which at OpenShift CI cloud rates is substantially more expensive than the AI API cost — and requires an engineer's attention throughout.

The qe-agent step runs **inside the already-provisioned CI job**, against the cluster that just ran the tests. The environment is already set up. The failing test artifacts are already present. Claude reruns the exact failing tests, collects diagnostics, and produces a root-cause analysis and proposed fix — all autonomously, at a cost of **$3-5 in AI API spend** per run based on observed production runs.

The cost can be reduced further by:
- Implementing cross-run pattern awareness using Sippy to skip analysis for known failures
- Reducing the rerun count in the flakiness confirmation loop
- Switching to a smaller model for simpler triage tasks

Even at the current ceiling of $5, a single qe-agent run replaces most of the value of a 1-2 hour manual debug session on a freshly provisioned cluster.

> **Where to add this step**: Target upstream testing CI jobs first, not the full job matrix. Upstream jobs run against the latest operator and test code, so they surface both product regressions and test issues at the earliest point in the development cycle — exactly where autonomous triage adds the most value. Adding the step to every job (stage, product, multi-arch, disconnected) spreads AI budget across runs where failures are often already understood, and increases noise before the step has proven itself in your environment. Until cross-run pattern awareness via Sippy is implemented — preventing the agent from running against failures that are already known and tracked — keep the step limited to upstream jobs where each failure is more likely to be novel and worth investigating.

---

## Limitations

- **Prompt-level constraints only**: File output paths and scope are enforced by skill instructions (system prompt), not technical sandboxing. The agent _could_ write outside `ARTIFACT_DIR` — the skill tells it not to, but this is not technically enforced.
- **No cross-run pattern awareness**: Sippy integration is not yet implemented. The agent analyzes every failure independently, even if it is a known issue already tracked in Jira.
- **Attribution is a candidate list, not a verdict**: the agent has no known-good baseline and does not bisect. For presubmits the PR under test is the candidate window; for periodic and postsubmit jobs it ranks commits from the last 90 days that touch the code implicated by the diagnosis. For periodic jobs the tested commit is the clone-time `HEAD`, which can be newer than what CI built. PRs from `openshift-priv` mirrors cannot be resolved in the public clone. See [Git-level attribution](#git-level-attribution).
- **`kube-system` namespace access**: The agent is prohibited from accessing `kube-system` via a prompt-level constraint in all skills. This is a soft control — not enforced by RBAC. See [Blast Radius and Risk Profile](#blast-radius-and-risk-profile).
- **Maximum 3 individual test analyses**: When more than 5 tests fail and no common pattern is found, the agent caps analysis at 3 tests.
- **Hard budget and time limits**: `$5 USD` spend cap and `100-minute` wall-clock timeout may truncate analysis of complex multi-failure scenarios.
- **Skill fetch from GitHub main branch**: A bad merge to the skill file or to any of the shared modules could affect agent behavior until reverted. All are fetched at runtime, not baked into the image.
- **No interactive debugging**: The agent runs non-interactively. It cannot ask clarifying questions or request human input during execution.

---

## Setup

There are four things you need to do to adopt this step for your team.

### 1. Tag your test runner image as `obs-tests-runner`

The qe-agent step runs in the same container image used by your test step (`from: obs-tests-runner`). This means the image must have all the tools needed to execute your test suite **and** the Claude Code CLI.

In your `ci-operator/config` file, tag the test Dockerfile build output as `obs-tests-runner`:

```yaml
images:
  - context_dir: .
    dockerfile_path: tests/Dockerfile   # your test runner Dockerfile
    to: obs-tests-runner
```

### 2. Install Claude Code CLI in your test runner Dockerfile

Add one of the following installation blocks to your test runner Dockerfile, depending on the base image's package manager.

#### Debian / Ubuntu (apt)

```dockerfile
# Install Claude Code CLI via signed apt repository
RUN install -d -m 0755 /etc/apt/keyrings \
    && curl -fsSL https://downloads.claude.ai/keys/claude-code.asc \
         -o /etc/apt/keyrings/claude-code.asc \
    && echo "deb [signed-by=/etc/apt/keyrings/claude-code.asc] https://downloads.claude.ai/claude-code/apt/stable stable main" \
         > /etc/apt/sources.list.d/claude-code.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends claude-code \
    && rm -rf /var/lib/apt/lists/*
```

#### RHEL / Fedora / CentOS (dnf)

```dockerfile
# Install Claude Code CLI via signed dnf repository
RUN curl -fsSL https://downloads.claude.ai/keys/claude-code.asc \
         -o /etc/pki/rpm-gpg/RPM-GPG-KEY-claude-code \
    && rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-claude-code \
    && echo -e "[claude-code]\nname=Claude Code\nbaseurl=https://downloads.claude.ai/claude-code/rpm/stable/\$basearch\nenabled=1\ngpgcheck=1\ngpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-claude-code" \
         > /etc/yum.repos.d/claude-code.repo \
    && dnf install -y claude-code \
    && dnf clean all
```

### 3. Add the `notify_qe_agent` EXIT trap to your test step script

`SHARED_DIR` only propagates **flat files** between steps — subdirectories created in one step's pod are not visible in subsequent post step pods. The trap below writes the context file, and (when there are failures) JUnit XMLs, as flat files to `SHARED_DIR` on exit, regardless of whether the test step passed or failed.

The snippet below is a skeleton: the copy block is left empty on purpose. Add the function and trap near the top of your test step `*-commands.sh` script, before any test execution, and fill in the copy block for your suite's reports — the openshift-observability-logging-e2e-tests step is the reference implementation:

```bash
# Write a flat context file and JUnit XMLs to SHARED_DIR for the
# qe-agent post-step. SHARED_DIR only supports flat files (no subdirectories);
# subdirs are not propagated between steps.
function notify_qe_agent() {
    local has_failures=false
    grep -rqE '<(failure|error)[ >]' "${ARTIFACT_DIR}" 2>/dev/null && has_failures=true

    # Copy the JUnit XMLs only when there are failures: the qe-agent step
    # skips itself when has_test_failures is false. SHARED_DIR is a 1 MiB
    # Kubernetes Secret shared with the files earlier steps wrote, and going
    # over the limit fails this step after the tests already ran, so reduce
    # the copies — at minimum strip <system-out>/<system-err> from passing
    # testcases, the agent only reads failing ones — and drop the copies if
    # they still do not fit a 700 KiB budget. The full reports stay in
    # ARTIFACT_DIR, where Prow uploads them for humans.
    local junit_copied=0
    local junit_truncated=false
    if [[ "${has_failures}" == "true" ]]; then
        # Reduce and copy the XMLs here; the openshift-observability-logging-e2e-tests
        # step has a reference implementation (xsltproc).
        :
    fi

    cat > "${SHARED_DIR}/qe-agent-context.json" <<EOF
{
  "step_script_ref": "<org>/<repo>/path/to/your-commands.sh",
  "has_test_failures": ${has_failures},
  "junit_truncated": ${junit_truncated},
  "junit_full_report": "<ARTIFACT_DIR>/junit_your_report.xml",
  "env": {
    "EXAMPLE_VAR": "${EXAMPLE_VAR:-}"
  }
}
EOF
    echo "QE agent context and ${junit_copied} JUnit XML(s) written to SHARED_DIR (has_test_failures=${has_failures})"
}
trap notify_qe_agent EXIT
```

Replace `step_script_ref` with the path to your commands script relative to the repository root, set `junit_full_report` to your JUnit report path under `ARTIFACT_DIR`, and populate `env` with any variables the skill needs to re-run or reproduce the failure.

> **Note on JUnit XML size**: `SHARED_DIR` is backed by a Kubernetes Secret with a 1 MiB limit shared across all files, and the kubeconfig, proxy settings and other files that earlier steps wrote count against it. A Secret over the limit is rejected only when the step pod exits, so it fails the test step **after** the tests already ran. Copy JUnit XMLs only when there are failures (this step skips itself otherwise), reduce the copies to keep them small — at minimum strip `<system-out>`/`<system-err>` from passing testcases, the agent only reads failing ones (the openshift-observability-logging-e2e-tests step does this with xsltproc) — and drop them if they still do not fit a 700 KiB budget. Record any degradation in `qe-agent-context.json` (`junit_truncated`, `junit_full_report`) so the agent knows what it is missing and where humans find the full report. Do **not** copy binary artifacts such as Cypress screenshots.

> **Optional, the test output**: when the JUnit reports have only the assertion error, as with chainsaw, also write the console output of the tests to `${SHARED_DIR}/qe-agent-test-output.log.gz`, only when there are failures, and only when `SHARED_DIR` stays below 700 KiB with it. The wrapper unpacks it to `${QE_JUNIT_DIR}/qe-agent-test-output.log`, and the agent reads there when each test failed and what it collected. All the test steps of this registry that write `qe-agent-context.json` do this: copy `TEST_OUTPUT`, `share_file`, `notify_qe_agent` and `keep_output` from distributed-tracing-tests-tempo-upstream and keep `set -o pipefail`, without which a failed test piped to `keep_output` passes the step, or everything that uses `TEST_OUTPUT` from openshift-observability-logging-e2e-tests when the test binary prints one JSON object per test: the variable, the `tee` after the test command, `copy_test_output_for_qe_agent` and its call in `notify_qe_agent`. Adapt its `jq` filter when the field names differ.

### 4. Add the step and set `AGENT_SKILL` in your CI config

Add `openshift-observability-qe-agent` to the `post:` phase of your test and set `AGENT_SKILL` in the `env:` block to your team's skill name:

```yaml
tests:
- as: my-upstream-tests
  steps:
    cluster_profile: gcp-observability
    env:
      AGENT_SKILL: my-team
      # ... other env vars
    post:
    - ref: openshift-observability-qe-agent
    - chain: cucushift-installer-rehearse-gcp-ipi-deprovision
    test:
    - ref: <your-test-ref>
    workflow: cucushift-installer-rehearse-gcp-ipi
```

> **Warning — keep the workflow's post steps**: a `post:` list in the test config **replaces** the `post:` of the workflow (the ci-operator config field has priority over the workflow's, see the [step registry docs](https://docs.ci.openshift.org/docs/architecture/step-registry/)). If `post:` lists only `openshift-observability-qe-agent`, the workflow's own post steps do not run: with the `cucushift-installer-rehearse-*` workflows the cluster is leaked (never deprovisioned), with the `generic-claim` workflows no must-gather/gather-extra artifacts are collected. List the workflow's own post steps explicitly, in the workflow's order. Steps you do not need can be omitted on purpose, such as `send-results-to-reportportal` for teams that do not use ReportPortal or `chain: gather` for layered products that do not need the must-gather artifacts; the deprovision chain must not be omitted. The qe-agent step goes **first** because it needs the live cluster; the deprovision chain must come **after** it, and the workflow's remaining post steps keep the workflow's order. Look up the steps in the workflow's `*-workflow.yaml` under `ci-operator/step-registry`. The `cucushift-installer-rehearse-<cloud>-ipi` workflows (and the `-ovn` variant) use the form above with the matching `<cloud>` in the deprovision chain name; `generic-claim`, `optional-operators-ci-generic-claim` and `optional-operators-ci-operator-sdk-generic-claim` have only `chain: gather` in their post phase. The jobs in this repository omit it, so they use the qe-agent step alone (add `- chain: gather` after it if you want the gather artifacts):
>
> ```yaml
>     post:
>     - ref: openshift-observability-qe-agent
>     test:
>     - ref: <your-test-ref>
>     workflow: generic-claim
> ```

> **Important**: The agent is prohibited from accessing the `kube-system` namespace via a prompt-level constraint in all skills. This prevents the agent from reading cloud provider credentials stored in that namespace. This is a soft control, not technically enforced by RBAC. See [Blast Radius and Risk Profile](#blast-radius-and-risk-profile) for details.

---

## Agent Skill

Skills are Markdown files hosted in this step's `resources/skills/` directory within the `openshift/release` repository, one directory per skill:

```text
ci-operator/step-registry/openshift-observability/qe-agent/resources/skills/
├── otel/SKILL.md        <- OpenTelemetry Operator (junit_otel_* tests, chainsaw)
├── otel-ui/SKILL.md     <- OpenTelemetry Collector dashboard in the console (junit_console_ui_otel_* tests, Playwright)
├── tempo/SKILL.md       <- Tempo Operator (junit_tempo_* tests, chainsaw)
├── tracing-ui/SKILL.md  <- Distributed Tracing Console Plugin (Cypress)
└── OWNERS
```

Each skill is fetched at runtime from `https://raw.githubusercontent.com/openshift/release/main/...` and passed to Claude as its system prompt. The skill defines how Claude should approach the failure: what tests to re-run, what logs to collect, how to classify the root cause, and what output to produce.

### Shared modules

Procedures that every skill needs live once under `resources/shared/`, so an improvement benefits every team's skill instead of being copied five times. The wrapper fetches each module from `main` and writes it to `/tmp/qe-agent-modules/<name>.md` in the pod, and each skill reaches it from a short, mandatory pointer step. The side benefit is the token budget: referenced files do not count toward skillsaw's 6,000-token limit.

| Module | Skill step | What it holds |
|---|---|---|
| `junit-triage.md` | Step 1 | JUnit parsing and high-failure triage |
| `cluster-instability.md` | Step 4 | The four conditions for `CLUSTER_INSTABILITY` and the reconciliation-loop indicators |
| `attribution.md` | Step 4a | Git-level attribution (below) |
| `test-fix-export.md` | Steps 5a and 5c | Minimal-fix rules, export to `test-fixes/` and the `CHANGES.md` template |
| `product-bug-report.md` | Step 5b | Product bug report template, Jira wiki conversion and `jira-payload.json` |
| `analysis-summary.md` | Steps 5d and 6 | Cluster-instability incident note and the `qe-agent-analysis.md` template |

Each pointer step carries a short inline fallback (for example the minimal `jira-payload.json` schema), so a missing module degrades the output rather than dropping it. What stays in the skills is what differs per operator or framework: the setup replay (Steps 0 and 0b), test discovery and rerun commands (Steps 2 and 3, including each flakiness loop and its routing), the operator diagnostics and Product Bug / Test Issue indicators (Step 4), and the framework-specific fixes. Security rules also stay inline in every skill, including the `kube-system` restriction in the Notes section. Skills and modules refer to each other by step number and title, so keep those titles unchanged (see [resources/README.md](resources/README.md#shared-modules)).

### Waiting for the cluster

Tests can leave a rollout behind: the TLS profile tests, for example, change the cluster-wide TLS profile, which restarts the API servers and updates every MachineConfigPool. Before it starts Claude, the wrapper waits up to 30 minutes until every MachineConfigPool is updated, every node is Ready, every ClusterOperator is available and the control plane operators (`authentication`, `etcd`, `kube-apiserver`, `kube-controller-manager`, `kube-scheduler`, `openshift-apiserver`) are not progressing, in 3 checks in a row. The wait costs no tokens, runs only when tests failed and never fails the step. Its time comes off the Claude timeout.

The result and what was still moving go to `${ARTIFACT_DIR}/qe-agent-cluster-state.txt`. When the cluster does not settle, the agent diagnoses the failures without reruns and without changing the cluster.

### Git-level attribution

`resources/shared/attribution.md` is mandatory: every skill has a **Step 4a** that tells the agent to read it, so it is part of every run and cannot be switched off per job. It connects the diagnosed failure to the change that most plausibly introduced the condition, on two tracks:

- **Product**: the operator or plugin commit or PR that touched the code implicated by the diagnosis.
- **Test**: the recent history of the failing test's files.

How it works:

1. The wrapper fetches the module from `main` and writes it to `/tmp/qe-agent-modules/attribution.md`, the fixed path the skills' Step 4a reads (see [Shared modules](#shared-modules)). It also derives the tested refs from `$JOB_SPEC` into `${ARTIFACT_DIR}/qe-agent-refs.json` (job type, base SHA, PR numbers and SHAs, an allowlisted `clone_url`). PR titles and authors are deliberately left out.
2. The agent runs the module after the skill's Step 4 classification and before the Step 5 outputs, so the result lands in `bug-report.md`, `CHANGES.md`, `jira-payload.json` and `qe-agent-analysis.md`. It is read-only and time-boxed to about 10 minutes. For `CLUSTER_INSTABILITY`, `JOB_CONFIG`, `NOT_REPRODUCED` and `UNDETERMINED` it records `status: skipped` with the reason and still writes the improvement notes.
3. The agent writes `${ARTIFACT_DIR}/attribution.json`: status, per-track window and candidates (SHA, PR, subject, confidence, reason) and an `improvement` object.
4. The wrapper prints one summary line to the build log, for example `Attribution: entries=1 status=ok candidates=2 deviations=1`.

**Reviewing how it went.** Every run, including skipped and failed ones, writes an **Attribution Improvement Notes** section in `qe-agent-analysis.md` and the same content under `improvement` in `attribution.json`: what worked, what did not, every deviation from the module (step, expected, actual, reason), missing data, a confidence check and suggested module changes. Grep build logs for `Attribution:` and open `attribution.json` where `deviations` is non-zero.

**Failure handling.** The step never fails because of a module. If the wrapper cannot fetch or write one (or it exceeds 50 KB), it logs a warning and that skill step follows its inline fallback. A missing attribution module makes Step 4a write `attribution.json` with `"status": "failed"`, so it is visible rather than silent; a missing `product-bug-report.md`, `analysis-summary.md` or `test-fix-export.md` makes Step 5b, 5d, 6, 5a or 5c write a shorter version of the same files (the Jira payload keeps its `summary` and `description` fields); a missing `junit-triage.md` or `cluster-instability.md` makes Step 1 or Step 4 follow a short inline version of the same rule. If `jq` is missing, the refs file is not written and the module falls back to clone-time `HEAD`.

### Adding a new team skill

1. Create `resources/skills/<name>/SKILL.md` and its `OWNERS` file (see [resources/README.md](resources/README.md#adding-a-new-skill) for the skill structure)
2. Validate the skill before submitting (see [Skill validation](#skill-validation))
3. Open a PR to `openshift/release` — the step OWNERS review and approve it
4. Set `AGENT_SKILL: <name>` in your CI config

Skill names must be alphanumeric (hyphens and underscores allowed). The step rejects any value that does not match `^[A-Za-z0-9_-]+$` to prevent path traversal.

### Skill validation

Before submitting a new or modified skill, validate it with the following tools:

**[Skillsaw](https://github.com/stbenjam/skillsaw)** — Linter for AI agent instruction files. Checks for security issues (embedded secrets, dangerous patterns), content quality (weak language, contradictions, attention dead zones), and structural correctness (frontmatter, instruction budget). Run it against your skill file before opening a PR:

```bash
pip install skillsaw
cd ci-operator/step-registry/openshift-observability/qe-agent
skillsaw lint resources/skills/<name>
```

Skills must stay under skillsaw's default 6,000-token `context-budget` limit; see [resources/README.md](resources/README.md#skill-validation).

**[Agent Eval Harness](https://github.com/opendatahub-io/agent-eval-harness)** — Evaluation framework for testing AI agent skill effectiveness. Use it to measure how well your skill performs against known test failure scenarios before deploying to CI:

```bash
pip install agent-eval-harness
```

Both tools help catch issues early — Skillsaw identifies security risks and content quality problems in the skill definition, while Agent Eval Harness validates that the skill produces correct and useful results when executed.

### AGENT_SKILL

| Property | Value |
|---|---|
| Required | Yes |
| Format | Alphanumeric, hyphens, underscores only |
| Resolves to | `ci-operator/step-registry/openshift-observability/qe-agent/resources/skills/<name>/SKILL.md` in `openshift/release` |
| Example | `tempo` |

---

## Blast Radius and Risk Profile

This step grants Claude Code CLI unrestricted Bash access inside a CI pod that holds live cluster credentials. Before adopting it, understand what Claude can and cannot do.

### Namespace restriction: `kube-system` access prohibited

Cloud-provisioned clusters store cloud provider credentials in `kube-system` and `openshift-*` namespaces. Because the agent runs with cluster-admin privileges, it could technically read those credentials. Kubernetes RBAC is purely additive (no deny rules), so there is no way to grant cluster-admin while blocking secret reads in specific namespaces.

To mitigate this, all skills include a prompt-level constraint that prohibits the agent from accessing, reading, listing, or modifying any resources in the `kube-system` namespace. When diagnostic commands default to all namespaces (e.g., `oc get pods -A`), the agent is instructed to filter out `kube-system` from the output. This is a soft control enforced by the skill instructions (system prompt), not a technical sandbox — the agent _could_ bypass it, but the risk is mitigated by the ephemeral nature of the test cluster (destroyed after each job) and the `post:` phase execution context.

### What Claude can do

| Capability | Scope |
|---|---|
| Run shell commands | Full pod OS access (non-root). No explicit sandbox — the skill file is the constraint. |
| `kubectl` / `oc` | Any operation allowed by the pod's service account RBAC: create, delete, patch namespaces, pods, ClusterRoles, CSVs, CRDs, and more. |
| Read files | Any file visible to the pod process, including mounted secrets, `KUBECONFIG`, `SHARED_DIR`, and `ARTIFACT_DIR`. |
| Write files | Anything writable by the pod: `ARTIFACT_DIR` (uploaded to GCS), `SHARED_DIR` (shared with other post-steps), `/tmp`. |
| Clone git repos | Network access to GitHub is available; the skill instructs `git clone` during test environment setup. |

### What Claude cannot do

- **No `kube-system` access** — all skills include a prompt-level constraint prohibiting the agent from accessing the `kube-system` namespace, which contains cloud provider credentials. This is a soft control enforced by skill instructions.
- **No outbound HTTP** — `WebFetch` is not in `allowedTools`; Claude cannot call arbitrary external URLs.
- **No git push** — no git credentials are mounted; file changes are confined to the pod.
- **No cross-tenant cluster access** — RBAC bounds apply; Claude cannot reach other teams' clusters or namespaces.
- **No persistence beyond the job** — the test cluster is ephemeral and torn down by the deprovision chain after every job, as long as the config lists that chain in `post:` (see the [warning in Setup](#4-add-the-step-and-set-agent_skill-in-your-ci-config)).

### Worst-case scenarios

**Unexpected cluster mutation** — Claude misinterprets a skill step and deletes a namespace or patches a resource it should not touch. Not a concern in practice: the step runs in the `post:` phase against a test-only cluster, and, provided the config lists the workflow's deprovision chain after the agent (see the [warning in Setup](#4-add-the-step-and-set-agent_skill-in-your-ci-config)), that chain destroys the entire cluster regardless. No production or shared infrastructure is reachable.

**Runaway session** — Claude enters a reasoning loop, consuming turns and Vertex AI budget without making progress. Hard-bounded on three axes: `--max-budget-usd 5` stops the session the moment spend reaches $5 — preventing runaway cost from exhausting the Vertex AI cost center budget — the Claude timeout (`STEP_TIMEOUT_MINUTES - 10` minutes, minus the time already used) kills the Claude process to guarantee time for post-processing and Jira filing — and the step timeout (100m) is the outer limit. `best_effort: true` ensures none of these bounds can block the pipeline.

**ARTIFACT_DIR pollution** — Claude writes unexpected files to `ARTIFACT_DIR`, which are then uploaded to GCS. The skill scopes Claude to documented output paths, but this is a prompt-level control, not a technical one.

**SHARED_DIR pollution** — Claude writes unexpected files to `SHARED_DIR`, which is shared with the other post steps, such as the deprovision chain when the config lists it (see the [warning in Setup](#4-add-the-step-and-set-agent_skill-in-your-ci-config)). The wrapper reduces this risk for the JUnit inputs: it relocates every `qe-agent-junit-*` file out of `SHARED_DIR` into pod-local `QE_JUNIT_DIR` before Claude starts, so the observed failure mode — an agent running `gunzip` in place on a report copy and pushing the Secret over its 1 MiB limit at pod exit — can no longer happen through those files. The residual risk is not formally enforced; in particular, the installer deprovision step skips destruction when `${SHARED_DIR}/metadata.json` is missing or empty, so an agent that removed or truncated that file would leave the cluster running.

### Audit artifacts

After every run, two files are written to `ARTIFACT_DIR` for post-incident review:

| File | Contents |
|---|---|
| `qe-agent-usage.json` | Token counts (input, output, cache), USD cost, turn count, and wall-clock duration. |
| `qe-agent-commands.log` | Every tool call Claude made (Bash commands, Read/Write file paths, Grep/Glob patterns) — the invocation strings only, not their output. Bash command strings may reference sensitive paths (e.g. KUBECONFIG, mounted secrets). Treat this log with the same access controls as other CI artifacts. |

The full stream-json session output (which includes cluster logs, API responses, and `--verbose` traces) is captured to a temporary file in the pod and deleted on exit — it never reaches the CI build-log or GCS. Only these two derived files are written to `ARTIFACT_DIR` by the wrapper (plus `qe-agent-refs.json`, derived from `$JOB_SPEC`, `qe-agent-cluster-state.txt`, with the number of nodes that are not Ready, and the names and states of MachineConfigPools, ClusterOperators and MachineConfigs, and the agent's own outputs such as `attribution.json`). Note: while cluster data (pod logs, API responses) is excluded, command strings and file paths in the audit log may reference sensitive locations.

### Namespace restriction

The agent is prohibited from accessing the `kube-system` namespace via a prompt-level constraint in all skills. This prevents the agent from reading cloud provider credentials stored in that namespace. This is a soft control — not enforced by RBAC. The risk is mitigated by the ephemeral nature of the test cluster (destroyed after each job).

---

## Environment Variables

| Variable | Default | Description |
|---|---|---|
| `AGENT_SKILL` | — | Name of the skill to load from `resources/skills/<name>/SKILL.md`. Step is skipped if unset or the file does not exist. |
| `CLAUDE_MODEL` | `claude-opus-4-6` | Claude model used for analysis. |
| `CLAUDE_CODE_USE_VERTEX` | `1` | Enable Google Vertex AI backend for Claude Code. |
| `CLOUD_ML_REGION` | `global` | Google Cloud region for Vertex AI. |
| `ANTHROPIC_VERTEX_PROJECT_ID` | `itpc-gcp-hcm-pe-eng-claude` | GCP project ID for Vertex AI authentication. |
| `GOOGLE_APPLICATION_CREDENTIALS` | `/var/run/claude-code-service-account/claude-prow` | Path to the GCP service account key file. |
| `STEP_TIMEOUT_MINUTES` | `100` | Total step timeout in minutes. Must match the `timeout:` field on the ref. Claude is capped at this value minus 10 minutes to reserve time for post-processing and Jira filing, and minus the time already used. |
| `JIRA_PROJECT` | — | Jira project key for filing product bug reports (e.g. `TRACING`). Filing is skipped if unset. |
| `JIRA_ASSIGNEE` | — | Display name or email of the Jira assignee. Looked up via Jira user search API. |
| `JIRA_BASE_URL` | `https://redhat.atlassian.net` | Base URL of the Jira instance. |
| `JIRA_ISSUE_TYPE` | `Bug` | Jira issue type name for filed bug reports. |

---

## Real-World Example — Distributed Tracing QE

The Distributed Tracing QE team (Tempo Operator, OpenTelemetry Operator, Tracing UI) was the first adopter of this step. Their upstream OCP 4.22 jobs use:

**CI config snippet** (`openshift-grafana-tempo-operator-main__upstream-ocp-4.22-amd64.yaml`):
```yaml
cluster_profile: gcp-observability
env:
  AGENT_SKILL: tempo
  JIRA_PROJECT: TRACING
post:
- ref: openshift-observability-qe-agent
- chain: cucushift-installer-rehearse-gcp-ipi-deprovision
workflow: cucushift-installer-rehearse-gcp-ipi
```

The workflow's deprovision chain is listed after the qe-agent step on purpose (the workflow's `send-results-to-reportportal` step is intentionally left out because these jobs do not report to ReportPortal); see the [warning in Setup](#4-add-the-step-and-set-agent_skill-in-your-ci-config).

**Test step trap**: `share_file`, `notify_qe_agent` and `keep_output` in `distributed-tracing-tests-tempo-upstream-commands.sh`.

---

## Capabilities and Tool Inventory (GLC-08)

### Tools accessible to the agent

| Capability | Tool/API | Access Level | Guardrail |
|---|---|---|---|
| Shell commands | `Bash` (Claude Code) | Full pod OS (non-root) | `--allowedTools` allowlist; no WebFetch/WebSearch |
| File reading | `Read` (Claude Code) | Any pod-visible file | Skill scopes to SHARED_DIR, ARTIFACT_DIR, test repos |
| File writing | `Write` (Claude Code) | Any pod-writable path | Skill scopes to ARTIFACT_DIR/test-fixes/ |
| Pattern search | `Grep`, `Glob` (Claude Code) | Pod filesystem | Read-only |
| Cluster API | `oc`/`kubectl` via Bash | cluster-admin RBAC | `kube-system` namespace access prohibited via prompt-level constraint |
| AI model | Claude (Vertex AI) | API call via service account | `--max-budget-usd 5`; scoped GCP SA |
| Git (read-only) | `git clone`, `fetch`, `log`, `show`, `grep` via Bash | Public GitHub repos (allowlisted URLs for attribution) | No git credentials mounted; no push capability |

### Authorized actions

- Read the test step context file from `SHARED_DIR` and the JUnit XMLs and test output from `QE_JUNIT_DIR` (pod-local copies relocated by the wrapper)
- Rerun specific failing tests using framework CLIs (chainsaw, cypress)
- Read cluster state (pods, logs, events, CRDs, operator status)
- Write analysis output to `ARTIFACT_DIR` (uploaded to GCS for human review)
- Write proposed test fixes to `ARTIFACT_DIR/test-fixes/`
- Clone public GitHub repositories for test environment setup

### Prohibited actions

- Push git changes (no git credentials mounted)
- Access resources in the `kube-system` namespace (prompt-level constraint in all skills — see [Namespace restriction](#namespace-restriction-kube-system-access-prohibited))
- Make outbound HTTP requests via Claude tools (`WebFetch`/`WebSearch` not in `--allowedTools`). Note: the `Bash` tool can still invoke `curl`/`wget` if instructed by the skill; outbound egress depends on pod network policy, which is a **deployment prerequisite** — not enforced by this step
- Modify production infrastructure (ephemeral test cluster only)
- Access other teams' clusters or namespaces
- Create or modify Jira tickets, PRs, or any external resources (Jira filing is handled by the wrapper script after the agent exits, not by the agent itself)
- Install software outside the pod (no root access)

### Guardrails for write/execute actions

| Action | Guardrail | Enforcement Level |
|---|---|---|
| Bash command execution | `--allowedTools` allowlist | Protocol-enforced (Claude Code runtime) |
| File writes | Skill-scoped to `ARTIFACT_DIR`; post-processing adds AI-generated banner | Prompt-level (skill instructions) |
| Cluster mutations (create/delete/patch) | Ephemeral test cluster; deprovision chain (listed in the test's `post:`) destroys cluster after run | Infrastructure-level (CI job lifecycle) |
| API spend | `--max-budget-usd 5` hard cap | Protocol-enforced (Claude Code runtime) |
| Claude timeout | `timeout ${STEP_TIMEOUT_MINUTES - 10 - minutes used}m` | Script-enforced (commands script) |
| Session duration | `timeout: 1h40m0s` | Infrastructure-enforced (ci-operator) |
| `kube-system` namespace restriction | Prompt-level constraint in all skills | Prompt-level (skill instructions) |
| Network egress | Pod-level network policy | **Deployment prerequisite** — not enforced by this step |

---

## Human-in-the-Loop (HITL) and Accountability (HU-02)

### Workflow

The agent operates autonomously during execution but all output requires human review before action:

1. **Agent produces output** — analysis summaries, bug reports, and proposed test fixes are written as files to `ARTIFACT_DIR`
2. **Files uploaded to GCS** — the CI sidecar uploads all artifacts to GCS, accessible via the Prow job URL
3. **Human reviews output** — an engineer reads `qe-agent-analysis.md` and validates the diagnosis
4. **Human takes action** — if the agent proposed a test fix, the engineer reviews the diff in `test-fixes/`, verifies it, and submits a PR. If the agent wrote a bug report, the engineer reviews `bug-report.md` and verifies the filed Jira issue (or files one manually if Jira filing is not configured or its result is `failed`)

#### Jira bug filing (opt-in)

When `JIRA_PROJECT` is set and Jira credentials (`jira-pat`, `jira-email`) are present in the `dt-secrets` mount, the wrapper script files a Jira issue **after Claude exits**. Jira credentials are never exposed to the Claude session — they are loaded and used only by the wrapper code in section 6 of the commands script.

The skill's Step 5b (procedure in the shared `product-bug-report.md` module) instructs the agent to write `${ARTIFACT_DIR}/jira-payload.json` alongside `bug-report.md`. This JSON contains the summary (≤ 255 chars, prefixed with `[qe-agent]`), the bug report description pre-converted to Jira wiki notation (headings, bold, code blocks, lists, blockquotes) and starting with the severity, and a `severity` field. When several `PRODUCT_BUG` tests are diagnosed, they are combined into one payload. The `tests` field lists the JUnit names of those tests and of the tests that share their root cause. The wrapper reads only `summary`, `description` and `tests` and uses Jira REST API v2 — it does not perform any markdown conversion itself. The module and each skill's fallback also instruct the agent to redact credentials, tokens, passwords, and SHA-256 digests with `[REDACTED]` before writing the payload.

To ensure Jira filing runs even when Claude uses most of the step timeout, the `claude` invocation is wrapped with `timeout` set to `STEP_TIMEOUT_MINUTES - 10` minutes, minus the time the step has already used (see [Waiting for the cluster](#waiting-for-the-cluster)). This reserves 10 minutes for post-processing (cost tracking, audit log, AI banners, and Jira filing). If `STEP_TIMEOUT_MINUTES` is changed, it must match the `timeout:` field on the ref YAML.

If `JIRA_ASSIGNEE` is configured, the wrapper looks up the account ID via the assignable-user search endpoint (which validates assignment permissions) and sets the assignee. The keys of created and duplicate issues are written to `${ARTIFACT_DIR}/jira-issue-key.txt`.

**Result.** When there are test failures, the step prints one line, `Jira filing: <result> - <detail>`, and adds it to `qe-agent-analysis.md`:

| Result | Meaning |
|---|---|
| `filed` | A new issue was created. |
| `duplicate` | Open issues already cover all the tests. Nothing was filed. |
| `failed` | There is a product bug but no issue, or its creation is not confirmed. The detail has the reason, such as the HTTP status and the error message from Jira. |
| `skipped` | There was nothing to file: `JIRA_PROJECT` is not set, the agent found no product bug, or it did not run or finish. |

**Duplicates.** The wrapper adds the label `qe-agent` and one label per test to each issue: `qe-agent-test-<case ID>`, or `qe-agent-test-<skill>-<test name>` for a test without a case ID. Before filing, it searches `JIRA_PROJECT` for issues that are not done and have those labels. The check compares tests, not causes: when a test with an open issue fails for a new reason, the result is `duplicate`, so compare `bug-report.md` with the issue. When an open issue covers only some of the tests, a new issue is filed that mentions it. A test that still fails after its issue is closed is filed again, and two jobs that search at the same moment can both file. Issues without the labels, such as those filed manually, are not found until someone adds the label. When the search fails or the payload has no `tests`, nothing is filed.

**Retries.** The search and the creation are tried up to 3 times, only when there is no response or for HTTP 429 and 5xx. Before it repeats a creation, the wrapper searches for the issue again, because Jira can create it and still lose the response.

`JIRA_BASE_URL` is validated against an allowlist (`https://redhat.atlassian.net`, `https://issues.redhat.com`) before credentials are used. All Jira API calls have connect and total timeouts (10s / 30s). If credentials are missing, empty, or the search or the creation fails, the step reports it in the result and continues — bug filing is best-effort and never blocks the step.

The agent **never**:
- Pushes code or creates PRs
- Accesses Jira credentials or files Jira issues (filing is done by the wrapper script after the agent exits)
- Comments on existing Jira issues
- Sends notifications (Slack, email)
- Modifies any system outside the ephemeral test cluster and `ARTIFACT_DIR`

All AI-generated output includes a persistent disclaimer: **"Always review AI-generated output prior to use."**

### Re-authorization triggers (HU-02)

The following non-bypassable controls force the agent to halt:

| Trigger | Mechanism | Threshold |
|---|---|---|
| Budget ceiling | `--max-budget-usd 5` | Claude halts when API spend reaches $5 |
| Claude timeout | `timeout ${STEP_TIMEOUT_MINUTES - 10 - minutes used}m` | Claude is killed 10 minutes before the step timeout to allow post-processing |
| Step timeout | `timeout: 1h40m0s` | ci-operator kills the pod after 100 minutes |
| Scope enforcement | `--allowedTools "Bash,Read,Write,Grep,Glob"` | Tool calls outside this set are rejected at the protocol level |
| Skill size limit | `wc -c` check in commands script | Skills exceeding 100KB are rejected |
| Input validation | Regex check on `AGENT_SKILL` | Names not matching `^[A-Za-z0-9_-]+$` are rejected |

**Approved tooling**: Claude Code CLI is the enterprise-approved orchestration tool. The `--allowedTools` allowlist replaces the standard permission system as the enforcement boundary (the step uses `--dangerously-skip-permissions` because it runs non-interactively, but `--allowedTools` provides protocol-level scope enforcement).

### Emergency stop / Kill switch (HU-02)

Multiple independent mechanisms can immediately terminate the agent:

1. **Cancel the Prow job** — immediately terminates the pod, including the Claude session. Available to any engineer with Prow access via the job UI or `oc delete pod`.
2. **Step timeout** — `timeout: 1h40m0s` enforced by ci-operator; non-bypassable by the agent. Kills the pod if exceeded.
3. **Budget kill** — `--max-budget-usd 5` stops Claude when API spend reaches $5. Enforced by Claude Code runtime, independent of the agent's logic.
4. **Grace period** — `grace_period: 2m0s` allows the EXIT trap to clean up temporary files after timeout.
5. **`best_effort: true`** — even if the agent crashes or is killed, the CI pipeline continues to the deprovision step. The agent cannot block the pipeline.
6. **Cluster destruction** — the deprovision chain runs after the agent (it must be listed after the agent in the test's `post:`, see the [warning in Setup](#4-add-the-step-and-set-agent_skill-in-your-ci-config)) and destroys the test cluster, eliminating any cluster-level changes the agent made. This is not fully independent of the agent: the installer deprovision step skips destruction when `${SHARED_DIR}/metadata.json` is missing or empty, and the agent can write to `SHARED_DIR` (the step has no technical protection for that file, see [Worst-case scenarios](#worst-case-scenarios)).

All mechanisms function independently of the agent's logic and the AI model.

### Rollback

- **Cluster changes**: No rollback needed — the deprovision chain destroys the cluster (when listed in `post:`, see the Setup warning).
- **ARTIFACT_DIR files**: Files uploaded to GCS are read-only artifacts. They do not trigger automated actions. If an analysis is incorrect, the engineer simply ignores it.
- **Test fixes**: Proposed fixes in `test-fixes/` are files in GCS, not applied to any repository. A human must create a PR to apply them.

---

## Policy Enforcement and Runtime Guardrails (TG-03)

### Enforcement layer

```text
┌───────────────────────────────────────────────────────┐
│ ci-operator                                            │
│  └── timeout: 1h40m0s (kills pod)                     │
│       └── timeout (step timeout - 10m - time used)    │
│            └── Claude Code CLI                        │
│                 ├── --allowedTools (protocol-level)   │
│                 │    Only: Bash, Read, Write, Grep,   │
│                 │    Glob                              │
│                 │    Blocked: WebFetch, WebSearch,     │
│                 │    Agent, all others                 │
│                 ├── --max-budget-usd 5 (spend cap)    │
│                 └── Skill system prompt (soft scope)  │
│                      └── AGENT_SKILL input validation │
│                           └── ^[A-Za-z0-9_-]+$ regex  │
│       └── Post-processing (after Claude exits)        │
│            ├── AI-generated banners                    │
│            ├── Cost tracking / audit log               │
│            └── Jira filing (opt-in via JIRA_PROJECT)  │
└───────────────────────────────────────────────────────┘
```

- **`--allowedTools`**: Protocol-level enforcement — tool calls not in the allowlist are rejected before execution. This is the primary scope enforcement mechanism.
- **`--max-budget-usd 5`**: Hard spend cap enforced by Claude Code runtime. The agent cannot override this.
- **Claude timeout**: `timeout ${STEP_TIMEOUT_MINUTES - 10 - minutes used}m` kills Claude to reserve time for post-processing (Jira filing, audit log, AI banners).
- **Step timeout**: ci-operator enforces `timeout: 1h40m0s` — kills the pod if exceeded. Independent of Claude.
- **`best_effort: true`**: Agent failures do not block the CI pipeline.
- **Skill-level instructions**: System prompt scopes what the agent _should_ do. This is a prompt-level control (not technical enforcement).
- **Input validation**: `AGENT_SKILL` validated against `^[A-Za-z0-9_-]+$`; skill fetch uses `--max-redirs 0` to prevent redirect-based bypass; skill size capped at 100KB.

---

## Access Scope and Boundary Validation (TG-04)

### Operational boundaries

| Boundary | Enforcement | Validation |
|---|---|---|
| **Filesystem** | Pod filesystem (non-root). Agent can read/write any pod-accessible path. | No exfiltration path: no WebFetch, no git push, no outbound HTTP. Sensitive files (KUBECONFIG, secrets) are readable but cannot be sent externally. |
| **Cluster** | cluster-admin RBAC on the ephemeral test cluster only. | No other clusters are reachable. `kube-system` namespace access prohibited via prompt-level constraint in all skills. |
| **Network** | `--allowedTools` blocks WebFetch/WebSearch. | Git clone from public GitHub repos only. Vertex AI API via service account. No arbitrary outbound HTTP. |
| **AI API** | Vertex AI via scoped GCP service account. | Service account has Vertex AI API access only. `--max-budget-usd 5` caps spend. |
| **Input** | `AGENT_SKILL` regex validation. Skill fetch with `--max-redirs 0`. | Path traversal prevented. Redirect bypass prevented. 100KB size limit. |

### Modular capabilities — Dynamic least privilege (TG-04)

The skill system implements dynamic least privilege:

- Only the skill matching `AGENT_SKILL` is loaded as the system prompt — the agent never sees other skills
- Each skill targets a specific operator/component with specific test commands and diagnostic procedures
- The agent's context window contains only task-relevant instructions
- `--allowedTools "Bash,Read,Write,Grep,Glob"` presents 5 of Claude Code's ~20+ total tool capabilities

---

## RBAC and Credential Management (TG-01)

### Credentials

| Credential | Scope | Lifecycle |
|---|---|---|
| GCP service account (`claude-prow`) | Vertex AI API access only | Mounted read-only at `/var/run/claude-code-service-account/`; destroyed with pod |
| Jira API token (`jira-pat`) | Jira REST API issue creation and assignee lookup | Mounted in `dt-secrets` at `/var/run/claude-code-service-account/`; read only by wrapper after Claude exits; never exposed to agent |
| Jira email (`jira-email`) | Basic Auth pair with `jira-pat` | Same mount and lifecycle as `jira-pat` |
| `KUBECONFIG` | cluster-admin on ephemeral test cluster | Inherited from CI job; cluster destroyed after job |
| GitHub (public repos) | Read-only (unauthenticated `git clone`) | No credentials mounted; no push capability |

### Least privilege enforcement

- **Tool allowlist**: Claude restricted to 5 tools via `--allowedTools`
- **No persistent credentials**: All credentials are pod-scoped and destroyed when the pod terminates
- **`kube-system` namespace restricted**: All skills prohibit access to `kube-system` (contains cloud provider credentials) via prompt-level constraint
- **Service account scoping**: GCP SA has Vertex AI API access only; no other GCP services are accessible
- **No admin actions**: The agent cannot merge code, approve PRs, modify repository security settings, or access admin APIs

---

## Immutable Audit Logging (TG-08)

### Audit artifacts

Every agent run produces these audit files in `ARTIFACT_DIR`:

| File | Contents | Format |
|---|---|---|
| `qe-agent-usage.json` | Token counts (input, output, cache), USD cost, turn count, wall-clock duration | JSON (single line) |
| `qe-agent-commands.log` | Every tool call: `[Bash]` commands, `[Read]`/`[Write]` file paths, `[Grep]`/`[Glob]` patterns. Bash command strings may reference sensitive paths. | Text with `[Tool]` headers |
| `qe-agent-refs.json` | Tested refs derived from `$JOB_SPEC` (job type, base SHA, PR numbers and SHAs, allowlisted clone URL). No titles, authors or secrets. | JSON |
| `qe-agent-cluster-state.txt` | Whether the cluster settled before the agent started, what was still moving, and the MachineConfigs by creation time. Names and states (nodes only as a count), plus the `oc` error without host names when a query fails. | Text |
| `attribution.json` | Git-level attribution result and self-reported improvement notes (agent-written). | JSON |

### Immutability

- Files are written to `ARTIFACT_DIR` in the pod
- The CI sidecar uploads them to GCS after the step completes
- GCS objects are immutable once uploaded (Prow does not overwrite artifacts)
- The full stream-json session (which contains cluster data) is captured to a temp file and **deleted on exit** — it never reaches GCS

### Audit trail contents

The `qe-agent-commands.log` records the complete lifecycle:
- Every shell command executed (`[Bash]`)
- Every file read (`[Read]`) and written (`[Write]`)
- Every pattern search (`[Grep]`, `[Glob]`)

This enables post-incident review of what the agent did, without exposing cluster data (pod logs, API responses). Note: Bash command strings may reference sensitive paths (e.g. KUBECONFIG, mounted secrets) — treat the audit log with the same access controls as other CI artifacts.

**Enterprise tooling**: Claude Code CLI with Vertex AI backend; GCS artifact storage via Prow CI sidecar.

---

## Safety / HAP Controls (TG-09)

- **Built-in model safety**: Claude models include built-in content safety filters (Anthropic's usage policies) that block hateful, abusive, and profane content generation
- **Technical focus**: The agent's system prompt (skill) focuses it exclusively on technical QE tasks — JUnit XML parsing, operator diagnostics, test code analysis. No user-facing content generation.
- **Output domain**: All output is technical (test analysis, operator logs, YAML diffs, bug reports). The risk of HAP content in this domain is minimal.
- **Production status**: Controls are active via the Claude API/Vertex AI layer. No additional HAP filtering is required.

---

## ESS Compliance (TG-06)

The agent aligns with Red Hat's Enterprise Security Standard:

- **No PII expected in inputs**: Agent inputs are CI test artifacts (JUnit XMLs, test output, operator logs, test code) that are not expected to contain personal information. However, pod-visible logs and cluster state are not explicitly redacted before ingestion — if PII is present in CI artifacts (e.g. usernames in cluster events), the agent may process it. Skill authors should avoid instructing the agent to access data outside standard CI artifacts.
- **Short-lived credentials**: All credentials (GCP SA, KUBECONFIG) are pod-scoped and destroyed when the pod terminates.
- **Network access restricted**: No outbound HTTP beyond Vertex AI API and public GitHub. `--allowedTools` blocks WebFetch/WebSearch at the protocol level.
- **Audit logging enabled**: Every tool call is logged to `qe-agent-commands.log`; cost/usage tracked in `qe-agent-usage.json`.
- **Ephemeral environment**: The test cluster and pod are destroyed after each CI job.

For ESS-specific guidance, contact `#talk-to-grc` on Red Hat Slack (`grc@redhat.com`).

---

## Dataflow Diagram (DATA-02)

```text
CI Job Pod (ephemeral)
┌─────────────────────────────────────────────────────────┐
│ Test Step                                                │
│  - Runs e2e tests -> JUnit XMLs in ARTIFACT_DIR         │
│  - EXIT trap writes:                                     │
│    - qe-agent-context.json -> SHARED_DIR                │
│    - qe-agent-junit-*.xml  -> SHARED_DIR                │
│    - qe-agent-test-output.log.gz (optional)             │
└──────────────────────┬──────────────────────────────────┘
                       │ SHARED_DIR (flat files, K8s Secret)
                       v
┌─────────────────────────────────────────────────────────┐
│ QE Agent Post-Step (this step)                           │
│                                                          │
│  Inputs:                                                 │
│  ├── SHARED_DIR/qe-agent-context.json                   │
│  ├── QE_JUNIT_DIR/qe-agent-junit-*.xml                  │
│  ├── QE_JUNIT_DIR/qe-agent-test-output.log (optional)   │
│    (wrapper moved them out of SHARED_DIR                │
│     before Claude started)                              │
│  ├── Skill file (fetched from GitHub main branch)       │
│  ├── Shared modules (GitHub main -> /tmp)               │
│  └── JOB_SPEC env -> qe-agent-refs.json (refs only)     │
│                                                          │
│  Processing:                                             │
│  ├── Wait for the cluster to settle (up to 30 minutes)  │
│  ├── Claude Code CLI (--print, non-interactive)         │
│  │   ├── System prompt: skill content (pointer          │
│  │   │   steps read the shared modules)                 │
│  │   ├── Tools: Bash, Read, Write, Grep, Glob           │
│  │   ├── Cluster: oc/kubectl via KUBECONFIG             │
│  │   ├── AI API: Vertex AI (GCP SA, $5 budget cap)     │
│  │   └── Timeout: step timeout - 10m - time used       │
│  └── Post-processing (after Claude exits):              │
│       ├── AI-generated banners on all .md files         │
│       ├── Cost tracking + audit log extraction          │
│       └── Jira filing (if JIRA_PROJECT set +            │
│           jira-payload.json exists) and its result       │
│                                                          │
│  Outputs (ARTIFACT_DIR):                                 │
│  ├── qe-agent-analysis.md    (analysis summary)         │
│  ├── qe-agent-usage.json     (cost/token audit)         │
│  ├── qe-agent-commands.log   (tool call audit)          │
│  ├── qe-agent-refs.json      (tested refs, no PII)      │
│  ├── attribution.json        (suspected commits +       │
│  │                            improvement notes)        │
│  ├── bug-report.md           (if PRODUCT_BUG)           │
│  ├── jira-payload.json       (if PRODUCT_BUG, for Jira) │
│  ├── jira-issue-key.txt      (issue filed or duplicate) │
│  ├── test-fixes/CHANGES.md   (if TEST_ISSUE/FLAKY)     │
│  ├── test-fixes/<files>      (proposed test fixes)      │
│  └── cluster-instability-report.md (if applicable)      │
│                                                          │
│  Temp data (deleted on exit):                            │
│  └── stream-json session file (mktemp, rm via trap)     │
└──────────────────────┬──────────────────────────────────┘
                       │ ARTIFACT_DIR
                       v
┌─────────────────────────────────────────────────────────┐
│ GCS Artifact Upload (CI Sidecar)                         │
│  - Immutable storage                                    │
│  - Accessible via Prow job URL                          │
│  - Subject to GCS lifecycle policies                    │
└──────────────────────┬──────────────────────────────────┘
                       │
                       v
              Human Review
              (engineer reads analysis, validates diagnosis,
               reviews auto-filed Jira bugs, submits test fix PRs)
```

**External data flows**:
- **Vertex AI API** (outbound): Claude Code CLI sends prompts and receives completions via the GCP service account. Stateless — no conversation persistence on the provider side.
- **GitHub raw content** (outbound): Skill file and shared modules fetched from `raw.githubusercontent.com` (the modules are written to `/tmp/qe-agent-modules/` for the skills' pointer steps). Read-only, unauthenticated.
- **GitHub repos** (outbound): Test repositories cloned via `git clone`; for attribution the agent also clones or deepens the product and test repositories (URLs from the module's allowlisted config table and `qe-agent-refs.json`) to read commit history. Read-only, unauthenticated.
- **Jira REST API** (outbound, opt-in): When `JIRA_PROJECT` is set, the wrapper searches Jira for open issues of the same tests after Claude exits, and creates an issue from `jira-payload.json` when there is none. Uses Basic Auth (email:API-token) via credentials mounted from `dt-secrets`. URL restricted to an allowlist (`redhat.atlassian.net`, `issues.redhat.com`). Credentials are never exposed to the Claude agent environment.

---

## Data Handling and Purge/Deletion (DATA-05)

### Data handling notice

Do not add unapproved personal information or customer data to skill files, `qe-agent-context.json`, or any input to this agent. Refer to the Enterprise AI Risk Management Standard for types of personal information and customer data that are out of scope.

### Zero-persistence architecture

| Data | Storage Location | Lifecycle | Deletion |
|---|---|---|---|
| Stream-json session output | Pod temp file (`mktemp`) | Duration of agent run | Deleted via `trap 'rm -f ...' EXIT` — never reaches GCS |
| Pod filesystem (all data) | Ephemeral pod storage | Duration of CI job | Destroyed when pod terminates |
| Test cluster (all state) | Ephemeral cluster nodes | Duration of CI job | Destroyed by the deprovision chain after the agent runs (when listed in `post:`) |
| ARTIFACT_DIR files | GCS (via CI sidecar) | Subject to GCS lifecycle policies | Managed by Prow/GCS retention policies |
| Vertex AI API calls | Stateless API | Request/response only | No conversation persistence on provider side |
| Skill file (fetched) | Pod memory (shell variable) | Duration of agent run | Destroyed with pod |

No data is cached or stored on local machines. The agent runs exclusively in CI infrastructure.

---

## Continuous Monitoring (Mon-01)

### Runtime integrity monitoring

1. **Cost and usage tracking**: `qe-agent-usage.json` records token counts, USD cost, turns, and duration per run. Aggregate across runs to detect anomalies (unusually high cost, excessive turn counts, prolonged duration).
2. **Tool call audit**: `qe-agent-commands.log` records every tool invocation. Post-incident review compares executed commands against skill instructions to detect scope creep or unexpected actions.
3. **Behavioral drift**: Compare agent outputs across runs for the same failure type. Degradation in diagnosis quality or changes in command patterns may indicate prompt drift or model updates.

### Feedback and quality sampling

4. **Per-run feedback**: The "Skill Improvement Recommendations" section in each `qe-agent-analysis.md` captures deviations from skill steps — commands that failed, missing diagnostics, steps that needed adaptation. This feeds directly into skill refinement.
5. **Attribution feedback**: The "Attribution Improvement Notes" section in `qe-agent-analysis.md` (and `improvement` in `attribution.json`) records what worked, what did not, and every deviation from the shared module. Review runs where the `Attribution:` build-log line reports `deviations` greater than 0, and refine `resources/shared/attribution.md` from them.
6. **Failure rate**: Track how often the agent exits without producing `qe-agent-analysis.md` (incomplete analysis) or without producing any output at all.
7. **Accuracy spot-checks**: Periodically sample `qe-agent-analysis.md` outputs and manually verify the diagnosis against the actual test failure and cluster state.
8. **Tool invocation audit**: Review `qe-agent-commands.log` entries. Flag if the agent used `Write` when `Read` was sufficient, or executed cluster-mutating commands not prescribed by the skill.

### Data integrity

8. **Stale data detection**: Skills include version-specific references (operator namespaces, CRD names, image tags). When these change between releases, the agent may produce incorrect diagnostics. Monitor for increased failure rates after release branch cuts.

### Performance tracking

9. **Helpfulness rate**: Track how often the agent's diagnosis is actionable — measured by whether the engineer filed a bug or submitted a test fix PR based on the agent's output.
10. **Quality indicators**: Watch for repetitive or shallow analyses that suggest the model is struggling with prompt complexity.
11. **Cost efficiency**: Track average cost per run and cost per actionable finding.

### Anomaly detection

12. **Budget exhaustion**: Monitor how often the `--max-budget-usd 5` cap is hit (indicates the agent needed more budget, or entered a loop).
13. **Timeout hits**: Monitor how often the 100-minute timeout fires (indicates runaway sessions).
14. **Excessive tool calls**: Alert on runs with significantly more tool invocations than the skill prescribes.

### Review cadence

**Quarterly**: Review aggregated usage data, command audit logs, user feedback, and accuracy spot-check results. Update skills based on findings. Adjust budget/timeout thresholds if needed.

---

## Feedback Mechanism (FBK-01)

### Providing feedback

Report agent quality, accuracy, or behavioral issues via the **TRACING Jira project** using the `ai-agent-feedback` label:

- **What to report**: Incorrect diagnoses, missed root causes, unhelpful analysis, unexpected agent behavior, skill improvement suggestions
- **What to include**: Link to the Prow job run, the `qe-agent-analysis.md` output, and a description of what was wrong or could be improved
- **Access**: Feedback is visible to the TRACING project team members with a justified business purpose

### Built-in feedback

Each `qe-agent-analysis.md` includes a "Skill Improvement Recommendations" section where the agent self-reports deviations from skill steps. This per-run feedback is reviewed during quarterly monitoring cycles and used to refine skill instructions.

---

## Troubleshooting

| Symptom | Cause | Resolution |
|---|---|---|
| "Skipping qe-agent" (no context file) | Test step did not set up the `notify_qe_agent` EXIT trap | Add the EXIT trap to your test step script (see [Setup](#setup) step 3) |
| "Failed to fetch skill" | `AGENT_SKILL` typo or skill file not merged to main | Verify the skill name matches a directory with a `resources/skills/<name>/SKILL.md` file on the main branch |
| "AGENT_SKILL contains invalid characters" | Skill name has special characters | Use only alphanumeric, hyphens, and underscores |
| Agent output incomplete (budget hit) | Complex multi-failure scenario exceeded $5 | Reduce flakiness rerun count in skill, or increase `--max-budget-usd` |
| Agent output incomplete (timeout) | Analysis took longer than the `Claude timeout` in the step log: the step timeout (100 minutes) minus 10 minutes and the time already used, for example by the wait for the cluster | Simplify the skill steps or increase both `timeout` and `STEP_TIMEOUT_MINUTES` in the ref YAML |
| "Claude Code CLI not found" | CLI not installed in the test runner image | Add CLI installation to your Dockerfile (see [Setup](#setup) step 2) |
| `Cluster settled: false` in the step log | A MachineConfigPool, node or ClusterOperator did not settle within 30 minutes | The agent diagnosed the failures without reruns and without changing the cluster. See `qe-agent-cluster-state.txt` for what was still moving |
| `WARNING: could not fetch module '<name>'` in the step log | `resources/shared/<name>.md` is not on `main` yet (for example a pre-merge rehearsal), the fetch failed, or the module is over 50 KB | Nothing fails: that skill step follows its inline fallback and the output is shorter. Merge the module to `main`, or check the raw URL |
| `Attribution: no attribution.json written (module loaded=...)` | The agent skipped Step 4a or ran out of budget | Check `qe-agent-analysis.md` and the commands log; `module loaded=false` means the module was not fetched |
| `attribution.json` has `"status": "failed"` | Step 4a's fallback ran because `attribution.md` was missing | See the module warning above |
| All tests pass but agent still ran | The step failed outside a test (its exit status also sets `has_test_failures`), or the field is wrongly `true` | Read the end of the test step's build log, then check that the `notify_qe_agent` grep pattern matches your JUnit XML format |

---

## Point of Contact

For questions about this step, skill development, or agent behavior:

**Team**: Red Hat OpenShift Distributed Tracing QE
**Email**: `tracing-team@redhat.com`
**Step OWNERS**: See `OWNERS` file in this directory

---

## Control Requirements Traceability

This section maps Enterprise AI Risk Management Standard control IDs to their implementations.

| Control ID | Control Name | Implementation |
|---|---|---|
| TR-01 | AI-generated tagging | AI-generated banner prepended to all `.md` output files by commands script; also embedded in the templates in the shared modules and in each skill's Step 5a fallback |
| TR-02 | User guide | This README document |
| TR-08 | Explainability of AI reasoning | Evidence Sources section in analysis summary; Diagnosis section cites specific logs, errors, and cluster state; Suspected Introducing Change lists each candidate commit with a confidence and reason, and the Attribution Improvement Notes record deviations |
| HU-01 | In-app disclaimer | "Always review AI-generated output prior to use" in every output file banner |
| HU-02 | Re-authorization triggers | Budget ceiling ($5), timeout (100m), `--allowedTools` scope enforcement |
| HU-02 | Dynamic HITL oversight | All output requires human review; agent never pushes code; Jira filing is opt-in via `JIRA_PROJECT` |
| HU-02 | Emergency stop / Kill switch | Cancel Prow job, step timeout, budget kill, cluster destruction |
| FBK-01 | Feedback mechanism | TRACING Jira project with `ai-agent-feedback` label |
| Mon-01 | Continuous monitoring | Usage/cost tracking, audit logs, quarterly review cadence |
| GLC-08 | Capabilities inventory | Capabilities and Tool Inventory section |
| TG-01 | RBAC and credentials | RBAC and Credential Management section; scoped GCP SA, ephemeral KUBECONFIG |
| TG-03 | Policy enforcement | `--allowedTools` protocol-level enforcement, budget cap, timeout |
| TG-04 | Access scope and boundaries | `kube-system` namespace restricted via prompt-level constraint, no WebFetch, no git push, input validation |
| TG-04 | Modular capabilities | Skill-based dynamic least privilege; 5-tool allowlist |
| TG-08 | Immutable audit logging | `qe-agent-usage.json` + `qe-agent-commands.log` + `qe-agent-refs.json` + `attribution.json` -> GCS (immutable) |
| TG-09 | HAP controls | Claude built-in safety filters; technical-only output domain |
| TG-06 | ESS compliance | No PII, short-lived credentials, restricted network, audit logging. Attribution outputs SHA, PR number and subject only; commit author names and emails are excluded (prompt-level rule in the module) and PR titles/authors are not passed to the agent |
| DATA-02 | Dataflow diagram | Dataflow Diagram section |
| DATA-05 | Purge/deletion | Zero-persistence architecture; temp files deleted via EXIT trap |
