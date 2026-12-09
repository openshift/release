# quay-qe

Hive cluster pools for the Quay QE team, backing `cluster_claim` tests in
`ci-operator/config/quay/quay/` (the quay/quay master storage e2e presubmits:
aws-s3, gcp-gcs, azure-blob, aws-odf).

- Pools install clusters into the **quay-qe cloud accounts** using credentials
  synced from the `quay-tests` GSM collection via
  `core-services/ci-secret-bootstrap/gsm-config.yaml`.
- Claims select these pools by labels `owner: quay-qe`, `product: ocp`,
  `cloud`, `version: "4.22"`, `architecture: amd64`.
- Usage is restricted to the quay/quay repository via the `quay-qe` entry in
  `core-services/cluster-pools/_config.yaml`.
- Sizing rationale and migration plan:
  `.claude/research/quay-presubmit-cluster-claim-migration.md`.
- Before merging the GCP/Azure pools, confirm the `QE-CONFIRM` items in the
  install-config template secrets and pool specs (project ID, base-domain
  hosted zones, regions, quota).
