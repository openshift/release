---
name: rhdh-ocp-pool
description: >-
  List existing RHDH OCP Hive ClusterPool configurations and generate new pool
  YAML for a target OCP version and architecture, with imageSetRef aligned from
  other pools in the openshift/release repository. Covers OCP Hive pools only.
allowed-tools: Read, Bash(bash *list-cluster-pools.sh*), Bash(bash *generate-cluster-pool.sh*)
---
# RHDH OCP Cluster Pool Management

List and manage OCP Hive ClusterPool configurations for RHDH in the `openshift/release` repository. This skill covers OCP cluster pools only — K8s platform clusters (AKS, EKS, GKE) are provisioned via MAPT and OSD-GCP via a separate claim workflow.

An OCP minor version can have several pools, distinguished by architecture, region, or a variant such as FIPS.

## When to Use

Use this skill when you need to:
- List current RHDH cluster pools, their OCP versions and architectures
- Generate a new cluster pool YAML for a new OCP version or architecture
- Review cluster pool capacity (size, maxSize, runningCount)
- Remove a specific cluster pool for an end-of-life OCP version

## Prerequisites

- `yq` (v4+) must be available for YAML parsing
- Working directory must be the root of the `openshift/release` repository
- `CLAUDE_SKILL_DIR` is set automatically by the Claude Code skill loader. For manual invocation, set it to this skill's directory (e.g., `CLAUDE_SKILL_DIR=ci-operator/config/redhat-developer/rhdh/.claude/skills/rhdh-ocp-pool`)

## Listing Cluster Pools

Run the bundled script from the repository root:

```bash
bash "${CLAUDE_SKILL_DIR}/scripts/list-cluster-pools.sh"
```

### Output format

The script outputs a table with columns:

| Column | Description |
|--------|-------------|
| VERSION | OCP minor version (e.g., `4.23`) |
| ARCH | `metadata.labels.architecture`; manifests without the label are reported as `amd64`, the `cluster_claim` default |
| POOL_NAME | Hive ClusterPool resource name |
| SIZE | Desired pool size |
| MAX | Maximum pool size |
| RUNNING | Number of clusters kept running (hibernation bypass) |
| IMAGE_SET | ClusterImageSet reference name |
| FILENAME | Pool YAML filename |

## Generating a New Cluster Pool

Use the bundled generation script:

```bash
bash "${CLAUDE_SKILL_DIR}/scripts/generate-cluster-pool.sh" --version 4.23
```

This generates a standard `amd64` pool in `us-east-2` with `size: 0` (cold: the first claim installs a cluster). `amd64`, `0`, and a `maxSize` of `2` are the defaults.

### With a specific reference pool

```bash
bash "${CLAUDE_SKILL_DIR}/scripts/generate-cluster-pool.sh" --version 4.23 --reference 4.22
```

### For an ARM64 pool

```bash
bash "${CLAUDE_SKILL_DIR}/scripts/generate-cluster-pool.sh" --version 4.23 --architecture arm64
```

`--architecture` accepts `amd64` (default) or `arm64`. ARM64 uses a `-multi-for-` image set and the existing `rhdh-aws-arm64-us-east-2` install-config secret.

### Choosing the pool size

`--size` (default `0`) must be a non-negative integer and `--max-size` a positive integer; `runningCount` is removed. `--max-size` defaults to `2`, raised to `--size` when the requested size is larger, so `--size 6` is valid on its own; an explicit `--max-size` must be at least `--size`.

- `--size 0` — cold (default): no cluster is kept warm, and the first claim installs one on demand.
- `--size 1` — one warm cluster.
- `--size 6` — six clusters with `maxSize: 6`; add `--max-size 25` to match the amd64 4.22 `us-east-2` pool.

For a pool that serves concurrent claims, pass `--max-size` above `--size`: a claim against a full pool leaves no room for Hive to create warm replacements until it is released, which is why the amd64 4.22 `us-east-2` pool runs `size: 6` with `maxSize: 25`.

### Preview without writing (dry-run)

```bash
bash "${CLAUDE_SKILL_DIR}/scripts/generate-cluster-pool.sh" --version 4.23 --dry-run
```

With `--dry-run`, the script outputs the generated YAML to stdout but does not write the file to disk. Use this to review the output before committing to the change.

### What the script does

1. **Selects `imageSetRef`** from pools across `clusters/hosted-mgmt/`, using the highest compatible reference for the target version. For ARM64, it considers only references containing `-multi-for-`.
2. **Sets `version_stream`** from the selected ClusterImageSet's `metadata.annotations.version_stream`, or from a pool using the same `imageSetRef` if the annotation is unavailable. For example, a 4.23 preview image set uses `4-dev-preview`.
3. **Uses an existing RHDH pool as a template.** It selects the latest standard `us-east-2` pool of the requested architecture unless `--reference` specifies a version. If no such ARM64 template exists, it uses the corresponding AMD64 template.
4. **Updates the pool's version, architecture, `imageSetRef`, install-config secret reference, and capacity**, then writes it to `clusters/hosted-mgmt/hive-pools-rhdh/` and prints it to stdout. Capacity comes from `--size` (default `0`) and `--max-size` (default `2`, raised to `--size` when larger).

### Error cases

- No existing pool references a compatible image set for the requested version and architecture, or the selected image set has no resolvable `version_stream`.
- No suitable RHDH template pool exists.
- The standard `us-east-2` file for the requested version and architecture already exists and this is not a `--dry-run`. A pool for the other architecture does not block generation.
- `--size` is not a non-negative integer, `--max-size` is not a positive integer, or an explicit `--max-size` is smaller than `--size`.

## Removing a Cluster Pool

1. Identify the exact pool file by version, architecture, region, and variant.
2. Check `cluster_claim` in the RHDH CI configs for jobs that select this pool: compare `version`, `architecture`, `cloud`, `owner`, `product`, and any selectors under `labels` (such as `region` and `variant`). Use `rhdh-ocp-tests` to update or remove the affected entries before deleting the pool.
3. Delete only the selected `*_clusterpool.yaml` file. Keep any install-config secret used by other pools.

## File Layout

All cluster pool files live in:
```
clusters/hosted-mgmt/hive-pools-rhdh/
├── OWNERS
├── admins_rhdh-cluster-pool_rbac.yaml
├── rhdh-aws-us-east-2.yaml
├── rhdh-aws-us-east-1.yaml
├── rhdh-aws-arm64-us-east-2.yaml
├── rhdh-fips-aws-us-east-2.yaml
└── rhdh-ocp-<major>-<minor>-0-<architecture>-aws-us-east-2_clusterpool.yaml
```

Regional and FIPS pools have their own install-config and pool files in the same directory.

## Key Details

- **Region**: All RHDH pools use `us-east-2`, except the amd64 4.22 `us-east-1` pool
- **Architecture**: `amd64` for most pools; use `--architecture arm64` for ARM64
- **Base domain**: `rhdh-qe.devcluster.openshift.com`
- **Worker nodes**: `m6i.2xlarge` (amd64, configured in `rhdh-aws-us-east-2` install config) and `m6g.2xlarge` (arm64, configured in `rhdh-aws-arm64-us-east-2`); the ARM64 control plane uses `m6g.xlarge`
- **Credentials**: `rhdh-aws-credentials` secret
- **Namespace**: `rhdh-cluster-pool`
