# Assisted Installer QE Prow POC (trimmed regression)

Trimmed variant of the shared Assisted Installer QE Prow POC. It keeps only
what is needed to run the `assisted-test-infra` API tests against the stage
assisted service (`https://api.stage.openshift.com`) on one leased host. There
are no ocp-edge/ocp-edge-ci dependencies: no ocp-edge clone, no
Ansible/Terraform presetup, no ocp-edge provisioning before the test.
assisted-test-infra provisions its own libvirt VMs through its built-in
Terraform controller.

## Layout

```text
ci-operator/config/openshift/assisted-test-infra/
  openshift-assisted-test-infra-master__qe.yaml   # saas-api-sanity job
ci-operator/step-registry/assisted/qe/
  cleanup/                                     # stale VMs/networks, tfstate, leaked workspaces
  setup/                                       # SSH, workspace, secrets, helpers
  regression/                                   # API regression workflow + ref + commands
  gather/                                      # sanitized JUnit first, then Datahub S3 upload
  release/                                     # stop processes, archive private snapshot, remove credentials
hack/test_assisted_qe.py                       # offline tests of the step contracts
```

Flow: `Prow cron -> cleanup -> setup -> assisted-qe-regression -> gather -> release`.

The regression step clones `openshift/assisted-test-infra` and
`ocp-edge-qe/kni-assisted-installer-auto` (master by default, overridable in the
step ref), builds the skipper image with `make image_build`, derives the user
pull secret from the OCM offline token (the same
`accounts_mgmt/v1/access_token` exchange the Jenkins pipeline uses) and runs
`make test_parallel` against `api_tests` with the pytest marker passed as
`ASSISTED_TEST_INFRA_MARKER`. The step is marker-agnostic; the
`saas-api-sanity` job binds `sanity` the same way Jenkins binds
`ASSISTED_TEST_INFRA_MARKER` to its API jobs. `make image_build` and
`make test_parallel` run as root (`sudo -n`), mirroring the Jenkins
`become: true` invocation: libvirt's iptables writes for the test networks
only work with the host's system podman socket and full privileges. The
workspace is chowned back to the unprivileged user between phases. A second job with a different
marker (e.g. `regression0`) only needs new `steps.env` values in
`openshift-assisted-test-infra-master__qe.yaml`.

## Cleanup

The `assisted-qe-cleanup` pre-step runs before setup and resets the leased
host to a usable state, mirroring the Jenkins `Infra/cleanup-all-terraform`
brute-force sweep (`clean_all_virsh_resources.sh`). This host is dedicated to
the assisted QE flow, so the sweep is intentionally a full reset rather than
a scoped one. It is self-contained (it resolves the lease and SSHes to the
host on its own, before setup installs the shared helper), serialized with an
flock, and best-effort: individual sweep failures are logged as warnings and
never fail the job; it fails only when the lease cannot be resolved or SSH
fails.

What it removes:

- every non-default, non-baremetal libvirt network (`net-destroy` +
  `net-undefine` + bridge link delete) and every VM attached to them or to
  no network, including running ones: `virsh destroy` +
  `undefine --remove-all-storage` (nvram fallback first). FORWARD rules
  matching the network subnets are deleted, and the subnets are removed from
  `/etc/NetworkManager/dnsmasq.d/openshift.conf`.
- orphan VMs whose network is gone (except `baremetal`).
- orphan volumes and empty storage pools (the `default` pool and its volumes
  are kept unless they are orphan `*-iso-<uuid>.img` files with no matching
  domain).
- Terraform state (`~/.tf_data/*.tfstate*`,
  `/var/tmp/terraform-assisted.tfstate*`).
- top-level `/tmp` and `/var/tmp` entries owned by the user or by root
  (excluding `systemd-private-*`, X11 sockets, `factory_clusters_net_owner`
  and the cleanup lock). This covers the root-owned blockers (pytest/src/iptables
  locks, network-pool json, pytest-of-root) that hard-failed test startup.
- user and root podman caches (`system prune -f -a --volumes`), keeping the
  same sidecar images and containers Jenkins always preserved
  (tinyproxy/sushy/httpd/minio/nexus/haproxy).
- `$HOME` debris, mirroring `cleanup-agent.sh`: `${USER}-registry`,
  `clusterconfigs*`, `acm*`, `assisted*`, `clusterimageset`, `nfs-pv-shares`.
- REJECT rules from the `LIBVIRT_FWI`/`LIBVIRT_FWO` chains (the same
  `flock /tmp/iptables.lock` Jenkins uses before every run; test networks
  depend on the FORWARD policy).
- `/etc/libvirt/qemu.conf` `stdio_handler="logd"` is set idempotently, so
  QEMU console output goes to virtlogd instead of an unmonitored console.
- dnsmasq instances serving dead networks, then restarts the libvirt modular
  daemons (and `libvirtd` when active), NetworkManager, and stops/disables
  the haproxy service.

Kept on purpose (deviations from a literal port of the Jenkins script):

- the `default` libvirt network, the `baremetal` network, and the `default`
  storage pool are never removed.
- stale per-run workspaces under `/var/tmp/assisted-qe/run.*` are removed along
  with the rest of the user- and root-owned `/tmp`/`/var/tmp` entries; the
  fresh per-run workspace is allocated by setup after cleanup finishes.
  `$HOME/prow-assisted-qe/artifacts/` archives are kept for forensics.
- the 24h-age rule from the old scoped sweep is gone; everything above runs
  unconditionally except where noted.
- `sysctl accept_ra`, `loginctl enable-linger` and the
  `factory_clusters_net_owner` multi-tenant gate are not ported; they do not
  apply to this single-tenant flow.
- running VMs on non-default networks are destroyed, not skipped. If a run is
  actively using the host while cleanup starts, that run loses its VMs; the
  Boskos lease is what serializes runs with each other.

## Job parameters

Passed per job via `steps.env` in the ci-operator config variant (defaults live
on the step ref):

| Param | Default (ref) | Used for |
| --- | --- | --- |
| `ASSISTED_TEST_INFRA_MARKER` | `sanity` | `pytest -m` marker selecting the test group |
| `ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL` | `3` | `pytest -n` worker count |
| `ASSISTED_API_ENDPOINT` | `https://api.stage.openshift.com` | Assisted service endpoint (`OCM_BASE_URL`) |
| `ASSISTED_TEST_INFRA_BRANCH` | `master` | Branch of assisted-test-infra cloned on the host |
| `KNI_ASSISTED_INSTALLER_AUTO_BRANCH` | `master` | Branch of kni-assisted-installer-auto cloned on the host |
| `BASE_DOMAIN` | `qe.lab.redhat.com` | Lab DNS base domain for the test cluster |
| `MASTER_DISK_SIZE` / `WORKER_DISK_SIZE` | `120` / `120` | Disk size in GB (converted to bytes for assisted-test-infra) |
| `MASTER_MEMORY` / `WORKER_MEMORY` | `32768` / `16384` | Memory in MB |
| `MASTER_VCPUS` / `WORKER_VCPUS` | `16` / `8` | vCPUs |
| `QE_OCP_VERSION` | `5.0` (setup ref) | OpenShift major.minor used by the tests (`OPENSHIFT_VERSION`) |
| `QE_PREPARE_TIMEOUT` / `QE_TEST_TIMEOUT` | `95m` / `710m` | Host-side deadlines for the prepare and pytest phases |

## Hosts and Boskos

`assisted-qe-host` is the Boskos resource type; its pool currently contains a
single alias, `seal53` (`sealusa53.kni.eng.rdu2.dc.redhat.com`). Prow passes only
the alias to the steps, so the alias-to-hostname mapping lives in Vault:
`edge-group/assisted-installer-ci-qe/<alias>` mounted at
`/var/run/assisted-qe-host-mappings/<alias>/<alias>` (the `seal53` field today).
Cleanup and setup resolve that path generically from the lease and fail fast
(before any SSH or credential transfer) when the lease name is unsafe or the
mapping is missing or malformed. Adding a host means a Boskos pool entry (see
`generate-boskos.py`), one Vault field, and one matching credential mount in the
cleanup and setup refs; no script changes.

The per-run workspace is `/var/tmp/assisted-qe/run.<id>/` (mode 755 at every
level, secrets in a 700 subdirectory). It used to live in the SSH user's home
directory, but that home is mode 700, which blocked QEMU (uid 107) from
traversing to the libvirt storage pool; the path mirrors what the Jenkins flow
used.

SSH host-key verification is disabled in this POC; SSH trusts the host selected
by the Boskos lease without checking its host key.

## Vault entries (added out-of-band to `edge-group/assisted-installer-ci-qe`)

| Field | Mount | Purpose |
| --- | --- | --- |
| `ssh_private_key` | `/var/run/assisted-qe` | SSH to the leased host (existing) |
| `seal53` | `/var/run/assisted-qe-host-mappings/seal53` | Hostname for the sealusa53 alias (existing) |
| `ocm_offline_token` | `/var/run/assisted-qe-vault/ocm-offline-token` | OCM offline token for `assisted-installer-qe-ci2`; also used to derive the user pull secret |
| `second_ocm_offline_token` | `/var/run/assisted-qe-vault/second-ocm-offline-token` | OCM offline token for the second user; required by the multitenancy auth test |
| `datahub_s3_access_key` | `/var/run/assisted-qe-vault/datahub-s3-access-key` | Datahub S3 (MinIO) access key |
| `datahub_s3_secret_key` | `/var/run/assisted-qe-vault/datahub-s3-secret-key` | Datahub S3 (MinIO) secret key |

The two OCM offline tokens and the two Datahub keys are new Vault entries; the
first two rows are the existing setup. No other infrastructure is added.

## Results and Datahub

The test JUnit is copied to `$WORKSPACE/results/`; the shared `results.py`
fails the test step on a failure marker, failed cases, malformed XML or
all-skipped/empty reports. The gather post-step first publishes a sanitized
JUnit (status-only, no private data) to Prow artifacts; if sanitization fails,
Prow gets a generic status file and none of the raw reports. It then builds a
private per-run snapshot (`logs/`, `results/`, `assisted_test_infra_logs/`)
under the run workspace, syncs it to `s3://eco-bucket/<JOB_NAME>/<BUILD_NUMBER>/`
(MinIO endpoint, same as the current Jenkins flow) using a 0600 config file,
and writes a generic `datahub-status.txt` in the public artifacts. The
upload is best effort: failures are recorded in `datahub-status.txt` and do not
block the release post-step. On success, the artifacts carry `datahub.html`
linking to the uploaded `index.html` (the internal endpoint). Detailed logs
and original JUnit stay internal; public artifacts carry case statuses only.

The release post-step refreshes the same snapshot and archives it to
`$HOME/prow-assisted-qe/artifacts/<run>/` on the host. The workspace (including
run-scoped Terraform state) is deleted only after a confirmed stop and a
successful archive; otherwise it is kept for forensics and its credentials are
still removed.

## Schedule

`saas-api-sanity` runs Wednesday 06:00 UTC. `disable_rehearsal` is intentionally
not set so a PR touching this config rehearses the job (or comment `/rehearse`).

## Validation

```bash
python3 hack/test_assisted_qe.py
git diff --check
```

These checks validate configuration, parameter transfer, remote timeouts,
cancellation, credential removal and JUnit handling without contacting the lab.
The `saas-api-sanity` rehearsal runs against the PR that carries this change;
see the PR checks for the latest result.
