#!/usr/bin/env bash
set -euo pipefail

repo_url="https://github.com/openshift-online/rosa-seaplane.git"
tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/rosa-seaplane.XXXXXX")"
repo_dir="${tmp_root}/repo"
metadata_file="${ARTIFACT_DIR:-${tmp_root}}/rosa-seaplane-checkout.json"
checkout_started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
checkout_finished=""
check_started=""
check_finished=""
check_status=1
base_sha=""
tested_sha=""
tested_tree=""
head_shas='[]'

write_metadata() {
    local checkout_finished="$1"
    mkdir -p "$(dirname "${metadata_file}")"
    jq -n \
        --arg checkout_started "${checkout_started}" \
        --arg checkout_finished "${checkout_finished}" \
        --arg check_started "${check_started}" \
        --arg check_finished "${check_finished}" \
        --arg base_sha "${base_sha}" \
        --arg base_ref "${base_ref:-}" \
        --arg check "${selector:-}" \
        --arg repo "openshift-online/rosa-seaplane" \
        --arg tested_sha "${tested_sha}" \
        --arg tested_tree "${tested_tree}" \
        --argjson head_shas "${head_shas}" \
        --argjson check_status "${check_status}" \
        '{repo: $repo, base_ref: $base_ref, base_sha: $base_sha, head_shas: $head_shas, tested_sha: $tested_sha, tested_tree: $tested_tree, check: $check, checkout_started: $checkout_started, checkout_finished: $checkout_finished, check_started: $check_started, check_finished: $check_finished, check_status: $check_status}' \
        > "${metadata_file}"
}

finish() {
    local status=$?
    if [[ -z "${checkout_finished}" ]]; then
        checkout_finished="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    fi
    if [[ -z "${check_finished}" ]]; then
        check_status="${status}"
        check_finished="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    fi
    write_metadata "${checkout_finished}" || echo "failed to write rosa-seaplane checkout metadata to ${metadata_file}" >&2
    rm -rf "${tmp_root}"
    exit "${status}"
}
trap finish EXIT

selector="${ROSA_SEAPLANE_CHECK:-}"
case "${selector}" in
    terraform-validate) check_command=./ci/terraform-validate.sh ;;
    helm-lint) check_command=./ci/helm-lint.sh ;;
    check-helm-locks) check_command=./ci/check-helm-locks.sh ;;
    check-docs) check_command=./ci/check-docs.sh ;;
    check-e2e-pins) check_command=./ci/check-e2e-pins.sh ;;
    check-rendered-files) check_command=./ci/check-rendered-files.sh ;;
    unit-tests) check_command=./ci/run-unit-tests.sh ;;
    *) echo "unsupported ROSA_SEAPLANE_CHECK: ${selector:-<empty>}" >&2; exit 2 ;;
esac

[[ -n "${JOB_SPEC:-}" ]] || { echo "JOB_SPEC is required to select the rosa-seaplane ref" >&2; exit 1; }
ref_json="$(python3 - "${JOB_SPEC}" <<'PY'
import json
import sys

spec = json.loads(sys.argv[1])
if not isinstance(spec, dict):
    raise SystemExit("JOB_SPEC must be a JSON object")
refs = [spec.get("refs") or {}, *(spec.get("extra_refs") or [])]
matches = [ref for ref in refs if (ref.get("org"), ref.get("repo")) == ("openshift-online", "rosa-seaplane")]
if len(matches) != 1:
    raise SystemExit(f"expected one openshift-online/rosa-seaplane ref, found {len(matches)}")
print(json.dumps(matches[0]))
PY
)"

base_ref="$(jq -r '.base_ref // empty' <<<"${ref_json}")"
base_sha="$(jq -r '.base_sha // empty' <<<"${ref_json}")"
pull_count="$(jq -r '(.pulls // []) | length' <<<"${ref_json}")"
[[ "${base_ref}" == "main" ]] || { echo "unsupported rosa-seaplane base ref: ${base_ref:-<empty>} (expected main)" >&2; exit 1; }

git clone --filter=blob:none --single-branch --branch main "${repo_url}" "${repo_dir}"
cd "${repo_dir}"
git config user.name "OpenShift CI"
git config user.email "ci-operator@openshift.io"
if (( pull_count > 0 )); then
    [[ "${base_sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "JOB_SPEC has no valid rosa-seaplane base SHA" >&2; exit 1; }
    git fetch --no-tags origin "${base_sha}"
    git checkout --detach "${base_sha}"
    while IFS= read -r pull; do
        pull_number="$(jq -r '.number // empty' <<<"${pull}")"
        head_sha="$(jq -r '.sha // empty' <<<"${pull}")"
        [[ "${pull_number}" =~ ^[0-9]+$ ]] || { echo "JOB_SPEC pull has no valid number" >&2; exit 1; }
        [[ "${head_sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "JOB_SPEC pull ${pull_number:-<unknown>} has no valid head SHA" >&2; exit 1; }
        git fetch --no-tags origin "refs/pull/${pull_number}/head"
        fetched_head="$(git rev-parse FETCH_HEAD)"
        [[ "${fetched_head}" == "${head_sha}" ]] || { echo "rosa-seaplane PR #${pull_number} moved: expected ${head_sha}, fetched ${fetched_head}" >&2; exit 1; }
        git merge --no-edit "${head_sha}"
        head_shas="$(jq --arg sha "${head_sha}" '. + [$sha]' <<<"${head_shas}")"
    done < <(jq -c '.pulls[]' <<<"${ref_json}")
else
    if [[ -z "${base_sha}" ]]; then
        base_sha="$(git ls-remote "${repo_url}" refs/heads/main | awk 'NR == 1 {print $1}')"
        echo "No rosa-seaplane PR refs or supplied base SHA; resolved main to ${base_sha}"
    else
        echo "Using supplied rosa-seaplane base SHA ${base_sha} without PR refs"
    fi
    [[ "${base_sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "could not resolve a valid rosa-seaplane base SHA" >&2; exit 1; }
    git fetch --no-tags origin "${base_sha}"
    git checkout --detach "${base_sha}"
fi

tested_sha="$(git rev-parse HEAD)"
tested_tree="$(git rev-parse 'HEAD^{tree}')"
checkout_finished="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
export PULL_BASE_SHA="${base_sha}"
check_started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "rosa-seaplane check=${selector} started=${check_started} base=${base_sha} heads=${head_shas} tested=${tested_sha}"
set +e
"${check_command}"
check_status=$?
set -e
check_finished="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "rosa-seaplane check=${selector} finished=${check_finished} status=${check_status} tested=${tested_sha}"
write_metadata "${checkout_finished}"
exit "${check_status}"
