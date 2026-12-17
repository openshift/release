# Supplemental CI images

These resources provide some supplemental images to be used in CI builds.
- `art-tools-build-root.yaml`: Python 3.11, uv 0.13.7, native build dependencies, Skopeo and internal CA trust for [art-tools unit tests](../../../ci-operator/config/openshift-eng/art-tools) and shared [OCP/LP build-data validation](../../../ci-operator/step-registry/ocp-art/validate/build-data).
- `azure`: Used by [openshift/openshift-azure](../../../ci-operator/config/openshift/openshift-azure)
- `cincinnati-ci`: Used by [openshift/cincinnati](../../../ci-operator/config/openshift/cincinnati)
- `cli-jq.yaml`: Used by [openshift/kubernetes](../../ci-operator/config/openshift/kubernetes)
- `content-mirror`: Used by [release-controller](../../build-clusters/build-shared/release-controller)
- `html-proofer_is.yaml`, and `nginx-unprivileged_is.yaml`: Used by [openshift/ci-docs](../../ci-operator/config/openshift/ci-docs)
- `openvpn`: Used by `ci-operator` for clusters profiles which request a [VPN connection](https://docs.ci.openshift.org/docs/architecture/step-registry/#vpn-connection).
- `prow-deck`: Builds upstream Deck with the history-bucket and public-list patches weekly for the public Deck deployment on core-ci.
- `sshd_build.yaml`: Used by [build01/sshd-bastion](../../../clusters/build-clusters/build01/sshd-bastion)
- `telco-bastion`: used by cnf-features-deploy periodic [job](../../../ci-operator/config/openshift-kni/cnf-features-deploy/)
- `validation-images`: Used by [openshift/release](../../../ci-operator/config/openshift/release)
- `hypershift`: Used by DPTP Hypershift-related workflows (e.g., ../../../ci-operator/step-registry/hypershift/hive)
- `govulncheck`: Used by CRT to be notified about go dependency vulnerabilities (e.g. presubmits for ../../../ci-operator/config/openshift/release-controller)
