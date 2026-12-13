#!/bin/bash
# Run locally with: bash hack/tests/ocp-art-delivery-repos-commands_test.sh
set -euo pipefail

script="${1:-$(dirname "$0")/../../ci-operator/step-registry/ocp-art/validate/delivery-repos/ocp-art-validate-delivery-repos-commands.sh}"
script="$(cd "$(dirname "$script")" && pwd)/$(basename "$script")"
test_root="$(mktemp -d)"
trap 'rm -rf "$test_root"' EXIT

# Stub external data access, then execute the complete command script. Fixtures
# contain yq's extracted values so these tests require neither network nor yq.
wget() {
    [[ "$*" != *"${FETCH_FAILURE:-never-match}"* ]]
}
yq() {
    local query="$2" file="$3" environment
    case "$file" in
        /tmp/gitlab-stage.yaml) environment=stage ;;
        /tmp/gitlab-prod.yaml) environment=prod ;;
    esac
    case "$query" in
        '.spec.data.mapping.components[].repositories[].url') cat "$CASE_DIR/$environment.repos" ;;
        '.spec.data.mapping.components[].name') cat "$CASE_DIR/$environment.components" ;;
        '.for_release') printf '%s\n' "$FOR_RELEASE" ;;
        '.mode') printf '%s\n' "$IMAGE_MODE" ;;
        '.delivery.delivery_repo_names[]?') cat "$CASE_DIR/delivery-repos" ;;
        '.delivery.bundle_delivery_repo_name') cat "$CASE_DIR/bundle-repo" ;;
        *) printf 'Unexpected yq query: %s\n' "$query" >&2; return 1 ;;
    esac
}
export -f wget yq

run_case() {
    local scenario="$1" expected_status="$2" expected_output="$3"
    local environment kind result=0
    export CASE_DIR="$test_root/$scenario" OCP_VERSION=4.13
    export FOR_RELEASE=null IMAGE_MODE=null FETCH_FAILURE=never-match
    mkdir -p "$CASE_DIR/images"
    printf '{}\n' > "$CASE_DIR/images/test_image.yml"
    printf '%s\n' openshift4/test.image openshift4/test.image-alias > "$CASE_DIR/delivery-repos"
    printf '%s\n' openshift4/test.image-bundle > "$CASE_DIR/bundle-repo"
    for environment in stage prod; do
        printf '%s\n' registry.example/openshift4/test.image \
            registry.example/openshift4/test.image-alias \
            registry.example/openshift4/test.image-bundle > "$CASE_DIR/$environment.repos"
        printf '%s\n' ose-4-13-test-image > "$CASE_DIR/$environment.components"
    done

    case "$scenario" in
        large-*)
            # Exceed pipe capacity, with matches at the beginning, middle or end.
            for kind in repos components; do
                for ((i = 0; i < 12000; i++)); do
                    printf 'registry.example/openshift4/filler-%s\n' "$i"
                done > "$CASE_DIR/filler"
                cp "$CASE_DIR/stage.$kind" "$CASE_DIR/matches"
                case "$scenario" in
                    large-first) cat "$CASE_DIR/matches" "$CASE_DIR/filler" ;;
                    large-middle) cat "$CASE_DIR/filler" "$CASE_DIR/matches" "$CASE_DIR/filler" ;;
                    large-last) cat "$CASE_DIR/filler" "$CASE_DIR/matches" ;;
                esac > "$CASE_DIR/stage.$kind"
                cp "$CASE_DIR/stage.$kind" "$CASE_DIR/prod.$kind"
            done
            ;;
        missing-alias-*|missing-bundle-*|missing-component-*)
            environment="${scenario##*-}"
            case "$scenario" in
                missing-alias-*) sed '/test.image-alias$/d' "$CASE_DIR/$environment.repos" ;;
                missing-bundle-*) sed '/test.image-bundle$/d' "$CASE_DIR/$environment.repos" ;;
                missing-component-*) printf '%s\n' ose-4-13-other ;;
            esac > "$CASE_DIR/changed"
            if [[ "$scenario" == missing-component-* ]]; then kind=components; else kind=repos; fi
            mv "$CASE_DIR/changed" "$CASE_DIR/$environment.$kind"
            ;;
        regex-lookalike)
            sed 's|/test\.image$|/testXimage|' "$CASE_DIR/prod.repos" > "$CASE_DIR/changed"
            mv "$CASE_DIR/changed" "$CASE_DIR/prod.repos"
            ;;
        partial-match)
            sed 's|/test\.image$|/test.image-extra|' "$CASE_DIR/prod.repos" > "$CASE_DIR/changed"
            mv "$CASE_DIR/changed" "$CASE_DIR/prod.repos"
            ;;
        empty-stage|empty-prod)
            environment="${scenario##*-}"
            : > "$CASE_DIR/$environment.repos"
            : > "$CASE_DIR/$environment.components"
            ;;
        no-optional-repos) : > "$CASE_DIR/delivery-repos"; printf 'null\n' > "$CASE_DIR/bundle-repo" ;;
        disabled) IMAGE_MODE=disabled; : > "$CASE_DIR/prod.repos"; : > "$CASE_DIR/prod.components" ;;
        not-for-release) FOR_RELEASE=false; : > "$CASE_DIR/prod.repos"; : > "$CASE_DIR/prod.components" ;;
        fetch-stage|fetch-prod) FETCH_FAILURE="advisory-${scenario#fetch-}-" ;;
        missing-version) unset OCP_VERSION ;;
    esac

    (cd "$CASE_DIR" && bash "$script") > "$CASE_DIR/output" 2>&1 || result=$?
    if [[ "$result" != "$expected_status" ]] || ! grep -Fq -- "$expected_output" "$CASE_DIR/output"; then
        cat "$CASE_DIR/output" >&2
        printf 'FAIL: %s: expected status %s and output %s; got status %s\n' \
            "$scenario" "$expected_status" "$expected_output" "$result" >&2
        exit 1
    fi
    printf 'PASS: %s\n' "$scenario"
}

run_case exact-match 0 'Overall Validation Passed'
run_case large-first 0 'Overall Validation Passed'
run_case large-middle 0 'Overall Validation Passed'
run_case large-last 0 'Overall Validation Passed'
for environment in stage prod; do
    run_case "missing-alias-$environment" 1 "openshift4/test.image-alias (from images/test_image.yml - missing in $environment)"
    run_case "missing-bundle-$environment" 1 "openshift4/test.image-bundle (from images/test_image.yml - missing in $environment)"
    run_case "missing-component-$environment" 1 "ose-4-13-test-image (from images/test_image.yml - missing in $environment)"
done
run_case regex-lookalike 1 'openshift4/test.image (from images/test_image.yml - missing in prod)'
run_case partial-match 1 'openshift4/test.image (from images/test_image.yml - missing in prod)'
run_case empty-stage 1 'Overall Validation Failed'
run_case empty-prod 1 'Overall Validation Failed'
run_case no-optional-repos 0 'Overall Validation Passed'
run_case disabled 0 'Overall Validation Passed'
run_case not-for-release 0 'Overall Validation Passed'
run_case fetch-stage 1 'Failed to fetch GitLab stage file'
run_case fetch-prod 1 'Failed to fetch GitLab prod file'
run_case missing-version 1 'OCP_VERSION environment variable is required'
