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
  openshift-assisted-test-infra-master__qe.yaml   # saas-api-regression0 job
ci-operator/step-registry/assisted/qe/
  assisted-qe-workflow.yaml                     # shared host lifecycle (unused)
  assisted-qe-regression-workflow.yaml          # API regression workflow this job runs
  setup/                                       # SSH, workspace, secrets, helpers
  regression/                                   # clone repos, build image, run API tests
  gather/                                      # sanitized JUnit + Datahub S3 upload
  release/                                     # stop processes, archive, remove credentials
hack/test_assisted_qe.py                       # offline tests of the step contracts
```

Flow: `Prow cron -> setup -> assisted-qe-regression -> gather -> release`.

The regression step clones `openshift/assisted-test-infra` and
`ocp-edge-qe/kni-assisted-installer-auto` (master by default, overridable in the
step ref), builds the skipper image with `make image_build`, derives the user
pull secret from the OCM offline token (the same
`accounts_mgmt/v1/access_token` exchange the Jenkins pipeline uses) and runs
`make test_parallel` against `api_tests` with the pytest marker passed as
`ASSISTED_TEST_INFRA_MARKER`. The step is marker-agnostic; the
`saas-api-regression0` job binds `regression0` the same way Jenkins binds
`ASSISTED_TEST_INFRA_MARKER` to its API jobs. A second job with a different
marker (e.g. `sanity`) only needs new `steps.env` values in
`openshift-assisted-test-infra-master__qe.yaml`.

## Job parameters

Passed per job via `steps.env` in the ci-operator config variant (defaults live
on the step ref):

| Param | Default (ref) | Used for |
| --- | --- | --- |
| `ASSISTED_TEST_INFRA_MARKER` | `regression0` | `pytest -m` marker selecting the test group |
| `ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL` | `3` | `pytest -n` worker count |
| `ASSISTED_API_ENDPOINT` | `https://api.stage.openshift.com` | Assisted service endpoint (`OCM_BASE_URL`) |
| `ASSISTED_TEST_INFRA_BRANCH` | `master` | Branch of assisted-test-infra cloned on the host |
| `KNI_ASSISTED_INSTALLER_AUTO_BRANCH` | `master` | Branch of kni-assisted-installer-auto cloned on the host |
| `BASE_DOMAIN` | `qe.lab.redhat.com` | Lab DNS base domain for the test cluster |
| `MASTER_DISK_SIZE` / `WORKER_DISK_SIZE` | `120` / `120` | Disk size in GB (converted to bytes for assisted-test-infra) |
| `MASTER_MEMORY` / `WORKER_MEMORY` | `32768` / `16384` | Memory in MB |
| `MASTER_VCPUS` / `WORKER_VCPUS` | `16` / `8` | vCPUs |
| `PROFILE_NAME` | `saas-api-regression0` | Jenkins-profile-style job identifier, carried into the host environment |
| `QE_OCP_VERSION` | `5.0` (setup ref) | OpenShift version used by the tests (`releases.latest`) |
| `QE_PREPARE_TIMEOUT` / `QE_TEST_TIMEOUT` | `95m` / `710m` | Host-side deadlines for the prepare and pytest phases |

## Hosts and Boskos

`assisted-qe-host` is the Boskos resource type (pool of `seal50`-`seal53`).
This workflow is restricted to the `seal53` alias (`sealusa53.kni.eng.rdu2.dc.redhat.com`):
the setup step fails fast on any other lease. The `seal53` secret field in
`edge-group/assisted-installer-ci-qe` holds the hostname. Boskos leases all
four aliases randomly, so about three runs in four lease the wrong host and
stop at setup; re-trigger until `seal53` is leased. Removing the extra pool
entries (or giving sealusa53 its own Boskos name) is out of scope for this POC.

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
all-skipped/empty reports. The gather post-step publishes a sanitized JUnit
(status-only, no private data) to Prow artifacts, copies logs and results
into `$HOME/test_artifacts` on the host and syncs them to
`s3://eco-bucket/<JOB_NAME>/<BUILD_NUMBER>/` (MinIO endpoint, same as the
current Jenkins flow). `datahub.html` in the Prow artifacts links to the
uploaded `index.html`. The upload is best effort: failures are recorded in
`datahub-status.txt` and do not block the release post-step. Detailed logs and
original JUnit stay internal; public artifacts carry case statuses only.

## Schedule

`saas-api-regression0` runs Wednesday 06:00 UTC and is `disable_rehearsal: true`
until proven by a manual trigger of the `assisted-qe-regression` workflow.

## Validation

```bash
python3 hack/test_assisted_qe.py
git diff --check
```

These checks validate configuration, parameter transfer, remote timeouts,
cancellation, credential removal and JUnit handling without contacting the lab.
No live lab run has been performed yet; the rehearsal is the Prow trigger of
the `saas-api-regression0` periodic (disabled for rehearsals,
`disable_rehearsal: true`).
