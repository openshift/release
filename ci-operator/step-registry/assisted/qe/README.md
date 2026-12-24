# Assisted Installer QE Prow POC

This is a standalone, unmerged proof of concept. All new orchestration lives in
this repository as native ci-operator workflows, steps and job configuration.
The job is disabled through the `assisted-qe` queue's **capacity 0**.

## Layout

```text
ci-operator/config/openshift/assisted-test-infra/
  openshift-assisted-test-infra-master__qe.yaml   # schedules and scenario parameters
ci-operator/step-registry/assisted/qe/
  assisted-qe-workflow.yaml                     # common host lifecycle
  setup/                                       # SSH, workspace, secrets, helpers
  gather/                                      # sanitized Prow JUnit + internal Datahub upload/link
  release/                                     # stop processes, archive, remove credentials
  ssh-smoke/                                   # short host-connection check for rehearsal
  saas/api/
    assisted-qe-saas-api-workflow.yaml           # compose common and API steps
    prepare/                                   # checkout, parameters, dependencies
    provision/                                 # Terraform and host preparation
    test/                                      # Ansible API entry point and result check
```

The generic workflow supplies host access and post steps. The API workflow
demonstrates how a pipeline composes those shared steps:

```text
Prow cron + steps.env
          ↓
setup → API prepare → API provision → API test → gather → release
  │         │               │            │
  └── temporary Prow pods use SSH to execute on the leased host ──┘
```

The Prow pod is the controller. Commands sent through `qe_remote` run on the
leased host. Repository checkouts, Ansible, Terraform and test containers are
there; the host does not become a Prow worker node.

## A profile is a test configuration

The [checked-in configuration](../../../config/openshift/assisted-test-infra/openshift-assisted-test-infra-master__qe.yaml)
selects the regression0 marker through the API workflow. There is no separate
profile parser or custom job runner. For example:

```yaml
- as: saas-api-regression0
  cron: "0 6 * * 3"
  capabilities: [intranet]
  disable_rehearsal: true
  job_queue_name: assisted-qe
  max_concurrency: 1
  timeout: 18h
  steps:
    workflow: assisted-qe-saas-api
    leases:
    - resource_type: assisted-qe-host
      env: ASSISTED_QE_HOST
    env:
      QE_OCP_VERSION: "5.0"
      PROFILE_NAME: saas-api-regression0
      ASSISTED_TEST_INFRA_MARKER: regression0
      ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL: "3"
      MASTER_DISK_SIZE: "120"
      WORKER_DISK_SIZE: "120"
```

Common API inputs and defaults are declared in
[the prepare step](saas/api/prepare/assisted-qe-saas-api-prepare-ref.yaml).
The step explicitly exports those parameters to a private `job.env` on the
host. Fixed API-specific settings are in its `api.env` heredoc. Other steps
source these files, so Ansible's environment lookups receive the same values.
To add a configurable input, declare it in the ref and add it to `qe_export`.

`cron` is the scheduler. The Wednesday time is a proposed POC schedule.
`releases.latest` selects the OCP payload; `QE_OCP_VERSION` must match it.
Retry policy, production schedules and notifications are outside this POC.

The separate `saas-api-ssh-smoke` periodic is a short-lived rehearsal handle:
it leases the same host, runs setup, checks SSH and noninteractive sudo, and
releases the workspace. Its annual cron exists only so Prow can generate a
rehearsable periodic; remove this temporary job after the rehearsal and before
merging the POC.

The `saas-api-sanity` periodic is a temporary full-workflow rehearsal. It uses
the API workflow with the `sanity` pytest marker and explicit master/worker
vCPU values; remove it after the rehearsal if the recurring sanity schedule is
not wanted. It does not replace the regression0 periodic.

## Repository checkouts and commands

The API prepare step clones `OCP_EDGE_REPO` into the private host workspace and
checks out the full commit in `OCP_EDGE_REF`. This existing repository supplies
the Ansible playbooks, extravars, templates and Terraform files. Its test
automation clones `assisted-test-infra` and `kni-assisted-installer-auto` using
the branches selected by the Prow parameters. These are workload dependencies;
all POC orchestration and parameters are reviewable in this PR.

The API example targets KVM with a stage endpoint, three masters, two workers
and 120-GiB disks. It requires a clean, exclusively assigned host. It does not
run a general lab-reset script. Provisioning handles its API VMs, prior Terraform
state and the network preparation playbooks. VMs are retained for investigation
after the test; the release step removes only the temporary run workspace.

Results must contain executed, passing JUnit cases. A failure marker, failed
tests, malformed XML or missing/empty/all-skipped results fail the API step.
The gather post-step publishes only numbered case statuses and a Datahub link to
Prow artifacts. It sends the original JUnit, phase logs and files already under
`$HOME/test_artifacts` to the existing internal Datahub uploader in the pinned
`ocp-edge` checkout. The link is
`https://minio-s3-ecosystem-qe-ai--pipeline.apps.gpc.ocp-hub.prod.psi.redhat.com/eco-bucket/<JOB_NAME>/<BUILD_ID>/index.html`;
`datahub.html` in the Prow gather-step artifacts provides a clickable link to
the run-specific URL. Upload
failures are best-effort: Prow records a generic status file, and the release
post-step still archives logs/results on the leased host and removes temporary
credentials. Datahub's uploader reads its encrypted credentials from the
existing `ocp-edge` vault file using the OCM vault password already placed on
the host for the API run. Report Portal and Polarion publication remain outside
this POC.

## Reuse for UI or ACM

Add normal step-registry refs for the required provisioning and test commands,
then compose them with the shared setup/gather/release refs. An ordered `pre`
list can express hub installation followed by spoke installation. A `post`
list can collect scenario-specific diagnostics and tear down resources before
the common gather/release steps. The UI and ACM pipelines are not implemented
by this POC.

A new step uses the same remote execution helper:

```bash
#!/bin/bash
set -euo pipefail
source "${SHARED_DIR}/qe-ssh.sh"
qe_export MY_PARAMETER
qe_remote my-step 30m <<'REMOTE'
# Commands here run on the leased host, with WORKSPACE and exported parameters.
# Clone the workload repository, then execute its actual command.
# Write JUnit to "$WORKSPACE/results" and check it after the tests:
"$QE_PYTHON" "$WORKSPACE/results.py" check "$WORKSPACE"
REMOTE
```

Declare `MY_PARAMETER`, the image, credentials and a suitable step timeout in
that step's ref YAML. This is an extension example, not a completed workload.
Host-side deadlines must fit inside their step and whole-job deadlines.

## Hosts, credentials and a supervised run

`assisted-qe-host` is the Boskos resource type (the pool). Boskos reserves
one of these four unique lease IDs for each run:

| Boskos lease ID | Secret field containing its hostname |
| --- | --- |
| `seal50` | `seal50` |
| `seal51` | `seal51` |
| `seal52` | `seal52` |
| `seal53` | `seal53` |

The setup step uses the leased ID to select the matching field from the Prow
secret collection. Each field gets a unique mount directory at
`/var/run/assisted-qe-host-mappings/<alias>/<alias>`. The actual hostnames stay
in Secret Manager, not in the repository. The four fields `seal50` through
`seal53` must be provisioned before a live run.
SSH host-key verification is disabled in this POC; SSH trusts the host selected
by the Boskos lease without checking its host key.
Boskos leases do not coordinate with other schedulers. All hosts in the pool
must remain exclusively handed over from Jenkins. Other physical pools must
use distinct resources; UI or ACM should not be assigned these machines by
assumption. This POC does not register hosts in OFCIR.

For this POC, the existing `edge-group` / `assisted-installer-ci-qe` field
`ssh_private_key` is mounted as `/var/run/assisted-qe/ssh-privatekey` in each
step that uses SSH. The matching `ssh_public_key` is not mounted in the Prow
pod; its authorization for the target account on each configured host is
unverified.

The API regression requires these workload credentials:

| Secret Manager field | File on the leased host | Purpose |
| --- | --- |
| `ocm_vault_password` | `ocm-vault-password` | API automation vault credential |
| `route53_vault_password` | `route53-vault-password` | DNS automation vault credential |

The API prepare step mounts each field at a separate path, then copies it with
private permissions into the run's `secrets` directory on the leased host.
The release post step archives only logs and results, then removes that
directory and the temporary workspace. The shared group is not an isolation
boundary between scenarios; use separate credential groups when workloads
require different permissions.

Hosts require corporate network/CA access, Git, Python, noninteractive sudo and
the relevant KVM/test prerequisites. The API environment uses the RHEL-specific
Python/Ansible setup in the prepare script. A prior live sanity rehearsal
exercised setup, provisioning, test, gather and release; the test assertion
failed. The Datahub upload and link added here still need a Prow rehearsal.

The next check is the short SSH smoke rehearsal. The separate Boskos
prerequisite change registers four opaque aliases under `assisted-qe-host`; it
must merge and be deployed before this job can acquire a lease. Each leased
alias resolves through its matching secret field as shown above. The
`assisted-qe` queue capacity should be 4 to match the four leases. Start
the smoke rehearsal with one active job, then exercise the pool up to its
four-host limit. The full
regression additionally needs the two workload credentials above and a clean
host. Exercise cancellation and result collection as well as the test itself.
If a host becomes unreachable, quarantine it and inspect remaining
processes/resources before reuse; lease expiration is not host cleanup.

## Offline validation

```bash
python3 hack/test_assisted_qe.py
make update
make checkconfig
make check-boskos
```

These checks validate configuration, parameter transfer, remote timeouts,
cancellation, credential removal and JUnit handling without contacting the lab.
