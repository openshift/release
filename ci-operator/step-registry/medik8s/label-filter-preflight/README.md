# medik8s-label-filter-preflight

Clusterless Ginkgo dry-run gate used by **stability:candidate** daily and
optional PR jobs.

## Behavior

1. Runs `scripts/test-runner.sh --dry-run` with `ECO_DRY_RUN=true` against
   `ECO_TEST_FEATURES` / `ECO_TEST_LABELS` from the job env (image: `src`).
2. If the label filter selects **zero** specs, the step **fails**.
3. A failing `pre` step causes OpenShift CI to **skip remaining pre/test steps**,
   including `ipi-aws-pre` / cluster install. `post` steps still run.

## Resource caveats (intentional)

| Avoided | Not avoided |
| --- | --- |
| AWS IPI cluster creation | Boskos / `cluster_profile` **lease** (acquired before any step) |

Empty candidate suites therefore leave the periodic **red** until at least one
matching `stability:candidate` spec exists. That is preferred over spending a
full cluster on a no-op run.

## Wiring

Override workflow `pre` (test-level `pre` replaces `ipi-aws` pre):

```yaml
pre:
- ref: medik8s-label-filter-preflight
- chain: ipi-aws-pre
```

## Intentional coverage gaps

Default per-operator candidate jobs exclude non-default workflows
(`tier:upgrade`, `tier:upgrade-operator`, `tier:upgrade-cluster`,
`tier:fresh-install`, `tier:interop`, disconnected-only paths, etc.).

Dedicated lanes exist for some of those combinations (today: interop candidate
jobs select `tier:interop && stability:candidate`). Upgrade candidate lanes are
out of scope until added. Almost all other jobs use `!stability:candidate`.
Jobs that **select** `tier:preview` (today:
`e2e-system-tests-sbr-pr-aws-odf-block-per-node`) intentionally leave candidates
enabled so preview candidates can still be exercised in PR CI.

## Related

- Label constant: `stability:candidate` in `openshift/rhwa-system-tests`
- Stable jobs use `!stability:candidate`, except preview-selecting jobs and
  dedicated candidate PR/daily jobs (including interop candidate)
- On preflight failure, `${SHARED_DIR}/e2e-test-skipped-by-preflight` lets
  `medik8s-analyze-e2e-failure` exit without polling for missing `e2e-test`
  artifacts
