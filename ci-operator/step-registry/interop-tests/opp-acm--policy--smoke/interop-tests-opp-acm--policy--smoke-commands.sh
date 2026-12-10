#!/bin/bash
set -euxo pipefail
shopt -s inherit_errexit

# Source ExitTrap library for JUnit XML post-processing
typeset -a _fURL=()
type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
_exit_trap_lib="$("${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/be37e2f29a26c03f10dbcf27447f59db1df717bb/libs/bash/ci-operator/interop/common/ExitTrap--PostProcessPrep.sh)" || { echo "ERROR: failed to fetch ExitTrap--PostProcessPrep lib" >&2; exit 1; }
eval "${_exit_trap_lib}"
BIN_DIR="$(mktemp -d)"
trap 'ExitTrap--PostProcessPrep junit--acm-policy-smoke.xml; rm -rf "${BIN_DIR}"' EXIT

# Run ACM policy smoke tests via the standalone OTE binary's run-suite. The
# OCP 5.1+ native form (openshift-tests run acm/policy/smoke
# --extension-local-binaries ...) is not usable yet: openshift-tests suite
# discovery walks the release payload only, so a suite that exists only in
# a local extension binary is rejected at selection time.
mkdir -p "${ARTIFACT_DIR}/junit"
gunzip -c /usr/bin/acm-policy-tests.gz > "${BIN_DIR}/acm-policy-tests"
chmod +x "${BIN_DIR}/acm-policy-tests"
"${BIN_DIR}/acm-policy-tests" run-suite acm/policy/smoke \
  --junit-path "${ARTIFACT_DIR}/junit/junit-acm-policy-smoke.xml"
