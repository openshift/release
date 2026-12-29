# CLUSTER_INSTABILITY Classification (Step 4)

This is the classification rule for `CLUSTER_INSTABILITY`, shared by every QE agent skill. The skill's Step 4 gives you the operator-specific commands to read the operator logs, in most skills after enabling debug logging. When `settled=false`, do not enable it: read the existing logs, and say so if they cannot rule out a reconciliation loop. Apply this module to what they show.

`CLUSTER_INSTABILITY` is easy to over-call, and a wrong one hides a real test or product bug behind "rerun the job". Treat it as the last explanation, not the first.

## 1. What is not evidence

- **The state of the cluster now.** Tests can change cluster-wide settings, such as the TLS profile, and leave a rollout behind. MachineConfigPools or nodes that were updating when this step started, as recorded in `${ARTIFACT_DIR}/qe-agent-cluster-state.txt`, are usually the result of the last tests. They explain a failure only when the rollout had started before it: compare the time of the failure with the first drain or reboot in the node events (`oc get events -n default --sort-by=.lastTimestamp`). The creation times of the `rendered-*` MachineConfigs in that file do not show when a rollout started: going back to an earlier configuration creates none.
- **Operator restarts on their own.** Test steps restart the operator on purpose, for example to change its environment variables. Check the step script before you read a restart as a symptom.
- **Reruns that pass.** They only show that the failure is intermittent. A race in the test or in the product looks the same.
- **A shorter rerun.** A failed run lasts as long as its timeouts, so a passing one is always faster.

## 2. The four conditions

Classify as `CLUSTER_INSTABILITY` only when **all four** hold:

1. **The disruption hit this test, at the time it failed.** The output or events of the original run show it on the resources of the failing step: its node was drained or NotReady, its pod was evicted, or its API request failed because the API server was unavailable. Give the time of the failure and the time of the disruption: they must overlap. The times are in the console output of the test run (`${QE_JUNIT_DIR}/qe-agent-test-output.log`, when it exists), in the node events (`oc get events -n default --sort-by=.lastTimestamp`: drains, reboots, NotReady) and in the node conditions, which keep only the last change. Without both times this condition is not met: when you do see a disruption during the run but cannot place the failure in time, report it as a possible cause and classify as the end of this section says.
2. **The failing test did not cause it.** A test that triggers a rollout or a restart must tolerate it, in its cleanup too. When it does not, that is a `TEST_ISSUE`, unless the cluster or the product did not recover from it as it should, or too late: then find the cause there.
3. **No fixable test defect.** If a timeout, version pin, selector or assertion would fail under foreseeable cluster load, including normal scheduling pressure during node updates, that is a `TEST_ISSUE` to fix, not infrastructure instability.
4. **No tight reconciliation loop** (section 3).

When all four hold, `CLUSTER_INSTABILITY` takes precedence over `FLAKY`. Proceed to Step 5d.

When one does not hold, explain the original failure from its own error message, events and logs, and classify it as the skill's Step 4 says. Only if the original output, the Step 4 diagnostics and the test source all fail to show the cause, use, before the skill's own routing:

- `NOT_REPRODUCED` when all 4 reruns passed and the skill defines it.
- `FLAKY` when the reruns were mixed and the skill allows it. Do Step 5c only if you can name the race, otherwise write no fix.
- `UNDETERMINED` in every other case, also when no rerun was possible.

For `NOT_REPRODUCED` and `UNDETERMINED`, record the skip in Step 4a, skip Steps 5a to 5d, do not invent a fix, and go to Step 6.

## 3. Rule out a reconciliation loop

A tight operator reconciliation loop looks like cluster instability from outside: API server pressure, slow reconciles, timeouts. Check for it only when condition 1 holds or the symptoms point to it.

A loop shows as: the same resource reconciled more than once every 2–3 seconds; sub-second `requeue` entries with no intervening success or "Reconciling finished" message; queue depth growing over time; or rate-limiting `Reconciler error` followed by rapid requeue.

A healthy operator shows reconciles of the same object 10 or more seconds apart, no sub-second `requeue` entries, and low, stable log volume.

If a loop is found, reclassify as `PRODUCT_BUG` and write the bug report in Step 5b.
