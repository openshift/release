# medik8s-operator-label-filter-preflight

Clusterless Ginkgo dry-run gate for **stability:candidate** jobs that run from
medik8s **operator** repositories (where `src` is the operator checkout).

For jobs whose `src` image is already `openshift/rhwa-system-tests`, use
`medik8s-label-filter-preflight` instead.

## Behavior

1. Clones `openshift/rhwa-system-tests` `main` into a writable temp dir.
2. Runs `scripts/test-runner.sh --dry-run` with `ECO_DRY_RUN=true` against
   `ECO_TEST_FEATURES` / `ECO_TEST_LABELS` from the job env (image:
   `pr-test-runner`).
3. If the label filter selects **zero** specs, the step **fails**.
4. A failing `pre` step causes OpenShift CI to **skip remaining pre/test steps**,
   including `ipi-aws-pre` / cluster install. `post` steps still run.

## Resource caveats (intentional)

| Avoided | Not avoided |
| --- | --- |
| AWS IPI cluster creation | Boskos / `cluster_profile` **lease** (acquired before any step) |

Empty candidate suites therefore leave the optional PR job **red** until at
least one matching `stability:candidate` spec exists. That is preferred over
spending a full cluster on a no-op run.

## Wiring

Override workflow `pre` (test-level `pre` replaces `ipi-aws` pre):

```yaml
pre:
- ref: medik8s-operator-label-filter-preflight
- chain: ipi-aws-pre
```

Requires the job config to build the `pr-test-runner` image (same image used by
`medik8s-source-build-and-install` and the operator PR e2e-test steps).

## Related

- Sibling step: `medik8s-label-filter-preflight` (`from: src`, no clone)
- Label constant: `stability:candidate` in `openshift/rhwa-system-tests`
- On preflight failure, `${SHARED_DIR}/e2e-test-skipped-by-preflight` lets
  `medik8s-analyze-e2e-failure` exit without polling for missing `e2e-test`
  artifacts
