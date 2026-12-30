# Assisted Installer QE

The API sanity periodic and stage UI SNO rehearsal share the five-step
`assisted-qe-regression` workflow. Both reuse the rootful runtime prepared with
`assisted-test-infra` `make setup`. Test-infra runs `make test` serially for API
and manages the VM, network, discovery media, and teardown for UI. KNI runs
Cypress and handles post-job reporting. These registry refs resolve the lease,
ship input files over verified SSH, and call the host entry points.

Set workload parameters in the periodic job's `steps.env`. Use the uppercase
form of the Jenkins profile parameter, such as `ASSISTED_TEST_INFRA_MARKER`
or `ASSISTED_MINIMAL_ISO`. CI Operator fills omitted values from
`assisted-qe-setup-ref.yaml`. The setup step saves the resolved parameters on
the host. The API runner maps them to test-infra variables, such as
`DEPLOY_MASTER_COUNT` to `NUM_MASTERS` and `ASSISTED_TEST_INFRA_MARKER` to
`TEST_MARKER`. The UI runner maps them to Cypress and test-infra provisioning
settings. The UI POC uses a single control-plane VM and zero workers.

The cleanup ref fetches the sole `ASSISTED_QE_CI_REF` into a per-run checkout
and verifies its HEAD. Later steps validate the same commit before their first
host operation. Change the full SHA in the cleanup ref after the KNI commit is
reachable in GitLab.

Before each job, the cleanup step checks for previous run workspaces on the
leased host and reruns the same release logic used in post. Recovery uses the
saved Terraform state and the stage OCM token to clean up the old run. Failed
recovery keeps the workspace so the next attempt can retry it.

The current lease uses its host mapping and the existing `ssh_private_key`
from the Assisted Installer QE collection. The helper uses nonpersistent
host-key checking, matching the SSH pattern used by existing Prow workflows.
The UI
also needs `ocm_username`, `ocm_password`, and the OCM offline
token for the stage browser account. The pinned test-infra revision provisions
the VM and network and provides DNS to the Cypress container.

Run `python3 hack/test_assisted_qe.py`, `make update`, and `make checkconfig`
before requesting rehearsal. Keep Jenkins enabled and the Prow jobs in draft
through the parity and cancellation gates.
