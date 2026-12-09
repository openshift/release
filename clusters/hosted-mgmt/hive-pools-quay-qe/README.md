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
- Regions follow the quay-qe Boskos quota: AWS us-east-1, GCP us-central1
  (only region with quota), Azure westus2 (alternates centralus,
  northcentralus). Base domains `quayqe.devcluster.openshift.com` (AWS),
  `quayqe.gcp.devcluster.openshift.com` (Cloud DNS) and
  `quayqe.azure.devcluster.openshift.com` (Azure DNS), all verified delegated
  via dig on 2026-12-09. Workers use current-generation families at the proven
  job capacity: m6i.4xlarge / n2-standard-16 / Standard_D8as_v7.
- Sizing rationale and migration plan:
  `.claude/research/quay-presubmit-cluster-claim-migration.md`.
- Before merging the GCP/Azure pools, confirm the remaining `QE-CONFIRM`
  items in the install-config template secrets and pool specs (GCP project ID,
  N2-series vCPU quota in us-central1, Dasv7 quota in westus2).
