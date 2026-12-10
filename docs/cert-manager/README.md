# cert-manager AWS Route53 issuer — STS-preferred credential chain (no ARN in repo)

The `cert-issuer-aws` ACME `ClusterIssuer` (Route53 DNS01 solver) authenticates to AWS
through an **ambient** credentials file mounted by the operator. On clusters with a
public OIDC issuer it uses an STS **two-profile web-identity chain** (home role ->
target role); on clusters without OIDC it uses the existing **static IAM keys**. Both
can live in the same `[default]` profile — the AWS SDK prefers the STS chain because
`source_profile` outranks inline static keys — and **no role ARN is committed to this
(public) repo**. The Route53 hosted zone lives in the **target** account.

## The STS chain (two hops: home role -> target role)

```
cert-manager pod (SA cert-manager, ns cert-manager)
  |  projected SA token (audience "openshift") at /var/run/secrets/openshift/serviceaccount/token
  v  [home] profile: AssumeRoleWithWebIdentity
home role (in the cluster's own / home account)
  v  [default] profile: source_profile=home -> sts:AssumeRole (cross-account)
target role (in the Route53 / target account; Route53 attached)
  v
route53:ChangeResourceRecordSets ... on zone Z1T10JYHIP2LL9
```

Both ARNs live in the `aws-creds` credentials file (GSM-supplied), never in the repo.
The target role trusts the home **role** `cert-manager-route53` in each listed home
account (plain cross-account `AssumeRole`), so **no cluster OIDC is registered in the
target account**. It takes the home **account IDs** as input and pins trust to that role
in those accounts via `aws:PrincipalAccount` + `aws:PrincipalArn` conditions — no role
ARN is committed, and the home roles need not exist when the stack is deployed.

## Credential selection (STS preferred, static per cluster)

Confirmed from `openshift/cert-manager-operator` source: on an **AWS**-platform cluster
the operator mounts `aws-creds` at `/.aws/credentials`, projects the bound SA token
(audience `openshift`, path `/var/run/secrets/openshift/serviceaccount/token`), sets
`AWS_SDK_LOAD_CONFIG=1`, and sets **no** `AWS_ROLE_ARN`/`AWS_WEB_IDENTITY_TOKEN_FILE`.
So the AWS SDK resolves the `[default]` profile from the mounted file.

Within one profile the SDK selects the first credential source present, in this fixed
order (verified in both aws-sdk-go v1 and v2):

```
source_profile  >  static keys  >  web_identity_token_file
```

So a `[default]` that carries **both** the existing static keys **and** a
`source_profile = home` line uses the STS chain — `source_profile` outranks the static
keys. The choice is made per cluster through the GSM value:

- **OIDC-capable clusters** → `[default]` keeps the static keys **and** adds
  `role_arn` + `source_profile` (plus the `[home]` profile): the STS chain is used.
- **Non-OIDC clusters** → `[default]` has static keys only: the static keys are used
  directly against Route53.

This mirrors the CI step-runner STS chain (`AWS_CONFIG_FILE` + `source_profile`
chaining; see `docs/architecture/aws-sts-role-chaining.md`).

> Selection is by SDK precedence, not a runtime retry: a cluster whose `[default]`
> points at the STS chain but cannot complete web identity will **error**, not fall back
> to the static keys. Add the `source_profile`/`[home]` lines only on clusters that have
> a working OIDC provider.

## Pieces

1. **target role** — created in the target account from
   [`target-role.cf.yaml`](target-role.cf.yaml): Route53 attached; input = each
   cluster's home **account ID** (`HomeAccountIds`), and trust resolves to exactly
   `arn:aws:iam::<home-acct>:role/cert-manager-route53` per account (role-specific, via
   `aws:PrincipalAccount` + `aws:PrincipalArn` conditions — not account-root). Its ARN
   is **never committed** — it goes into the GSM `aws-creds` `[default]` profile.
2. **home role** — created from [`home-role.cf.yaml`](home-role.cf.yaml) in each
   **OIDC-capable** cluster's own account, **identically named on every cluster**
   (`HomeRoleName`), web-identity-scoped to
   `system:serviceaccount:cert-manager:cert-manager` (audience `openshift`), and
   granted `sts:AssumeRole` on the target role. Not needed on non-OIDC clusters. Both
   CloudFormation templates live in `docs/cert-manager/`.
3. **`aws-creds` secret** — bootstrapped per cluster from GSM (`gsm-config.yaml`,
   group `cert-manager-aws-creds` with the cluster as the field, the same layout as
   `aws-sts-cluster-config`) into the `cert-manager` namespace. On AWS clusters the
   field syncs `as: credentials` and holds the existing static IAM keys, plus — on
   OIDC-capable clusters — the STS chain:

   ```ini
   [home]
   role_arn = arn:aws:iam::<home-acct>:role/cert-manager-route53
   web_identity_token_file = /var/run/secrets/openshift/serviceaccount/token

   [default]
   aws_access_key_id = <existing static key>          # kept unchanged
   aws_secret_access_key = <existing static secret>   # kept unchanged
   region = us-east-1
   role_arn = arn:aws:iam::<target-acct>:role/cert-manager-route53
   source_profile = home
   ```

   On non-OIDC clusters (e.g. **build01**) the value is just the static `[default]`
   block — no `[home]`, no `role_arn`/`source_profile`:

   ```ini
   [default]
   aws_access_key_id = <existing static key>
   aws_secret_access_key = <existing static secret>
   region = us-east-1
   ```

   On **GCP**-platform clusters the operator mounts a GCP service account instead (see
   Coverage below), so their GSM secret provides a `service_account.json` key, not
   `credentials`.
4. **Subscription `config.env`** — `CLOUD_CREDENTIALS_SECRET_NAME=aws-creds`.
5. **`ClusterIssuer`** — `route53` with just `region` + `hostedZoneID`; ambient
   credentials (= the STS chain or the static keys, per cluster), so no `role` and no
   static key refs.

## Coverage and the rollout gate

The operator Subscription sets `CLOUD_CREDENTIALS_SECRET_NAME=aws-creds` and refuses to
roll the controller when that secret is absent, so `aws-creds` is wired in
`gsm-config.yaml` for **every cluster that runs the cert-manager operator**: all build
clusters (**build01–build13**) plus **core-ci, hosted-mgmt, hosted-mgmt2**.

**AWS clusters** — `credentials` key:

- **OIDC-capable** (static keys + STS chain, STS preferred): **build03, build05,
  build06, build07, build09, build10, build11, build12**.
- **Non-OIDC** (static keys only): **build01, core-ci, hosted-mgmt, hosted-mgmt2**.

**GCP clusters** — `service_account.json` key:

The GCP-only build clusters (**build02, build04, build08, build13**) do not use
`cert-issuer-aws`; their certificates are solved by the GCP cloudDNS issuer (which uses
its own `cert-issuer` service-account secret). But they share the build-shared operator
Subscription, and on a **GCP-platform** cluster the operator mounts the cloud-credentials
secret through a **non-optional** volume item keyed `service_account.json` (landing at
`/.config/gcloud/application_default_credentials.json`). If that key is absent the
controller pod cannot start. So their `gsm-config.yaml` bundle syncs the per-cluster
field `as: service_account.json` (k8s secret key `service_account.json`), and its value must
be a valid GCP service-account JSON. The content is not used for issuance (the cloudDNS
issuer authenticates via its own secret); it only needs to be present and parseable.
`cert-issuer-aws` is present but unused on these clusters.

## Setup

1. Deploy the target role template (`target-role.cf.yaml`) in the target account,
   passing `HomeAccountIds` = each **OIDC-capable** cluster's home account ID (a bare
   12-digit number). Trust is pinned by condition to `cert-manager-route53` in those
   accounts, so the home roles need not exist yet. Deploy with `CAPABILITY_NAMED_IAM`.
   Note the output `RoleArn`.
2. Deploy the home role template (`home-role.cf.yaml`) in each OIDC-capable cluster's own
   account — per cluster via `clusters/_cluster-install/<cluster>.yaml`
   (`provision.aws.cloudFormationTemplates`, `templateBody` pointing at that file),
   passing the cluster's OIDC issuer host and the target role ARN.
3. Populate each `cert-manager-aws-creds` field (one per cluster) in GSM:
   - **OIDC-capable clusters** — `credentials` = the existing static keys (unchanged)
     plus the `[home]`/`[default]` chain above.
   - **Non-OIDC clusters** (build01) — `credentials` = the static `[default]` block only.
   - **GCP clusters** (build02/04/08/13) — `service_account.json` = a valid GCP
     service-account JSON.

## Cleanup (follow-up)

The GCP cloudDNS solvers still use the `cert-issuer` secret; its `AWS_ACCESS_KEY_ID` /
`AWS_SECRET_ACCESS_KEY` fields (used by the old `cert-issuer-aws` static-key solver) are
superseded by the static keys now carried in the `aws-creds` `[default]` profile. Prune
them from `gsm-config.yaml` (the `cert-issuer` entry) and GSM once the cutover is
confirmed.
