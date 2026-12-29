---
name: otel
description: Use this skill to analyze failing CI tests for the OpenShift OpenTelemetry Operator, rerun the specific failing tests (chainsaw-based, junit_otel_* prefix), diagnose whether the failure is a product bug or a test that needs fixing, apply fixes to test source files when needed, and export results to the artifact directory. Trigger whenever $SHARED_DIR/qe-agent-context.json is present with has_test_failures=true for OpenTelemetry Operator tests, or when an engineer asks to debug, rerun, or fix failing OTel QE tests.
---

# OpenTelemetry Operator QE Agent — Test Failure Triage and Fix

## Test Infrastructure Overview

| JUnit prefix | Suite | Framework | Repo |
|---|---|---|---|
| `junit_otel_e2e_instrumentation_go_*` | OpenTelemetry Operator, Go instrumentation suite | `go test` (gotestsum) | `https://github.com/openshift/open-telemetry-opentelemetry-operator` |
| any other `junit_otel_*` | OpenTelemetry Operator | chainsaw | same |

---

## Step 0 — Read Setup Context and Fetch the Step Script

Read `${SHARED_DIR}/qe-agent-context.json`, written at exit by either `distributed-tracing-tests-opentelemetry-premerge` (branch `rhosdt-0.158` or `rhosdt-0.163`) or `distributed-tracing-tests-opentelemetry-upstream` (branch `main`), for example:

```json
{
  "step_script_ref": "distributed-tracing/tests/opentelemetry/premerge/distributed-tracing-tests-opentelemetry-premerge-commands.sh",
  "has_test_failures": true,
  "env": {
    "OPERATOR_IMG": "...",
    "OTEL_COLLECTOR_IMAGE": "...",
    "TARGETALLOCATOR_IMG": "...",
    "RUN_TESTS": "...",
    "SKIP_TESTS": "..."
  }
}
```

- `step_script_ref` — path relative to `ci-operator/step-registry/` in the openshift/release repo; always use the value from the file, never a hard-coded path
- `env` — export exactly the keys present in the file. Premerge: `OPERATOR_IMG`/`OTEL_COLLECTOR_IMAGE`/`TARGETALLOCATOR_IMG` identify the images under test, `OTLPSINK_IMG` is the sink of the Go instrumentation suite, `GO_INSTRUMENTATION_SKIP_CASES` (premerge only) the extra cases it skips (the arm64 job), `RUN_TESTS`/`SKIP_TESTS` (mutually exclusive) select the suite. Upstream has the same `RUN_TESTS`/`SKIP_TESTS`, `OPERATOR_IMG`/`TARGETALLOCATOR_IMG` and `OTLPSINK_IMG`, but no `OTEL_COLLECTOR_IMAGE` (the operator's default collector); the setup section's own validation requires them

Construct the raw GitHub URL and fetch the script:

```text
https://raw.githubusercontent.com/openshift/release/main/ci-operator/step-registry/<step_script_ref>
```

The script has two sections:
1. **Setup** — everything before the `chainsaw test` commands: cloning repos, `oc apply`, `kubectl create`, CSV patches, `make build`, env variable setup
2. **Test execution** — the `chainsaw test` invocations themselves

## Step 0b — Re-establish the Test Environment

Export any env vars from the `env` field, then **run the setup section of the fetched script** — the commands up to (but not including) the first `chainsaw test` invocation. Upstream only: this also removes the tests of features the product does not ship (`NOT_SHIPPED_TESTS`) — run that too, it is still setup, before the test-directory logic below. `tests/e2e-otel` is part of the operator repository, in the copied tree.

Required adaptations:

| Script pattern | Adaptation |
|---|---|
| `cp -R /tmp/opentelemetry-operator ...` (image mount) | This pod runs the same `obs-tests-runner` image as the test step, so the pull request source is already at `/tmp/opentelemetry-operator` here too — just run the `cp -R` as written, no clone needed. For a different step whose source repo isn't baked into this pod's image, replace with `git clone <repo> <dest>` — find the repo URL from `oc get csv -o yaml \| grep github.com` |
| `kubectl create -f <url>` (CRDs) | Use `kubectl apply -f <url>` — `create` fails if the CRD exists from the prior run |
| `notify_qe_agent` and its `trap` | Skip — it writes to `SHARED_DIR` |
| `oc patch csv ...` or `set_operator_env` (initial setup patches) | Skip — the operator is already patched; verify with `oc get csv -n opentelemetry-operator-system` |
| The same, later (`LABELS_FILTER`) | **Evaluate per-test**: check whether the test you rerun assumes a clean CSV or one with specific patches applied. If the test asserts on a CSV field that a prior patch modified (e.g., `LABELS_FILTER=.*filter.out`), either (a) reset the CSV field before the rerun, or (b) rerun the test in its original suite order. Document which CSV state the test requires in the diagnosis. |
| `$SKIP_TESTS` block | Run it with the value Step 0b exported — `SKIP_TESTS` (set whenever `RUN_TESTS` is empty) removes tests from `FULL_SUITE`; the failing test was never in it, so it is never removed by this |
| chainsaw test invocation | Run `unset NAMESPACE` before every `chainsaw test` call — a set `NAMESPACE` causes tests to run in the wrong namespace |

After setup, `cd` into the repo directory and proceed with Steps 1–6.

If `qe-agent-context.json` does not exist, infer the suite from the JUnit file name prefix (`junit_otel_*` → OpenTelemetry) and skip the rerun — proceed directly to diagnosis from the JUnit content and cluster state.

## Step 1 — Parse JUnit XMLs and Identify Failures

Mandatory. Read `/tmp/qe-agent-modules/junit-triage.md` and follow it. The chainsaw JUnit only has the assertion error: the events, pod descriptions and logs that the test collected when it failed are in `${QE_JUNIT_DIR}/qe-agent-test-output.log`, if it exists. Read the blocks of the failing test there first. Typical shared root causes here: operator crash, missing CRD, install failure. Representative test: the one with the fewest steps in `chainsaw-test.yaml`. If the module is missing: read `${QE_JUNIT_DIR}/qe-agent-junit-*.xml`, extract each suite name and failed `<testcase>` (`<failure>`/`<error>` message and full text), group by suite; take failures missing there from the test output, and exit with a clear message only without XML failure and test output. If more than 5 tests fail, look for one shared root cause and diagnose the simplest failing test as the representative (Steps 2–5); with no pattern, diagnose individually, capped at 3. Write any pattern conclusion near the top of `${ARTIFACT_DIR}/qe-agent-analysis.md`.

---

## Step 2 — Locate Test Source Files

The JUnit test case name usually matches the folder name under the test directory. For example, a failing test named `e2e/targetallocator` corresponds to `tests/e2e/targetallocator/`. Inside that folder look for:
- `chainsaw-test.yaml` — the test definition (steps, assertions)
- `*.yaml` resource manifests applied during the test
- `assert.yaml` / `error.yaml` — explicit assertion files

When the mapping is unclear, use `find <repo-root>/tests -type d -path "*/<test-name>"` (`-path`, not `-name`, which misses nested folders like `e2e/targetallocator`).

Record this as `TEST_DIR` (e.g. `tests/e2e/targetallocator`) for Step 3.

---

## Step 3 — Rerun the Failing Tests

Rerun only the specific failing tests, not the entire suite.

### Cleaning up test resources before each rerun

Chainsaw reruns use `--skip-delete` so resources persist — clean up before each rerun or the next run collides with leftover state. `kubectl delete -f <test-folder>/` misses what script steps and the operator create.

Chainsaw generates random namespace names (e.g., `chainsaw-advanced-griffon`), so discover them:

```bash
# Find and delete all chainsaw-created namespaces for this test
for ns in $(kubectl get namespaces --no-headers -o custom-columns=':metadata.name' | grep '^chainsaw-'); do
  kubectl delete namespace "$ns" --ignore-not-found=true
done
# Wait for all chainsaw namespaces to be fully deleted
for ns in $(kubectl get namespaces --no-headers -o custom-columns=':metadata.name' | grep '^chainsaw-'); do
  kubectl wait --for=delete namespace/"$ns" --timeout=5m 2>/dev/null || true
done
kubectl delete clusterrole,clusterrolebinding \
  -l app.kubernetes.io/managed-by=chainsaw \
  --ignore-not-found=true
```

Read `chainsaw-test.yaml` before cleanup to identify any additional cluster-scoped resources the test creates via script steps.

### OpenTelemetry Operator — first rerun

```bash
# Declare TEST_DIR explicitly — each bash invocation starts a fresh shell.
TEST_DIR="<value resolved in Step 2>"

# "--selector <value>" as the original script sets it (sidecar!=native or sidecar!=legacy), empty if it uses none.
OTEL_SELECTOR=""

unset NAMESPACE
# OTEL_SELECTOR is unquoted on purpose: it holds the flag and its value.
chainsaw test --skip-delete --quiet --report-name junit_rerun_otel --report-path "${ARTIFACT_DIR}" --report-format XML \
  ${OTEL_SELECTOR} --test-dir "${TEST_DIR}"
```

Read the fresh JUnit XML. Still failing: go to Step 4. Passed: run the flakiness loop below.

### Flakiness confirmation loop

If the test passes on the first rerun, run it 3 more times sequentially. Clean up test resources before each run. Use a unique `--report-name` per run:

```bash
# Each bash invocation starts a fresh shell — re-declare variables from the first rerun.
TEST_DIR="<value resolved in Step 2>"
OTEL_SELECTOR="<value captured during first rerun>"  # empty string if no --selector was used

for i in 2 3 4; do
  # Put the commands of "Cleaning up test resources before each rerun" here.

  unset NAMESPACE
  chainsaw test --skip-delete --quiet --report-name "junit_rerun_otel_run${i}" --report-path "${ARTIFACT_DIR}" --report-format XML \
    ${OTEL_SELECTOR} --test-dir "${TEST_DIR}"
done
```

After all 4 runs, count how many passed vs failed. Record the pass/fail pattern (e.g., `PFPP`, `PPFP`). Then inspect the test source:
- Look for missing `wait` blocks between an action and an assertion
- Look for short `timeout` values in chainsaw steps (e.g., `30s` where the operator may take longer)
- Look for assertions that depend on ordering of concurrent resources

If even 1 of 4 runs fails, go to Step 4: `FLAKY` (Step 5c) only if it finds no other cause. If all 4 runs pass, take the cause from the original test output (Step 1).

### The TLS profile test

`tests/e2e-openshift-tls-profile` runs last, changes the cluster-wide TLS profile and reverts it. Both changes restart the API servers and roll out every MachineConfigPool, during the test and after it.

- The other suites ended before it started, so this rollout cannot explain their failures. The `=== Running:` lines of the test output have the start time of each suite.
- When this test itself fails on a normal effect of its own change, such as a drained node: `TEST_ISSUE`. For any other disruption, apply the four conditions of Step 4.
- Rerun it last and once only, without the flakiness loop. It reverts the profile itself, also when it fails.

### Go auto-instrumentation suite

Both steps run `tests/e2e-instrumentation-go`, a Go test suite, once, through `./bin/gotestsum` with the operator's default agent images and `-skip '^TestInstrumentation$/^(php|ruby)$'`, because the product does not enable PHP and Ruby auto-instrumentation, plus the premerge `GO_INSTRUMENTATION_SKIP_CASES` (the arm64 job skips `dotnet|apache-httpd|nginx|nginx-container-security-context`: the Apache HTTPD agent image is amd64 only and the arm64 .NET test app image is broken): in the full suite of the branches that have it and when `RUN_TESTS` names it. The report is `junit_otel_e2e_instrumentation_go.xml` (premerge) or `junit_otel_e2e_instrumentation_go_default.xml` (upstream). Its test cases are `TestInstrumentation/<case>` and `TestJavaCrossNamespaceInstrumentation`, with one subtest per assessment. The source is `tests/e2e-instrumentation-go/instrumentation_test.go`, the manifests are in its `testdata/` and the helpers in `internal/testing/e2e/`. Set `TEST_DIR=tests/e2e-instrumentation-go` and rerun the failing case with:

```bash
make gotestsum
# Unset INSTRUMENTATION_JAVA_IMG INSTRUMENTATION_NODEJS_IMG INSTRUMENTATION_PYTHON_IMG INSTRUMENTATION_DOTNET_IMG
# INSTRUMENTATION_APACHE_HTTPD_IMG if they are set: the suite sets them in the Instrumentation CRs.
./bin/gotestsum --junitfile "${ARTIFACT_DIR}/junit_rerun_otel.xml" -- \
  -tags e2e -count=1 -timeout 30m -run '<pattern>' ./tests/e2e-instrumentation-go/...
```

`<pattern>` is `^TestInstrumentation$/^<case>$` for a case of `TestInstrumentation` (for example `^TestInstrumentation$/^java$`) and `^TestJavaCrossNamespaceInstrumentation$` for that test. Check that the report has the test: a pattern that matches nothing passes with 0 tests.

If every case fails with `runAsUser: Invalid value: 1000: must be in the ranges`, the branch lacks `e2e.AllowSampleAppIDsOnOpenShift` (upstream #5950; on `rhosdt-0.163`, openshift/open-telemetry-opentelemetry-operator PR 801): a test issue, not a product bug.

Each test creates and deletes its own namespaces, so no cleanup is needed between reruns. On failure the test output, also in the JUnit failure text, has the pod and container states, the namespace events, the container and operator logs, and an inventory of the telemetry the sink received. In the flakiness loop, run this `gotestsum` command with `junit_rerun_otel_run${i}.xml`, not `chainsaw test`.

---

## Step 4 — Diagnose: Product Bug vs Test Issue

Read the original test output, the rerun output and the test source together, then run the diagnostics below before you classify.

### OpenTelemetry Operator Diagnostics

```bash
# Operator pod status and logs
oc get pods -n opentelemetry-operator-system
oc logs -n opentelemetry-operator-system deploy/opentelemetry-operator-controller-manager --tail=150
oc logs -n opentelemetry-operator-system deploy/opentelemetry-operator-controller-manager --previous --tail=50 2>/dev/null || true
# The webhooks run in their own deployment (not in older versions)
oc logs -n opentelemetry-operator-system deploy/opentelemetry-operator-webhook --tail=150 2>/dev/null || true

# OpenTelemetryCollector instances across all namespaces
oc get opentelemetrycollectors --all-namespaces -o wide
oc get opentelemetrycollectors --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}: {.status.conditions[*].type}={.status.conditions[*].status} {.status.conditions[*].message}{"\n"}{end}'

# Instrumentation, OpAMPBridge CRs
oc get instrumentations --all-namespaces -o wide 2>/dev/null || true
oc get opampbridges --all-namespaces -o wide 2>/dev/null || true

# Collector and sidecar pods in the test namespace
oc get pods -n <test-namespace> -o wide
oc describe pods -n <test-namespace> | grep -A10 -E 'Events:|Reason:|State:|Exit Code:'

# Events in operator namespace and test namespace
oc get events -n opentelemetry-operator-system --sort-by='.lastTimestamp' | tail -20
oc get events -n <test-namespace> --sort-by='.lastTimestamp' | tail -30

# SCC-related pod creation failures (DaemonSet hostNetwork/privileged tests)
oc get events -n <test-namespace> --field-selector reason=FailedCreate --sort-by='.lastTimestamp'

# CSV and subscription status
oc get csv -n opentelemetry-operator-system -o jsonpath='{range .items[*]}{.metadata.name}: {.status.phase} — {.status.message}{"\n"}{end}'
oc get subscription -n opentelemetry-operator-system -o jsonpath='{range .items[*]}{.metadata.name}: {.status.currentCSV} state={.status.state}{"\n"}{end}' 2>/dev/null || true
```

### CRD and API availability check

```bash
oc get crd | grep -E 'opentelemetry|observability'
oc api-resources | grep opentelemetry
```


### Product Bug indicators
Classify as `PRODUCT_BUG` when the evidence shows the operator or operand itself misbehaved:
- Operator pod in `CrashLoopBackOff` or `OOMKilled`
- `OpenTelemetryCollector` stuck in an error state not caused by the test YAML
- API object that the operator should have created is missing
- Image pull failure for an operand image referenced in the CSV
- CRD validation error rejecting a valid CR that worked in a prior release
- Timeout waiting for operator reconciliation when the operator logs show no activity

### Test Issue indicators
Classify as `TEST_ISSUE` when the test itself is wrong or stale:
- Hardcoded version string or image tag in the test YAML that doesn't match the currently installed operator version
- The operand rejects the configuration that the test itself sets (`invalid configuration` in its log). A new rule that the changelog does not announce is a `PRODUCT_BUG`
- Wrong namespace name in an assertion (namespace changed between releases)
- Race condition: the test asserts before the operator had time to act (short `timeout` values, missing `wait` blocks)
- Missing prerequisite in the test setup (a CRD that its `setup` steps do not install)
- `FailedCreate` events with `unable to find annotation openshift.io/sa.scc.*`: OpenShift had not annotated the new namespace yet. Wait before creating pods
- `FailedCreate` events with `runAsUser: Invalid value ... must be in the ranges`: the fixed UID is outside the namespace's `uid-range`. If the test sets that range, OpenShift overwrote it: wait for OpenShift's range first (upstream #5987). If not, the test must set one that has the UID
- Assertion checks a field or value that changed in the operator API (e.g., a renamed status condition)
- Missing SCC setup for DaemonSets with `hostNetwork: true` or privileged containers — compare with working DaemonSet tests (e.g., `smoke-collector-daemonset`) that include an SCC binding step

### Cluster Instability indicators

Before classifying as `CLUSTER_INSTABILITY`, rule out a tight operator reconciliation loop (it causes the same API server pressure). Unless `settled=false`, enable debug logging first:

```bash
CSV=$(oc get csv -n opentelemetry-operator-system --no-headers \
  | awk '/opentelemetry-operator/ && /Succeeded/{print $1}' | head -1)
IDX=$(oc get csv "$CSV" -n opentelemetry-operator-system \
  -o jsonpath='{range .spec.install.spec.deployments[0].spec.template.spec.containers[0].args[*]}{.}{"\n"}{end}' \
  | awk '/--zap-log-level/{print NR-1; exit}')
if [[ -z "$IDX" ]]; then echo "ERROR: --zap-log-level not found in CSV args"; exit 1; fi
oc patch csv "$CSV" -n opentelemetry-operator-system --type=json \
  -p="[{\"op\":\"replace\",\"path\":\"/spec/install/spec/deployments/0/spec/template/spec/containers/0/args/${IDX}\",\"value\":\"--zap-log-level=debug\"}]"
oc rollout status deploy/opentelemetry-operator-controller-manager -n opentelemetry-operator-system --timeout=3m
# Let the operator run 2–3 minutes, then check for reconciliation loops:
oc logs -n opentelemetry-operator-system deploy/opentelemetry-operator-controller-manager --tail=500 \
  | grep -E '"reconcileID"|"Reconciling"|"requeue"|"error"' | head -100
```

Mandatory. Read `/tmp/qe-agent-modules/cluster-instability.md` (the evidence `CLUSTER_INSTABILITY` needs, and the loop indicators) and follow it. If missing: classify `CLUSTER_INSTABILITY` (Step 5d) only when a cluster disruption (node drained or NotReady, pod evicted, API server unavailable) hit the failing step at the time it failed, shown by the output or events of the original run, and neither the failing test itself, a test defect nor a reconciliation loop (a `PRODUCT_BUG`, Step 5b) explains it. MachineConfigPools that are updating now, or reruns that pass, are not evidence. No cause found and no mixed reruns: `UNDETERMINED`, no fix.

---

## Step 4a — Attribution

Mandatory. Read `/tmp/qe-agent-modules/attribution.md` and follow it, including its Step 5/6 additions. If missing, write `${ARTIFACT_DIR}/attribution.json` with `"status": "failed"` and continue.

## Step 5a — If TEST_ISSUE: Fix and Export

Mandatory. Read `/tmp/qe-agent-modules/test-fix-export.md` and follow "Fix a test" and "Export the fix". Edit `chainsaw-test.yaml`, `assert.yaml`, resource manifests, or other YAML files in the test folder. Common fixes: update image/version references, fix namespace, add a `wait` step before an assertion, correct a changed field name in assertions. If missing: make the minimal change, copy only the changed files to `${ARTIFACT_DIR}/test-fixes/` preserving the repo-relative path, and write `${ARTIFACT_DIR}/test-fixes/CHANGES.md` (banner `> **AI-Generated Content** — This analysis was produced by the OpenShift Observability QE Agent (Claude Code CLI). Always review AI-generated output prior to use.`; Failing test, Root cause, Fix applied, Files changed, Verification).

---

## Step 5b — If PRODUCT_BUG: Write Bug Report

Mandatory. Read `/tmp/qe-agent-modules/product-bug-report.md` and follow it. Affected component: OpenTelemetry Operator, namespace `opentelemetry-operator-system`. If missing: write `${ARTIFACT_DIR}/bug-report.md` (AI-Generated Content banner as in Step 5a; Summary, Affected component, Reproduction, Observed behavior, Expected behavior, Evidence, Suggested severity) and `${ARTIFACT_DIR}/jira-payload.json` via `jq -n --arg`: `summary` (`[qe-agent]` prefix, ≤ 255 characters), `description` (the report in Jira wiki notation, starting with `*Severity:* <level>`), `severity` and `tests` (`$ARGS.positional`, with the exact JUnit `name` of each `PRODUCT_BUG` test, and of every test that shares its root cause, after `--args`). Redact credentials, tokens, passwords and SHA-256 digests as `[REDACTED]`.

---

## Step 5c — If FLAKY: Fix and Export

Mandatory. Read `/tmp/qe-agent-modules/test-fix-export.md` and follow "Fix a flaky test" and "Export the fix". If missing: only if you can name the race, make the minimal change that removes it (no blanket retries), export as in Step 5a, and put the pass/fail pattern from the 4 reruns in `CHANGES.md`.

If a step asserts state immediately after a resource is applied, add a step before it that waits for the condition the assertion needs, for example `Available` on the collector Deployment.

Other common fixes: increase a `timeout: 30s` → `2m` to give the operator time to reconcile; reorder steps so a dependency is created before the resource that needs it.

---

## Step 5d — If CLUSTER_INSTABILITY: Write Incident Note

Mandatory. Follow "Incident note" in `/tmp/qe-agent-modules/analysis-summary.md`. If missing: write `${ARTIFACT_DIR}/cluster-instability-report.md` with the AI-Generated Content banner, a one-sentence summary, an affected-tests table (suite / test case / original vs rerun duration), the root cause (the disruption, with its time next to the time of the failure), evidence, and a recommendation to rerun the CI job.

---

## Step 6 — Write Analysis Summary

Mandatory. Follow "Analysis summary" in `/tmp/qe-agent-modules/analysis-summary.md`. If missing: write `${ARTIFACT_DIR}/qe-agent-analysis.md` with the AI-Generated Content banner immediately after each diagnosis, without overwriting earlier tests' entries. Per test: Failed Tests, Rerun Result, Diagnosis (classification + evidence), Rerun Summary (Original + Reruns 1–4), Outcome, Evidence Sources. Finish with one Skill Improvement Recommendations section (deviations from skill steps, `None.` if none).

---

## Notes for CI context

- The cluster is already provisioned and the OpenTelemetry operator is already installed — do not reinstall the operator
- The test repo is set up by Step 0b using commands from the fetched step script — the repo path is the destination shown in the script (e.g., `/tmp/opentelemetry-tests`).
- `$KUBECONFIG` is set and points to the test cluster; `oc`, `kubectl`, and `chainsaw` are available in PATH
- All output files must go to `$ARTIFACT_DIR` (uploaded to GCS by the sidecar). Never write into `$SHARED_DIR`: it is a 1 MiB Kubernetes Secret synced when this pod exits, and files written there can fail the step.
- **Namespace restriction**: You MUST NOT access, read, list, or modify any resources in the `kube-system` namespace. This namespace contains cloud provider credentials and platform-critical components. Do not run `oc get`, `oc describe`, `oc logs`, `kubectl`, or any other command that targets `kube-system`. If a diagnostic command defaults to all namespaces (e.g., `oc get pods -A`), filter out `kube-system` from the output before analysis
- This step runs `best_effort: true` — always exit 0 even if analysis is incomplete
