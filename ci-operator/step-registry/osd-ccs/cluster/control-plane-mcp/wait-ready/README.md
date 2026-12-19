# Bounded control plane MachineConfigPool readiness gate

`osd-ccs-cluster-operators-wait-ready` waits for every ClusterOperator to stop
progressing and nothing else. In an OSD GCP 4.22 run that wait was satisfied
and the e2e suite started while the master `MachineConfigPool` was still
rolling out a post-install rendered configuration: a control plane node was
being rebooted by the machine-config operator, the existing e2e node health
assertion saw it as not ready, and the pool finished about six minutes after
the preflight had already declared the cluster ready.

The e2e assertion was right. What was missing was a gate that refuses to start
the suite while the control plane is still being rewritten. This step is that
gate.

Lint the delivered script from the repository root:

```sh
shellcheck ci-operator/step-registry/osd-ccs/cluster/control-plane-mcp/wait-ready/*commands.sh
```

## Disabled by default, and why

The gate is behind `OSD_CCS_CONTROL_PLANE_MCP_GATE`, which must be exactly
`"true"`. Any other value, including the default, short-circuits the step
before it issues a single API call; it publishes the usual outcome document
with `"result": "disabled"` and `"reason": "opt_in_required"`, and exits 0.

The step sits in the `rosa-e2e-osd-gcp` workflow, so every job that uses that
workflow runs it; only a job that sets the switch performs a read. At the time
of writing `osd-gcp-e2e-staging-stable-4-22` is the only one that does. The
other consumer of the workflow runs the step with the switch at its default:
no cluster read, no added wait and no new permission requirement, at the cost
of one extra short-lived pod in `pre`.

Nothing about the e2e node assertion, the ClusterOperator wait that precedes
this step, or any other step is changed by this addition.

## What convergence means here

Each poll is one read-only `GET` of the `master` pool, projected server-side by
a go-template into a fixed set of fields. The gate passes only when *all* of
these hold, on `OSD_CCS_CONTROL_PLANE_MCP_STABLE_POLLS` consecutive polls:

- `status.observedGeneration` equals `metadata.generation`. A status that has
  not caught up with the spec describes an earlier generation, so its
  conditions and counts say nothing about the rollout in flight.
- `spec.configuration.name` is present and `status.configuration.name` equals
  it. This is the difference between a desired configuration having been
  *chosen* and having been *applied*.
- `Updated=True`, `Updating=False`, `Degraded=False`, `NodeDegraded=False` and
  `RenderDegraded=False` are each present with exactly that value. A condition
  that is absent, or carries a value outside the API's enum, is not treated as
  satisfied; the machine-config operator sets all five on every sync, so an
  absent one is itself a signal.
- `machineCount > 0`, `updatedMachineCount == machineCount`,
  `readyMachineCount == machineCount`, `unavailableMachineCount == 0` and
  `degradedMachineCount == 0`, with every count parseable as an integer.

Requiring more than one consecutive converged poll is deliberate. A single
converged read can land in the window between a new rendered configuration
being created and the pool reporting that it has started to roll it out, which
is the shape of the failure this step exists to prevent. For the same reason,
a `spec.configuration.name` that changes mid-wait restarts the stability
requirement and is counted in the published snapshot.

The window this buys is finite and worth stating plainly: with the defaults
(`STABLE_POLLS=3`, `POLL_SECONDS=15`) the pool has to look converged across 30
seconds of observation. A machine config rendered after the last read is still
outside what this gate can see. It narrows the race that produced the incident
above; it does not abolish it, and it is not a substitute for the e2e health
assertions that follow.

## Failure is loud

| Situation | Outcome | Exit |
| --- | --- | --- |
| Converged within budget | `converged` | 0 |
| Disabled | `opt_in_required` | 0 |
| Pool still rolling out when the budget runs out | `timeout_waiting_for_convergence` | 1 |
| `Degraded`, `NodeDegraded`, `RenderDegraded` or `degradedMachineCount > 0` sustained for `OSD_CCS_CONTROL_PLANE_MCP_DEGRADED_POLLS` polls | `degraded` | 1 |
| Read denied (403) or not authenticated (401), confirmed over consecutive polls | `rbac_denied` | 1 |
| Pool absent, confirmed over consecutive polls | `pool_not_found` | 1 |
| Status that cannot be parsed, confirmed over consecutive polls | `invalid_state` | 1 |
| Any other read failure that outlasts the budget | `lookup_error` | 1 |
| `oc` missing from the image | `tooling_unavailable` | 1 |

There is no "could not check, carrying on" path. An RBAC or API failure means
the rollout was not observed, and a gate that cannot observe the rollout must
not assert that it finished. The step is opt-in precisely so that this
strictness is confined to the one job that asked for it.

Only a failure class that cannot resolve itself ends the wait early, and only
when the *same* class repeats on consecutive polls. An incomplete discovery
response (`the server doesn't have a resource type ...`), which an apiserver
can emit while it is restarting, is treated as transient and retried rather
than read as an absent pool.

A failure here fails the `pre` phase, so the test phase does not run and the
`post` phase still deprovisions the cluster.

## The published snapshot

`${ARTIFACT_DIR}/control-plane-mcp-gate/gate-outcome.json` is written on every
path, including the disabled one. It is assembled from integers and tokens
drawn from a fixed vocabulary defined in the script — `result`, `reason`, the
five condition values, a lookup classification, the five machine counts, the
poll count and the elapsed seconds. The build log carries the same reduced
view, one line per poll.

Object names, rendered configuration names, node names, condition messages and
API error text never reach the artifact directory or the log. The rendered
configuration name is read, but only ever compared in memory: that comparison
is what detects a rollout restarting mid-wait, and the name itself is not
published. The API server's error text is written only to a private `0700`
scratch directory, which is refused if `TMPDIR` resolves under `ARTIFACT_DIR`
or `SHARED_DIR`, and is removed on exit and on signals.

Each tunable is clamped to a documented range, and a value outside it — or a
value that is not a number — falls back to the declared default rather than
failing the step.

## Why not an existing step

`interop-opp-wait-mcp` waits on every non-paused pool and then asserts
ClusterOperator and node health itself. That is a different contract: it is
owned by the interop jobs, it is not opt-in, and adopting it here would add a
second node assertion in `pre` and widen the gate well past the control plane
question this job has. This step deliberately checks one pool, read-only,
within a bounded budget, and leaves every other assertion where it is.

## Permissions

The step issues `get machineconfigpool/master` and nothing else. The
credential, context and proxy configuration are the ones the surrounding
workflow already established; no mount, role, binding or interactive access is
added, and none should be added to enable it. If the identity the workflow
already uses cannot read the pool, the gate reports `rbac_denied` rather than
guessing.
