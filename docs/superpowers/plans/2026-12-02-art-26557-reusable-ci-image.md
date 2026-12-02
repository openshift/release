# Reusable art-tools CI image implementation plan

> Implement inline with superpowers:executing-plans; the user authorized implementation on 2026-12-02.

**Goal:** Reuse the Python/native toolchain instead of building it in every unit-test job.

**Architecture:** A supplemental app.ci BuildConfig publishes `quay.io/openshift/ci:ci_art-tools-build-root_python-3.11`. The migration configuration imports `ci/art-tools-build-root:python-3.11`. Merge and publish the image before the consumer PR.

**Tech stack:** OpenShift BuildConfig, ImageStreamTag, ci-operator, UBI Python 3.11, uv 0.13.7.

**Spec:** ../specs/2026-11-30-art-26557-prow-tests-design.md

## Constraints and review focus

- Preserve the tested toolchain packages, Python/uv versions, UID 1001 and group-writable `/go`.
- Refresh on configuration and base-image changes, independently of test runs.
- Preserve per-PR dependency installation, all checks, artifacts and 2-CPU test limit.
- Do not merge the consumer before the new image is published.
- Verify no fork override or baked art-tools checkout remains.

## Task 1: Publish the toolchain definition

- [ ] On a prerequisite branch from upstream/main, add `clusters/app.ci/supplemental-ci-images/art-tools-build-root.yaml` following the existing BuildConfig pattern.
- [ ] Use the existing toolchain Dockerfile; add ConfigChange and ImageChange triggers and the normal Quay output secret.
- [ ] Register the image in the supplemental images README.
- [ ] Build the extracted Dockerfile locally; smoke-test Python/uv, native dependencies and UID 1001 write permissions. Use existing repository configuration validation where available.
- [ ] Commit, push and open a prerequisite PR; attach it to this chat.

## Task 2: Consume the image

- [ ] Replace only `build_root.project_image` in the migration configuration with `image_stream_tag: {namespace: ci, name: art-tools-build-root, tag: python-3.11}`.
- [ ] Run official ci-operator-checkconfig and narrow regeneration; verify generated jobs and test commands are unchanged.
- [ ] Review the complete change with a fresh reviewer, resolve valid findings, commit and push.
- [ ] Update migration PR dependencies and validation results. Report image publication and a new Prow timing as pending until measured.
