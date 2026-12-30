# Assisted Installer QE

The API sanity periodic and stage UI SNO rehearsal share the five-step
`assisted-qe-regression` workflow. The UI configuration overrides the test ref
to mount its stage credentials. The VM, Cypress, API, and release logic lives
in KNI. These registry refs resolve the lease, ship input files over verified
SSH, and call the host entry points.

The cleanup ref fetches the sole `ASSISTED_QE_CI_REF` into a per-run checkout
and verifies its HEAD. Later steps validate the same commit before their first
host operation. Change the full SHA in the cleanup ref after the KNI commit is
reachable in GitLab.

The current lease needs a host mapping and an SSH public host key or host CA in
the `ssh_known_hosts` field of the Assisted Installer QE collection. The UI
also needs `stage_sso_username`, `stage_sso_password`, `ui_lab_config`, and the OCM offline token
for the stage browser account. The lab field carries the libvirt network,
reserved MAC and IP, base domain, and HTTPS discovery image hostname. It can
supply a fixed, dedicated cluster name if exact DNS entries are used.

Run `python3 hack/test_assisted_qe.py`, `make update`, and `make checkconfig`
before requesting rehearsal. Keep Jenkins enabled and the Prow jobs in draft
through the parity and cancellation gates.
