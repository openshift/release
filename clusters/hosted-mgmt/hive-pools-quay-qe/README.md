# quay-qe

Hive cluster pools for the Quay QE team, backing `cluster_claim` tests in
`ci-operator/config/quay/quay/` (the quay/quay master storage e2e presubmits:
aws-s3, gcp-gcs, azure-blob, aws-odf).

Two versions per cloud: **OCP 5.0** pools (`version: "5.0"`, 5.0.3 multi
payload, `5-stable` stream — the master presubmits claim these) and **OCP
4.22** pools (`version: "4.22"`, 4.22.24 multi payload, `4-stable` stream —
reserved for the periodic/release-branch migration, a later phase; the
periodics stay on IPI cluster profiles for now). Both versions share the same
per-cloud install-config secrets and credentials. Patch releases float inside
each pool's `version_lower..version_upper` bounds as DPTP bumps the
ClusterImageSets; jobs pin only the minor (`cluster_claim.version`).

- Pools install clusters into the **quay-qe cloud accounts** using credentials
  synced from the `quay-tests` GSM collection via
  `core-services/ci-secret-bootstrap/gsm-config.yaml`.
- Claims select these pools by labels `owner: quay-qe`, `product: ocp`,
  `cloud`, `architecture: amd64` and `version` — `"5.0"` for the master
  presubmits, `"4.22"` for the future periodic/release-branch migration.
- Usage is restricted to the quay/quay repository via the `quay-qe` entry in
  `core-services/cluster-pools/_config.yaml`.
- Regions follow the quay-qe Boskos quota: AWS us-east-1, GCP us-central1
  (only region with quota), Azure westus2 (alternates centralus,
  northcentralus). Base domains `quayqe.devcluster.openshift.com` (AWS),
  `quayqe.gcp.devcluster.openshift.com` (Cloud DNS) and
  `quayqe.azure.devcluster.openshift.com` (Azure DNS), all verified delegated
  via dig on 2026-12-09. Workers use current-generation families at the proven
  job capacity: m6i.4xlarge / n2-standard-16 / Standard_D8as_v7.
- Sizing rationale: workers use current-generation machine families at the
  capacity the storage presubmits provision with today (details in the
  comments of the per-cloud install-config template secrets). The job-config
  switch to cluster claims is a separate follow-up PR.
- Before merging the GCP/Azure pools, confirm the remaining `QE-CONFIRM`
  items in the install-config template secrets and pool specs (GCP project ID,
  N2-series vCPU quota in us-central1, Dasv7 quota in westus2).
