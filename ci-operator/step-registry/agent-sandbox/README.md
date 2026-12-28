# Agent-Sandbox CI Step Registry

Reusable CI components for the
[agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) operator,
which extends Kubernetes with sandbox-based workload isolation using kata
containers and peer-pods (cloud API adaptor).

## Steps (Refs)

### `agent-sandbox-install-operator`

Installs the agent-sandbox operator via OLM on an existing OCP cluster.

1. Applies Konflux FBC mirror image content source policies
2. Waits for MachineConfigPool rollout (mirror config triggers node reboot)
3. Creates CatalogSource from the Konflux FBC image
4. Creates Namespace, OperatorGroup, and Subscription
5. Waits for ClusterServiceVersion `Succeeded` phase
6. Waits for the controller-manager deployment `Available`

| Env var | Default | Description |
|---|---|---|
| `AGENT_SANDBOX_INSTALL` | `"true"` | Set to `"false"` to skip installation |
| `AGENT_SANDBOX_CATALOG_IMAGE` | *(required)* | Konflux FBC catalog image reference |
| `AGENT_SANDBOX_PACKAGE` | `"agent-sandbox-operator"` | OLM package name |
| `AGENT_SANDBOX_CHANNEL` | `"stable"` | Subscription channel |
| `AGENT_SANDBOX_NAMESPACE` | `"agent-sandbox-operator-system"` | Target namespace |

### `agent-sandbox-e2e-test`

Runs the agent-sandbox Go e2e test suite using `gotestsum`.

Tests are sourced from `./test/e2e/extensions/...` in the agent-sandbox
repository (built into the `src` image). The test binary uses `oc` (injected via
`cli: latest`) to interact with the cluster.

| Env var | Default | Description |
|---|---|---|
| `SANDBOX_RUNTIME_CLASS` | `"kata"` | RuntimeClass to test (`kata`, `kata-remote`, or `default`) |
| `SANDBOX_TEST_TIMEOUT` | `"30m"` | Go test timeout |
| `SANDBOX_TEST_PATTERN` | `"TestRuntimeClassLifecycle\|TestRuntimeClassStartupComparison"` | Go test `-run` pattern filter |

### `agent-sandbox-verify-downstream`

Verifies the downstream-only OpenShift configuration of the operator after
`agent-sandbox-install-operator` has installed it via OLM. It asserts:

- the Konflux `ImageTagMirrorSet`/`ImageDigestMirrorSet` redirect the
  downstream operator, bundle, and router images;
- the controller serves HTTPS metrics on 8443 with the service-ca serving
  certificate and mounts `/etc/metrics-certs`;
- the `agent-sandbox-metrics-tls` Secret and `agent-sandbox-serving-ca`
  ConfigMap are populated by the service-ca operator;
- the `controller-manager-metrics-monitor` ServiceMonitor scrapes over HTTPS
  with the service-ca bundle;
- the controller and router NetworkPolicies restrict DNS egress to
  `openshift-dns:5353` and allow scraping from `openshift-monitoring`;
- the sandbox-router serves its TLS proxy on 8443 and secure metrics on 9090
  with the `sandbox-router-tls` serving certificate;
- both service accounts can read `config.openshift.io/apiservers` for the TLS
  profile watcher;
- the secure endpoints accept a handshake at the cluster APIServer profile
  minimum and reject the version below it (a positive control distinguishes a
  server rejection from a client-side limitation); and
- the CSV advertises the downstream OpenShift features; and
- (optionally) the downstream metrics are exposed.

| Env var | Default | Description |
|---|---|---|
| `AGENT_SANDBOX_VERIFY_DOWNSTREAM` | `"true"` | Set to `"false"` to skip verification |
| `AGENT_SANDBOX_NAMESPACE` | `"agent-sandbox-system"` | Namespace where the operator is installed |
| `AGENT_SANDBOX_VERIFY_ROUTER` | `"true"` | Verify the sandbox-router TLS proxy and secure metrics |
| `AGENT_SANDBOX_REQUIRE_DOWNSTREAM_METRICS` | `"false"` | Fail if the downstream metric families are not exposed |
| `AGENT_SANDBOX_VERIFY_TLS_MIN_VERSION` | `"true"` | Assert TLS profile minimum versions |
| `AGENT_SANDBOX_VERIFY_TIMEOUT` | `"300"` | Seconds to wait for serving certs and CA bundle |

## Workflows

### `agent-sandbox-e2e-azure`

Standalone e2e tests on Azure without OSC, followed by verification of the
downstream-only OpenShift configuration. Tests the agent-sandbox operator's
SandboxTemplate, WarmPool, and SandboxClaim lifecycle using the cluster's
default runtime (runc).

| Phase | Steps |
|---|---|
| pre | `ipi-azure-pre` → `agent-sandbox-install-operator` |
| test | `agent-sandbox-e2e-test` (SANDBOX_RUNTIME_CLASS=default) → `agent-sandbox-verify-downstream` |
| post | `ipi-azure-post` |

Cluster profile: `openshift-org-azure`

### `agent-sandbox-kata-e2e-azure`

Kata e2e tests on Azure.

| Phase | Steps |
|---|---|
| pre | `sandboxed-containers-operator-ipi-azure-pre` → `sandboxed-containers-operator-env-cm` → `sandboxed-containers-operator-install-osc-operator` → `agent-sandbox-install-operator` |
| test | `agent-sandbox-e2e-test` |
| post | `sandboxed-containers-operator-gather-must-gather` → `ipi-azure-post` |

Cluster profile: `openshift-org-azure`

### `agent-sandbox-kata-e2e-gcp`

Kata e2e tests on GCP.

| Phase | Steps |
|---|---|
| pre | `ipi-gcp-pre` → `sandboxed-containers-operator-env-cm` → `sandboxed-containers-operator-install-osc-operator` → `agent-sandbox-install-operator` |
| test | `agent-sandbox-e2e-test` |
| post | `sandboxed-containers-operator-gather-must-gather` → `ipi-gcp-post` |

Cluster profile: `openshift-org-gcp`. Uses `n2-standard-4` compute nodes
(Intel, supports nested virtualization required for kata).

### `agent-sandbox-peerpods-e2e-azure`

Peer-pods e2e tests on Azure. Uses `kata-remote` RuntimeClass with
cloud API adaptor instead of local kata VMs.

| Phase | Steps |
|---|---|
| pre | `sandboxed-containers-operator-ipi-azure-pre` → `sandboxed-containers-operator-peerpods-param-cm` → `sandboxed-containers-operator-env-cm` → `sandboxed-containers-operator-install-osc-operator` → `agent-sandbox-install-operator` |
| test | `agent-sandbox-e2e-test` (SANDBOX_RUNTIME_CLASS=kata-remote) |
| post | `sandboxed-containers-operator-gather-must-gather` → `ipi-azure-post` |

Cluster profile: `azure-qe`. The `peerpods-param-cm` step configures Azure
NAT gateway, SSH keys, managed identity, and networking.

### `agent-sandbox-peerpods-e2e-aws`

Peer-pods e2e tests on AWS.

| Phase | Steps |
|---|---|
| pre | `ipi-conf-aws` → `aws-provision-iam-user-minimal-permission` → `sandboxed-containers-operator-aws-region-override` → `ipi-install` → `sandboxed-containers-operator-peerpods-param-cm` → `sandboxed-containers-operator-env-cm` → `sandboxed-containers-operator-install-osc-operator` → `agent-sandbox-install-operator` |
| test | `agent-sandbox-e2e-test` (SANDBOX_RUNTIME_CLASS=kata-remote) |
| post | `sandboxed-containers-operator-gather-must-gather` → `ipi-aws-post` |

Cluster profile: `aws-sandboxed-containers-operator`. The `peerpods-param-cm`
step runs after cluster install because it queries the live cluster for
VPC, subnet, and security group information. Uses `AWS_REGION_OVERRIDE: us-east-2`.

## Adding a New Cloud Provider

1. Create a new workflow directory under `kata-e2e/<cloud>/` or
   `peerpods-e2e/<cloud>/`
2. Use the appropriate IPI pre/post chains for the cloud provider
3. Copy OWNERS from the parent directory
4. Add the workflow reference to a config file in
   `ci-operator/config/openshift/kubernetes-sigs-agent-sandbox/`
5. Run `make update` to generate metadata and Prow jobs

## Adding a New OCP Version

1. Create a new config variant file:
   `openshift-kubernetes-sigs-agent-sandbox-main__<NNN>.yaml`
2. Adjust `releases.latest` for the target OCP version
3. For OCP 5.0+, use `release` mode with explicit `base_images: upi-installer`
4. Add the kata and `e2e-azure` tests for the new version
5. Stagger the cron schedule to avoid overlapping with other versions
6. Run `make update`

## Clusterbot Usage

Launch a cluster with an agent-sandbox workflow for manual testing. The
workflows install the operator from a catalog image, so pass
`AGENT_SANDBOX_CATALOG_IMAGE` as a quoted environment setting (the examples
below use the catalog pinned by the periodics). These workflows are registered
in `core-services/ci-chat-bot/workflows-config.yaml`:

```
workflow-launch agent-sandbox-e2e-azure 4.22 "AGENT_SANDBOX_CATALOG_IMAGE=quay.io/redhat-user-workloads/ose-osc-tenant/agent-sandbox-test-fbc:1.0.0-1796722478"
workflow-launch agent-sandbox-kata-e2e-azure 4.22 "AGENT_SANDBOX_CATALOG_IMAGE=quay.io/redhat-user-workloads/ose-osc-tenant/agent-sandbox-test-fbc:1.0.0-1796722478"
workflow-launch agent-sandbox-kata-e2e-gcp 4.22 "AGENT_SANDBOX_CATALOG_IMAGE=quay.io/redhat-user-workloads/ose-osc-tenant/agent-sandbox-test-fbc:1.0.0-1796722478"
workflow-launch agent-sandbox-peerpods-e2e-azure 4.22 "AGENT_SANDBOX_CATALOG_IMAGE=quay.io/redhat-user-workloads/ose-osc-tenant/agent-sandbox-test-fbc:1.0.0-1796722478"
```

Use `workflow-test` instead of `workflow-launch` to also run the test phase.
`agent-sandbox-peerpods-e2e-aws` requires the
`aws-sandboxed-containers-operator` cluster profile, which clusterbot does not
provide; run it through its periodic job instead.
