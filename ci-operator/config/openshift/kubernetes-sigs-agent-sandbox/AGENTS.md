# AGENTS.md — Guide for AI Coding Agents (agent-sandbox CI config)

Guidance for AI agents working on the **agent-sandbox** `ci-operator`
configuration — pipeline images, releases, and periodic job definitions.

**Scope split** — keep changes in the right place:
- **This file** covers the *config side*: pipeline images, `build_root`,
  `base_images`, `releases`, and the `tests` that wire jobs to workflows.
- Step/chain/workflow authoring lives in
  [`../../../step-registry/agent-sandbox/AGENTS.md`](../../../step-registry/agent-sandbox/AGENTS.md).

Read the repository-root `CLAUDE.md` first for general repo structure.

## File Location & Layout

- This file: `ci-operator/config/openshift/kubernetes-sigs-agent-sandbox/AGENTS.md`
- Generated Prow jobs (never edit by hand): `ci-operator/jobs/openshift/kubernetes-sigs-agent-sandbox/`

Config files follow the naming convention:
```
openshift-kubernetes-sigs-agent-sandbox-main__<variant>.yaml
```

### Config Variants

One file per OCP version, all test types (kata, standalone, peerpods) grouped together:

| Variant | Contents | OCP version |
|---|---|---|
| `__422` | Azure kata + GCP kata + Azure standalone with downstream verify | 4.22 |
| `__421` | Azure kata + GCP kata + Azure standalone with downstream verify | 4.21 |
| `__500` | Azure kata + GCP kata + Azure standalone with downstream verify | 5.0 |

Peerpods tests will be added to the version files once profile access is granted.

## Pipeline Images

### `build_root`
All variants use: `rhel-9-golang-1.26-openshift-4.23`

### `releases`
- OCP 4.21 and 4.22: `integration` mode — resolves `upi-installer` automatically
  from the imagestream, no `base_images` needed.
- OCP 5.0: `release` mode with `channel: candidate`, `version: "5.0"` — requires
  explicit `base_images: upi-installer` pointing to `ocp/5.0`.

### Catalog Image
All variants share a single catalog image (`AGENT_SANDBOX_CATALOG_IMAGE`).
When updating, change the image reference in every variant file.

## Scheduling Conventions

Jobs are staggered by weekday to avoid overlapping cluster provisioning:

| Day | Jobs | Variant |
|---|---|---|
| Monday | kata-e2e-azure, kata-e2e-gcp | `__422` |
| Tuesday | kata-e2e-azure, kata-e2e-gcp | `__421` |
| Wednesday | kata-e2e-azure, kata-e2e-gcp | `__500` |
| Friday | e2e-azure (standalone + downstream verify) | `__422` |
| Saturday | e2e-azure (standalone + downstream verify) | `__421` |
| Sunday | e2e-azure (standalone + downstream verify) | `__500` |

All jobs run at 06:00 UTC. Cron format: `0 6 * * <day>`.

## Tests

### `unit` (presubmit, non-variant)

Runs `go test` for the Go packages that carry downstream-only code and tests:
`api`, `cmd`, `controllers`, `extensions`, `internal`, and `sandbox-router`.
This covers the OpenShift TLS profile plumbing (`internal/tlsutil`,
`cmd/agent-sandbox-controller`), the downstream metric families
(`internal/metrics`), and the sandbox-router config/TLS code. It runs from the
`src` image.

It is defined in the non-variant
`openshift-kubernetes-sigs-agent-sandbox-main.yaml`, not in a version variant,
so its context stays `ci/prow/unit` when a variant is retired.

This is the repo's first presubmit. Because Prow's branch protection uses
`protect-tested-repos: true`, `ci/prow/unit` becomes a required status on
`main`. `skip_if_only_changed` keeps docs-, site-, helm-, and FBC-only PRs
from running the Go tests; Prow reports the job as skipped (success) in that
case, so the required status is still satisfied.

### `e2e-azure` (periodic)

Runs the `agent-sandbox-e2e-azure` workflow: Azure standalone e2e followed by
`agent-sandbox-verify-downstream`, which checks the downstream-only cluster
configuration (secure metrics, service-ca serving certs, ServiceMonitor,
NetworkPolicies, router TLS, TLS profile adherence, CSV annotations). See the
step-registry AGENTS.md for the full assertion list.

## Cluster Profiles

| Profile | Used by | Notes |
|---|---|---|
| `openshift-org-azure` | Kata Azure tests | General-purpose, open to openshift org |
| `openshift-org-gcp` | Kata GCP tests | General-purpose, open to openshift org |
| `azure-qe` | Peerpods Azure tests | Shared with SCO; has NAT gateway permissions |
| `aws-sandboxed-containers-operator` | Peerpods AWS tests | Shared with SCO; has IAM/SG permissions |

The peerpods profiles are shared quota pools with the sandboxed-containers-operator
team. Profile ownership for this repo is pending approval in a separate PR.

## Adding a New OCP Version

1. Copy an existing version file and rename with the version number
   (e.g., `__510.yaml`)
2. Update `releases.latest` to the target version
3. For OCP 5.0+: use `release` mode and add `base_images: upi-installer`
4. Add all test types (kata, standalone, peerpods) as test entries
5. Add an `e2e-azure` periodic for the new version
6. Do not copy the `unit` presubmit into the variant; it lives in the
   non-variant config so the `ci/prow/unit` context stays stable
7. Stagger cron schedules to avoid overlap
8. Run `make update`

## Verify Changes

```bash
make ci-operator-config    # determinize config formatting
make jobs                  # generate Prow jobs + checkconfig validation
```
