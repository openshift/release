# Assisted Installer QE Prow job (thin launchers + KNI ci/)

Runs the `assisted-test-infra` API tests against the stage assisted service
(`https://api.stage.openshift.com`) on one leased host, as a cron periodic.
There are no ocp-edge/ocp-edge-ci dependencies. assisted-test-infra
provisions its own libvirt VMs through its built-in Terraform controller.

The host-side logic (cleanup sweep, provisioning, test supervision, JUnit
handling, teardown) does not live in these step scripts. It lives in the
KNI repo under `ci/` (`kni-assisted-installer-auto`) and is consumed as a
pinned, verified checkout. The step-registry scripts here are thin
launchers: lease resolution, SSH and credential transfer stay pod-side;
everything else runs on the host from the pinned ci tools.

## Layout

```text
ci-operator/config/openshift/assisted-test-infra/
  openshift-assisted-test-infra-master__qe.yaml   # saas-api-sanity job
ci-operator/step-registry/assisted/qe/
  cleanup/                                     # launcher -> ci/steps/cleanup/cleanup.yaml
  setup/                                       # launcher -> ci/steps/provision/provision.yaml
  regression/                                   # launcher -> ci/steps/regression/regression.py
  gather/                                      # launcher -> ci/lib/junit.py, ci/steps/gather/datahub.py, ci/lib/stop_run.py
  release/                                     # launcher -> ci/steps/release/release.py
hack/test_assisted_qe.py                       # offline launcher-contract checks
```

Flow: `Prow cron -> cleanup -> setup -> assisted-qe-regression -> gather -> release`.

## Pinned ci tools

`cleanup` and `setup` clone the KNI `ci/` directory on the host into
`$HOME/.qe-ci-tools` and **verify the checkout**: `git rev-parse HEAD` must
equal `ASSISTED_QE_CI_REF` (a full SHA), otherwise the step fails before
doing any work. `cleanup` and `setup` run before any host state is touched,
so a ref mismatch or unreachable repo stops the job early.

| Env | Default | Meaning |
| --- | --- | --- |
| `ASSISTED_QE_CI_REPO` | `https://gitlab.cee.redhat.com/dasulin/kni-assisted-installer-auto.git` | Repo carrying the `ci/` host logic |
| `ASSISTED_QE_CI_BRANCH` | `ci-playbooks` | Branch cloned on the host |
| `ASSISTED_QE_CI_REF` | `7e33bf87d4b4c22bb8025327d353041d608069ee` | Full SHA verified after clone |

`regression`, `gather` and `release` reuse the verified checkout via the
`qe_ci_dir` helper in `${SHARED_DIR}/qe-ssh.sh` that setup exports.

Promotion path: once `ci/` lands in the upstream `ocp-edge-qe/kni-assisted-installer-auto`
repo, switch the default `ASSISTED_QE_CI_REPO` to that URL and bump
`ASSISTED_QE_CI_REF` to the upstream SHA in the same change. Keep repo,
branch and ref moving together.

## What the host does (kni `ci/`)

- `ci/steps/cleanup/cleanup.yaml` — brute-force host reset (same sweep as before: non-default
  libvirt networks/VMs, orphan volumes/pools, tfstate, /tmp and /var/tmp
  user- and root-owned entries, both podman caches keeping the sidecar
  images, `$HOME` debris, dnsmasq/iptables handling, daemon restarts).
  Best-effort per item; fails only when the lease cannot be resolved or
  SSH fails. Runs under `sudo` via `ansible-playbook -i localhost, -c local`.
- `ci/steps/provision/provision.yaml` — creates the workspace, derives the user pull secret
  from the OCM offline token, clones `assisted-test-infra` and
  `kni-assisted-installer-auto`, builds the skipper image
  (`make image_build`) and fails the job if the image build fails.
- `ci/steps/regression/regression.py` — runs `make test_parallel` for the `api_tests` marker
  with its own process-group supervision and a host-side deadline
  (`QE_TEST_TIMEOUT`, default `710m`): TERM the tree, then KILL.
- `ci/lib/stop_run.py` — stops the test phase from gather/release; matches by
  process group and by command line, never signals processes outside the
  run workspace.
- `ci/lib/junit.py` — validates raw JUnit and publishes a sanitized, status-only
  copy (no private test names, messages or output). Never reports the run
  greener than the raw suite does.
- `ci/steps/gather/datahub.py` — best-effort upload of a private per-run snapshot to the
  internal Datahub store; writes `datahub-status.txt`; the internal URL is
  never written to public artifacts.
- `ci/steps/release/release.py` — self-stops, archives a private snapshot to
  `$HOME/prow-assisted-qe/artifacts/<run>/`, deletes the workspace and
  always removes credentials.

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
level, secrets in a 700 subdirectory), allocated by setup before provisioning.

SSH host-key verification is disabled in this job; SSH trusts the host selected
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

## Results and Datahub

The raw JUnit stays on the host. The gather post-step stops the test phase
(fail-closed: if the stop cannot be confirmed, nothing is published and the
release post-step keeps the workspace), publishes a sanitized status-only
JUnit to Prow, and then runs a best-effort Datahub upload of a private
per-run snapshot (`logs/`, `results/`, `assisted_test_infra_logs/`) to
`s3://eco-bucket/<JOB_NAME>/<BUILD_NUMBER>/` (internal MinIO endpoint, same
as Jenkins). Public artifacts carry case statuses and `datahub-status.txt`
only; the internal Datahub URL is never published. Detailed logs and the
original JUnit stay internal.

The release post-step archives a private snapshot to
`$HOME/prow-assisted-qe/artifacts/<run>/` on the host. The workspace
(including run-scoped Terraform state) is deleted only after a confirmed
stop and a successful archive; otherwise it is kept for forensics and its
credentials are still removed.

## Schedule

`saas-api-sanity` runs Wednesday 06:00 UTC. `disable_rehearsal` is intentionally
not set so a PR touching this config rehearses the job (or comment `/rehearse`).

## Validation

```bash
python3 hack/test_assisted_qe.py
git diff --check
```

The static checks pin the launcher contract only (shell syntax, step order,
pinned-ci-tools usage, no internal URLs in public output). Host-side
behavior is unit-tested in the KNI repo (`ci/tests/`). The `saas-api-sanity`
rehearsal runs against the PR that carries this change; see the PR checks
for the latest result.
