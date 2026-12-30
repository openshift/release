#!/bin/bash
# Thin launcher: the pod-side validation stays here; the test phase runs through
# ci/steps/regression/regression.py on the host (pinned KNI ci tools, verified by setup).
set -euo pipefail
source "${SHARED_DIR}/qe-ssh.sh"
[[ "$ASSISTED_TEST_INFRA_MARKER" =~ ^[a-z0-9_]+$ ]] || { echo "Unsafe marker" >&2; exit 1; }
[[ "$ASSISTED_FUNCTIONAL_API_TESTS_PARALLEL" =~ ^[0-9]+$ ]] || { echo "Unsafe parallelism" >&2; exit 1; }
work=$(cat "${SHARED_DIR}/qe-workspace")
[[ "$work" =~ ^/var/tmp/assisted-qe/run\.[[:alnum:]]+$ ]] || { echo "Unsafe workspace path" >&2; exit 1; }

ci_dir=$(qe_ci_dir)
qe_ssh "[[ -d '$ci_dir/ci' ]]" || { echo 'ci tools checkout missing on the host; setup must run first' >&2; exit 1; }

# QE_TEST_TIMEOUT accepts suffixes like 710m or 12000s; default 710m.
case "${QE_TEST_TIMEOUT:-710m}" in
    *m) timeout_seconds=$(( ${QE_TEST_TIMEOUT%m} * 60 )) ;;
    *s) timeout_seconds=${QE_TEST_TIMEOUT%s} ;;
    *h) timeout_seconds=$(( ${QE_TEST_TIMEOUT%h} * 3600 )) ;;
    *) echo "Unsupported QE_TEST_TIMEOUT: ${QE_TEST_TIMEOUT} (use 710m / 12000s / 11h)" >&2; exit 1 ;;
esac

printf -v remote_cmd 'python3 %q %q --timeout-seconds %q' "$ci_dir/ci/steps/regression/regression.py" "$work" "$timeout_seconds"
# shellcheck disable=SC2029
qe_ssh "$remote_cmd"
echo "test: host-side phase finished; logs remain on the host"
