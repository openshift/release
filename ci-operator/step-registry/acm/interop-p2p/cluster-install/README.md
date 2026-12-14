# acm-interop-p2p-cluster-install

Provisions an **ACM managed spoke** on the hub via Hive `ClusterDeployment`.

Assumes an ACM hub is already reachable (`KUBECONFIG` from CI Operator).

## Order of operations

1. Derive spoke name from `ACM_SPOKE_CLUSTER_NAME_PREFIX` + hub name hash; write `${SHARED_DIR}/managed-cluster-name`.
2. Create namespace, `ManagedClusterSet`, and `ManagedClusterSetBinding`.
3. Create hub secrets (AWS creds from `${CLUSTER_PROFILE_DIR}`, pull-secret, SSH keys) with idempotent `oc apply`.
4. Build install-config and install-config secret; resolve `ClusterImageSet` for `ACM_SPOKE_CLUSTER_INITIAL_VERSION`.
5. Create `ClusterDeployment`, `ManagedCluster`, and `KlusterletAddonConfig`.
6. Wait for `ClusterDeployment` condition **Provisioned=True** (`ACM_SPOKE_INSTALL_TIMEOUT_MINUTES`).
7. Write `${SHARED_DIR}/managed-cluster-kubeconfig` and `${SHARED_DIR}/managed.cluster.metadata.json`.
8. Wait until every spoke Node is **Ready=True** and Ready count matches `ACM_SPOKE_CP_REPLICAS` + `ACM_SPOKE_WORKER_REPLICAS` (`ACM_SPOKE_NODES_READY_TIMEOUT_MINUTES`). Install reports success only after this gate.
9. Wait for ManagedCluster **Available=True** on the hub.

## Nightly image policy

When the job sets `OPENSHIFT_INSTALL_EXPERIMENTAL_DISABLE_IMAGE_POLICY=true`
(same env as hub IPI), this step:

1. Builds a spoke `ClusterImageSet` from the hub `ClusterVersion` release image.
2. Injects that env into `ClusterDeployment.spec.provisioning.installerEnv` so
   Hive/`openshift-install` can pull unsigned `ocp-v*.0-art-dev` images during
   bootstrap (without this, masters hit signature rejection / BootstrapFailed).
3. After provision, marks spoke `openshift` ClusterImagePolicy unmanaged.

**Fix:** ClusterDeployment must use Hive's `provisioning.sshPrivateKeySecretRef`
(not the invalid `sshPrivateKeyRef`, which Hive's schema silently drops). The
secret data key remains `ssh-privatekey`.

## Region

AWS region is **not** a step env var. The job must lease `MANAGED_CLUSTER_LEASED_RESOURCE`; the script exports it as `ACM_SPOKE_CLUSTER_REGION`.

## Environment variables

| Variable | Default | Description |
|---|---|---|
| `ACM_SPOKE_ARCH_TYPE` | `amd64` | Control plane and worker architecture |
| `BASE_DOMAIN` | `cspilp.interop.ccitredhat.com` | Cluster base domain |
| `ACM_SPOKE_WORKER_REPLICAS` | `3` | Worker replicas |
| `ACM_SPOKE_CP_REPLICAS` | `3` | Control plane replicas |
| `ACM_SPOKE_CLUSTER_NAME_PREFIX` | `acm-spoke` | Spoke name prefix |
| `ACM_SPOKE_WORKER_TYPE` | `c5n.metal` | Worker instance type |
| `ACM_SPOKE_CP_TYPE` | `m6a.2xlarge` | Control plane instance type |
| `ACM_SPOKE_NETWORK_TYPE` | `OVNKubernetes` | Cluster network type |
| `ACM_SPOKE_INSTALL_TIMEOUT_MINUTES` | `450` | Flat Provisioned wait per cluster. Default sized for 3 attempts × 150 min. Not derived from `ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT`; adjust both together. |
| `ACM_SPOKE_INSTALL_ATTEMPTS_LIMIT` | `3` | Maximum Hive install attempts (3 = one initial attempt and two retries) |
| `ACM_SPOKE_NODES_READY_TIMEOUT_MINUTES` | `60` | Post-provision wait for all spoke nodes Ready (CP+worker count). Required for install success. |
| `ACM_SPOKE_CLUSTER_INITIAL_VERSION` | `""` | Target OCP X.Y (job must set) |
| `ACM_MANAGED_CLUSTER_AVAILABLE_TIMEOUT_MINUTES` | `30` | Wait for ManagedCluster Available=True after nodes Ready |

## Timeouts

The 11h install ceiling and the 4h uninstall ceiling are diagnostic backstops. They are not added to the other step ceilings or to the 15h job deadline. The job deadline follows the internal waits (one 450m provisioning budget, then uninstall's 10m detach plus two 90m deprovision waits). A step that rides its full ceiling can still exhaust the job deadline.

## Failure diagnostics

On non-zero exit, writes `${ARTIFACT_DIR}/spoke-<cluster-name>-install-failure.txt` with ClusterDeployment state, events, and Hive controller log excerpts.
