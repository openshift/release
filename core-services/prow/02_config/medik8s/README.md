# Required Actions checks for medik8s branches

The `_prowconfig.yaml` files in this directory require Actions checks on each
repository's current newest `release-*` branch. Prow branch policies use exact
branch names; they cannot require the same checks on future `medik8s-*` branches
without a configuration update.

The checks for `main` and `medik8s-*` must instead be enforced by a GitHub
repository ruleset in **each of the six repositories**. This document describes
those settings but does not create them. Do not merge changes that remove the
repository-wide Prow checks until the rulesets are active and verified.

Each ruleset has these settings:

| Setting | Value |
| --- | --- |
| Name | `Required Actions checks on main and medik8s branches` |
| Target | Branches |
| Enforcement | Active |
| Included refs | `refs/heads/main`, `refs/heads/medik8s-*` |
| Excluded refs | None |
| Rules | Required status checks only |
| Require up-to-date branches | No |
| Enforce checks on branch creation | No |
| Bypass actors | None |

Use GitHub Actions integration ID `15368` for every required check. All six
rulesets require `ci / Container Build`, `ci / Lint & Verify`, and
`ci / Unit Test`. Add these repository-specific contexts:

| Repository | Additional required contexts |
| --- | --- |
| fence-agents-remediation | `Kind E2E` |
| machine-deletion-remediation | `kind-e2e` |
| node-healthcheck-operator | `Kind E2E` |
| node-maintenance-operator | `Kind E2E` |
| self-node-remediation | `Kind E2E` |
| storage-based-remediation | `Kind E2E`, `Kind E2E (Block Storage)` |

For example, the `self-node-remediation` ruleset is represented by this
[GitHub REST API](https://docs.github.com/en/rest/repos/rules#create-a-repository-ruleset)
request body:

```json
{
  "name": "Required Actions checks on main and medik8s branches",
  "target": "branch",
  "enforcement": "active",
  "bypass_actors": [],
  "conditions": {
    "ref_name": {
      "include": ["refs/heads/main", "refs/heads/medik8s-*"],
      "exclude": []
    }
  },
  "rules": [
    {
      "type": "required_status_checks",
      "parameters": {
        "do_not_enforce_on_create": true,
        "strict_required_status_checks_policy": false,
        "required_status_checks": [
          {"context": "ci / Container Build", "integration_id": 15368},
          {"context": "ci / Lint & Verify", "integration_id": 15368},
          {"context": "ci / Unit Test", "integration_id": 15368},
          {"context": "Kind E2E", "integration_id": 15368}
        ]
      }
    }
  ]
}
```

After activating each ruleset, verify the effective rules on `main`, an
existing `medik8s-*` branch, and a prospective `medik8s-5.10` branch using
GitHub's [branch rules API](https://docs.github.com/en/rest/repos/rules#get-rules-for-a-branch).
An older `release-*` branch must not match the ruleset. The Prow policies
continue to protect all branches and supply the existing review requirements.

When a new release branch becomes the newest one, move that repository's
branch-specific checks in `_prowconfig.yaml` to the new release branch.
