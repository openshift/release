# sandboxed-containers-operator-install-osc-operator

Installs the OpenShift Sandboxed Containers (OSC) operator and configures the
cluster for the target workload (kata, peer-pods, or coco).

## Overview

This step uses Helm charts from the [confidential-devhub/charts](https://github.com/confidential-devhub/charts)
repository to install the OSC operator and configure operands. It follows a
two-phase install: first the operator (namespace, subscription, CSV), then the
operands (KataConfig, feature gates, peer-pods configuration).

The step is a no-op by default (`OSC_INSTALL=false`) so it can live in the
shared `sandboxed-containers-operator-pre` chain without affecting jobs that
do not need it.

## Workload Types

| Workload | ENABLEPEERPODS | WORKLOAD_TO_TEST | What gets configured |
|----------|---------------|-----------------|---------------------|
| kata | false | kata | KataConfig (bare metal kata runtime) |
| peer-pods | true | peer-pods | KataConfig + peer-pods-cm + peer-pods-secret |
| coco | true | coco | KataConfig + peer-pods-cm + peer-pods-secret + confidential feature gate |

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `OSC_INSTALL` | `false` | Set to `true` to enable installation |
| `OSC_CHARTS_REPO` | `https://github.com/confidential-devhub/charts.git` | Git repo URL for Helm charts |
| `OSC_CHARTS_REF` | `main` | Git ref (branch/tag/commit) |
| `CATALOG_SOURCE_IMAGE` | `""` | Custom CatalogSource image for dev/pre-GA. Resolve Quay `:latest` before installation; this step rejects it unresolved. |
| `ENABLEPEERPODS` | `false` | Enable peer-pods in KataConfig |
| `WORKLOAD_TO_TEST` | `kata` | Workload type: kata, peer-pods, or coco |
| `OSC_NAMESPACE` | `openshift-sandboxed-containers-operator` | Target namespace |

## Prerequisites

This step expects the following to be available (created by earlier steps in the chain):

- A resolved Quay `:latest` image from `sandboxed-containers-operator-pre-resolve-catalog-images`, when a Quay `:latest` catalog is configured.
- `osc-config` ConfigMap in default namespace (created by `env-cm` step)
- `peerpods-param-cm` ConfigMap in default namespace (created by `peerpods-param-cm` step, when peer-pods enabled)
- `peerpods-param-secret` Secret in default namespace (created by `peerpods-param-cm` step, when peer-pods enabled)
- `${SHARED_DIR}/konflux-mirrors-applied` marker (created by the `mirror-konflux` step). When it is present, the Konflux mirror sets are already applied and the OLM catalogs have settled after the rollout, so this step neither re-applies the mirrors nor rolls the nodes again. When the step runs on its own, it applies the mirrors itself as before.
