#!/usr/bin/env bash
set -euo pipefail

repo_url="https://github.com/openshift-online/rosa-seaplane.git"
repo_dir="${SHARED_DIR}/rosa-seaplane"
metadata_file="${SHARED_DIR}/rosa-seaplane-checkout.json"
checkout_started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

[[ -n "${JOB_SPEC:-}" ]] || { echo "JOB_SPEC is required to select the rosa-seaplane ref" >&2; exit 1; }
ref_json="$(python3 - "${JOB_SPEC}" <<'PY'
import json
import sys

spec = json.loads(sys.argv[1])
if not isinstance(spec, dict):
    raise SystemExit("JOB_SPEC must be a JSON object")
refs = [spec.get("refs") or {}, *(spec.get("extra_refs") or [])]
matches = [
    ref for ref in refs
    if (ref.get("org"), ref.get("repo")) == ("openshift-online", "rosa-seaplane")
]
if len(matches) != 1:
    raise SystemExit(f"expected one openshift-online/rosa-seaplane ref, found {len(matches)}")
print(json.dumps(matches[0]))
PY
)"

base_ref="$(jq -r '.base_ref // empty' <<<"${ref_json}")"
base_sha="$(jq -r '.base_sha // empty' <<<"${ref_json}")"
pull_count="$(jq -r '(.pulls // []) | length' <<<"${ref_json}")"
[[ "${base_ref}" == "main" ]] || { echo "unsupported rosa-seaplane base ref: ${base_ref:-<empty>} (expected main)" >&2; exit 1; }

rm -rf "${repo_dir}"
git clone --filter=blob:none --single-branch --branch main "${repo_url}" "${repo_dir}"
cd "${repo_dir}"
git config user.name "OpenShift CI"
git config user.email "ci-operator@openshift.io"

head_shas=()
if (( pull_count > 0 )); then
    [[ "${base_sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "JOB_SPEC has no valid rosa-seaplane base SHA" >&2; exit 1; }
    echo "Fetching supplied rosa-seaplane base SHA ${base_sha}"
    git fetch --no-tags origin "${base_sha}"
    git checkout --detach "${base_sha}"

    while IFS= read -r pull; do
        pull_number="$(jq -r '.number // empty' <<<"${pull}")"
        head_sha="$(jq -r '.sha // empty' <<<"${pull}")"
        [[ "${pull_number}" =~ ^[0-9]+$ ]] || { echo "JOB_SPEC pull has no valid number" >&2; exit 1; }
        [[ "${head_sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "JOB_SPEC pull ${pull_number:-<unknown>} has no valid head SHA" >&2; exit 1; }
        echo "Fetching supplied rosa-seaplane PR #${pull_number:-unknown} head SHA ${head_sha}"
        git fetch --no-tags origin "refs/pull/${pull_number}/head"
        fetched_head="$(git rev-parse FETCH_HEAD)"
        [[ "${fetched_head}" == "${head_sha}" ]] || {
            echo "rosa-seaplane PR #${pull_number} moved: expected ${head_sha}, fetched ${fetched_head}" >&2
            exit 1
        }
        git merge --no-edit "${head_sha}"
        head_shas+=("${head_sha}")
    done < <(jq -c '.pulls[]' <<<"${ref_json}")
else
    # Rehearsal refs without pulls are accepted only for main; record the
    # exact commit that was actually tested.
    main_sha="$(git ls-remote "${repo_url}" refs/heads/main | awk 'NR == 1 {print $1}')"
    [[ "${main_sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "could not resolve rosa-seaplane main to a commit SHA" >&2; exit 1; }
    echo "No rosa-seaplane PR refs; resolved main to ${main_sha}"
    git fetch --no-tags origin "${main_sha}"
    git checkout --detach "${main_sha}"
    base_sha="${main_sha}"
fi

tested_sha="$(git rev-parse HEAD)"
checkout_finished="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
jq -n \
    --arg checkout_started "${checkout_started}" \
    --arg checkout_finished "${checkout_finished}" \
    --arg base_sha "${base_sha}" \
    --arg tested_sha "${tested_sha}" \
    --argjson head_shas "$(printf '%s\n' "${head_shas[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')" \
    '{checkout_started: $checkout_started, checkout_finished: $checkout_finished, base_sha: $base_sha, head_shas: $head_shas, tested_sha: $tested_sha}' \
    > "${metadata_file}"

cat > "${SHARED_DIR}/rosa-seaplane-run-check.sh" <<'RUNNER'
#!/usr/bin/env bash
set -euo pipefail

repo_dir="${SHARED_DIR}/rosa-seaplane"
metadata_file="${SHARED_DIR}/rosa-seaplane-checkout.json"
[[ -f "${metadata_file}" ]] || { echo "missing rosa-seaplane checkout metadata" >&2; exit 1; }
base_sha="$(jq -r '.base_sha' "${metadata_file}")"
tested_sha="$(jq -r '.tested_sha' "${metadata_file}")"
export PULL_BASE_SHA="${base_sha}"
check_started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf 'rosa-seaplane check started=%s base=%s heads=%s tested=%s\n' \
    "${check_started}" "${base_sha}" "$(jq -c '.head_shas' "${metadata_file}")" "${tested_sha}"

status=0
(cd "${repo_dir}" && "$@") || status=$?
check_finished="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf 'rosa-seaplane check finished=%s status=%s tested=%s\n' "${check_finished}" "${status}" "${tested_sha}"
if [[ -n "${ARTIFACT_DIR:-}" ]]; then
    mkdir -p "${ARTIFACT_DIR}"
    jq --arg check_started "${check_started}" --arg check_finished "${check_finished}" --argjson check_status "${status}" \
        '. + {check_started: $check_started, check_finished: $check_finished, check_status: $check_status}' \
        "${metadata_file}" > "${ARTIFACT_DIR}/rosa-seaplane-checkout.json"
fi
exit "${status}"
RUNNER
chmod +x "${SHARED_DIR}/rosa-seaplane-run-check.sh"

echo "rosa-seaplane checkout started=${checkout_started} finished=${checkout_finished} base=${base_sha} heads=$(jq -c '.head_shas' "${metadata_file}") tested=${tested_sha}"
if [[ -n "${ARTIFACT_DIR:-}" ]]; then
    mkdir -p "${ARTIFACT_DIR}"
    cp "${metadata_file}" "${ARTIFACT_DIR}/rosa-seaplane-checkout.json"
fi
