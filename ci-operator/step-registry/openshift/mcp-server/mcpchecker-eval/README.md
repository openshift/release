# openshift-mcp-server-mcpchecker-eval step registry

Reusable CI steps for running [mcpchecker](https://github.com/mcpchecker/mcpchecker)
evaluations against the [openshift-mcp-server](https://github.com/openshift/openshift-mcp-server)
on a live OCP cluster. Designed to support both pre-merge (presubmit) and scheduled
(periodic) workflows via env-var and eval-target parameterization.

## Structure

```
mcpchecker-eval/
├── openshift-mcp-server-mcpchecker-eval          # core eval step (shared)
├── vertex-setup/                                  # credential setup: Vertex AI
├── credentials-setup/                             # credential setup: model API key
├── vertex/                                        # chain: vertex-setup → eval
└── model-api/                                     # chain: credentials-setup → eval
```

## Design intent

All evaluation logic lives in the single **`openshift-mcp-server-mcpchecker-eval`** step,
parameterized entirely by environment variables. Credential sourcing is separated into
provider-specific **setup steps** that write exports to `${SHARED_DIR}/mcpchecker-creds.env`,
which the eval step sources at startup. This keeps the eval step provider-agnostic and
makes adding a new provider a matter of adding a new setup step and chain.

The two chains are:

| Chain | Credential source | Typical use |
|---|---|---|
| `openshift-mcp-server-mcpchecker-eval-vertex` | `ocp-mcp` secret (GCP service account) | Gemini or Anthropic via Vertex AI |
| `openshift-mcp-server-mcpchecker-eval-model-api` | `ocp-mcp` secret (`openai-token` key) | Any non-Vertex provider |

Agent, model, and judge selection are specified entirely within the in-repo eval config
pointed to by `EVAL_CONFIG`. The credential setup steps exist only to surface authentication
material (service account files, API keys) that the eval config's agent definition requires;
they do not drive model routing themselves.

Both chains run against a live OCP cluster provisioned by the `ipi-aws` workflow.
`kubectl` is unavailable in the CI image; the eval step symlinks `oc` (provided via
`cli: latest`) to satisfy eval setup scripts that call `kubectl`.

## Eval step parameters

All set via `steps.env` in the calling CI config:

| Variable | Default | Purpose |
|---|---|---|
| `EVAL_CONFIG` | `evals/openai-agent/eval.yaml` | Repo-relative path to the eval YAML |
| `EVAL_LABEL_SELECTOR` | `suite=core` | Label filter passed to `mcpchecker check` |
| `EVAL_SUITE` | `` | Select OpenShift prerequisite setup for a toolset periodic; empty keeps the existing behavior |
| `TOOLSETS` | `core,config` | MCP server toolsets to start |
| `TASK_PASS_RATE` | `0.0` | Minimum fraction of tasks that must pass (0.0 = no gate) |
| `ASSERTION_PASS_RATE` | `0.0` | Minimum fraction of assertions that must pass (0.0 = no gate) |
| `GOOGLE_CLOUD_LOCATION` | `` | Vertex AI region (e.g. `us-east5`); Vertex chain only |
| `GOOGLE_CLOUD_PROJECT` | `` | GCP project ID; Vertex chain only |
| `GEMINI_USE_VERTEX` | `` | Set to `"1"` for Google Gemini via Vertex AI |
| `ANTHROPIC_USE_VERTEX` | `` | Set to `"1"` for Anthropic Claude via Vertex AI |

Artifacts written to `${ARTIFACT_DIR}`: `mcpchecker-out.json` and `junit_mcpchecker.xml`.

For toolset periodics, set `EVAL_SUITE` to the suite name as well as the matching
`EVAL_CONFIG`, `EVAL_LABEL_SELECTOR`, and `TOOLSETS`. The eval step installs
missing Argo CD CRDs or Tekton Pipelines and runs the NetObserv mock with
cleanup on exit. OVN-Kubernetes requires running `ovnkube-node` pods. KubeVirt still needs
the dedicated vertex-kubevirt chain (CNV deploy). The `core` suite retains
its previous storage setup; its resize-PVC task needs the `csi-hostpath-sc`
StorageClass to run successfully.

The `kiali` suite installs OSSM/Sail operators, patches the Kiali operator
`Subscription` so `KIALI_CR_ALLOWED_NAMESPACES=**` (the Kiali CR lives in
`istio-system`), then runs `ossm-install-istio`, Bookinfo, and health checks.
It port-forwards the Kiali console to `localhost:20001` for the MCP toolset
config and runs `make clean-kiali-openshift` on exit. Use `TOOLSETS=core,config,ossm`
(the server registers the Kiali tools under the `ossm` toolset name on release-1.0).
CI-only Kiali/OSSM helpers (subscription patch, IPI-safe Kiali health check, `envsubst`
install) live in the eval `*-commands.sh` because release-1.0 of openshift-mcp-server is
frozen; the step-registry also allows only `*-commands.sh` files per ref (no extra `.sh`).

## Usage

### Presubmit — Vertex AI provider (Gemini or Anthropic)

```yaml
- as: mcpchecker-eval-google-core
  optional: true
  steps:
    cluster_profile: openshift-org-aws
    env:
      EVAL_CONFIG: evals/core-eval-testing/builtin-google/eval-core.yaml
      EVAL_LABEL_SELECTOR: suite=core
      GEMINI_USE_VERTEX: "1"
      GOOGLE_CLOUD_LOCATION: us-east5
      GOOGLE_CLOUD_PROJECT: ocp-mcp-server-team
    test:
    - chain: openshift-mcp-server-mcpchecker-eval-vertex
    workflow: ipi-aws
```

Switch to Anthropic by setting `ANTHROPIC_USE_VERTEX: "1"` (and clearing `GEMINI_USE_VERTEX`)
and pointing `EVAL_CONFIG` at the Anthropic eval YAML. The chain is identical.

### Periodic — non-Vertex provider

```yaml
- as: periodic-mcpchecker-eval
  cron: 0 9 * * 1
  steps:
    cluster_profile: openshift-org-aws
    env:
      EVAL_CONFIG: evals/core-eval-testing/builtin-openai/eval-core.yaml
      EVAL_LABEL_SELECTOR: suite=core
      TASK_PASS_RATE: "0.8"
      ASSERTION_PASS_RATE: "0.8"
    test:
    - chain: openshift-mcp-server-mcpchecker-eval-model-api
    workflow: ipi-aws
```

The agent, model, and judge are configured inside the eval YAML (`EVAL_CONFIG`). The
`ocp-mcp` secret in the `test-credentials` namespace must include an `openai-token`
key with the API key that eval config's agent definition requires.

### Adding a new provider

1. Create a new `<provider>-setup/` directory with a ref that mounts the relevant secret
   and appends exports to `${SHARED_DIR}/mcpchecker-creds.env`.
2. Create a `<provider>/` directory with a chain that runs your setup step followed by
   `openshift-mcp-server-mcpchecker-eval`.
3. Add an `OWNERS` file to both directories.
4. Run `make registry-metadata` to regenerate metadata.
