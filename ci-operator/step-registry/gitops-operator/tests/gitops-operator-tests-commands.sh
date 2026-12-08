#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit

# Map results by setting identifier prefix in tests suites names for reporting tools
# Merge original results into a single file and compress
# Send modified file to shared dir for Data Router Reporter step
if [ "${MAP_TESTS}" = "true" ]; then
    eval "$(
        typeset -a _fURL=()
        type -t wget 1>/dev/null && _fURL=(wget -qO-) || _fURL=(curl -fsSL)
        "${_fURL[@]}" \
            https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/refs/heads/main/libs/bash/ci-operator/interop/common/ExitTrap--PostProcessPrep.sh
    )";
        _lpCrCompName="${LP_IO__CR_COMP_NAME:-${DR__RP__CR_COMP_NAME:-}}"
        _lpCrCompName="${_lpCrCompName:-lp-ocp-compat--Gitops}"
    trap '
        LP_IO__ET_PPP__NEW_TS_NAME="${_lpCrCompName}--%s" \
            ExitTrap--PostProcessPrep junit--gitops-operator__tests__gitops-operator-tests.xml
    ' EXIT
fi

scripts/openshift-CI-kuttl-tests.sh

make ginkgo
./bin/ginkgo -v --trace --label-filter="${OCP_LABEL_FILTER}" --timeout 210m --junit-report=openshift-gitops-parallel-e2e.xml -r ./test/openshift/e2e/ginkgo/parallel

cp "openshift-gitops-parallel-e2e.xml" "${ARTIFACT_DIR}/openshift-gitops-parallel-e2e.xml"

true
