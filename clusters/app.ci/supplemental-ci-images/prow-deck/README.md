# Patched Deck build

On app.ci, `deck-history-bucket` builds [upstream Prow](https://github.com/kubernetes-sigs/prow)
at the Git revision embedded in the latest published Deck image, with
[d1d5cbef5ed31a1b6ef80c9faf7bfbc1b7c155ef](https://github.com/kubernetes-sigs/prow/commit/d1d5cbef5ed31a1b6ef80c9faf7bfbc1b7c155ef)
cherry-picked on top. This first patch adds the history-bucket flags used by the
public Deck deployment. The build then applies the second patch from the
`deck-public-list-patch` ConfigMap.

On [public Deck on core-ci](../../../core-ci/prow/03_deployment/deck.yaml),
`DECK_PUBLIC_HIDDEN_REPOS` enables the second patch in tenant mode and lists
additional hidden orgs or `org/repo` pairs separated by commas. The job list
requires an allowed tenant and excludes jobs marked `hidden` or with primary or
extra refs matching the public list or `deck.hidden_repos`. This applies to
already-created ProwJobs without changing their tenants. It does not change the
private Decks. Public badges and live logs also use the filtered job cache;
history and handlers that load jobs independently are outside this policy. An
org entry also excludes jobs intentionally exposed by the job generator, so add
org entries only when all matching jobs should be absent from public Deck.

The build runs every Monday at **03:00 UTC** (04:00 in Warsaw in winter,
05:00 in summer), and can be started manually. Each build fetches upstream
again with Docker layer caching disabled. It skips the cherry-pick if the
commit is already an ancestor of upstream or the exact patch is already
applied. It also skips the second patch if already applied. Conflicts fail the
build and require updating the affected patch.

The `ci/deck:upstream` image-stream tag mirrors upstream's published `deck:latest`
on a schedule. Its local reference policy serves the image through the CI
registry, so build pods pull only CI-registry images. The existing
`ci/deck:latest` tag is not changed.

The Go builder is
`registry.ci.openshift.org/openshift/release:rhel-9-release-golang-1.26-openshift-5.0`.
It reads `vcs.revision` from the upstream binary using `go version -m`, checks out
that exact revision, applies both patches in order, runs Deck's Go tests, and
builds the replacement binary. The runtime reuses the upstream image, including
its frontend assets, templates, Spyglass lenses, git, and Kubernetes authentication
helpers. Both patches change only Go, so no Node.js, Yarn, or asset rebuild is
needed. Matching the source to the base image keeps the binary and assets
consistent. Missing upstream Git metadata fails the build. The binary's version
records the upstream SHA, archive-history commit and public-list patch hash.

Successful builds publish `ci/deck:history-bucket`, available as
`registry.ci.openshift.org/ci/deck:history-bucket`. This is the image already
used by public Deck. A failed build leaves the previous image in place. Builds
are serialized, and the weekly trigger waits for completion so its Job also
fails if the build fails.

The manifests are applied by the existing app.ci configuration deployment.
They depend on the existing `openshift/release` and `ci/deck` image streams;
only the dedicated `ci/deck:upstream` source tag is managed here.
The `admin_build-trigger_rbac.yaml` file must also be applied so the dedicated
`deck-build-trigger` service account can start this build and read its status
and logs. The build itself uses the namespace's existing `builder` service
account to publish to the internal registry; no new registry credentials
are needed.

Before starting a build, verify that the upstream image has imported, Argo has
applied the `deck-public-list-patch` ConfigMap, and the live BuildConfig references
it. The build log must include the expected `-public-list-<hash>` version suffix,
where `<hash>` is the first 12 characters of the patch's SHA-256:

```sh
set -o pipefail
oc --context=app.ci --namespace=ci get imagestreamtag deck:upstream
patch_hash=$(oc --context=app.ci --namespace=ci get configmap deck-public-list-patch -o json \
  | jq -ej '.data["public-list.patch"]' | sha256sum | cut -c1-12)
oc --context=app.ci --namespace=ci get buildconfig deck-history-bucket -o json \
  | jq -e '.spec.source.configMaps[] | select(.configMap.name == "deck-public-list-patch")'
build=$(oc --context=app.ci --namespace=ci start-build deck-history-bucket --wait -o name)
oc --context=app.ci --namespace=ci logs "$build" | grep -F -- "-public-list-$patch_hash"
expected_digest=$(oc --context=app.ci --namespace=ci get "$build" -o json \
  | jq -er '.status | select(.phase == "Complete") | .output.to.imageDigest | select(startswith("sha256:"))')
```

To inspect scheduled runs:

```sh
oc --context=app.ci --namespace=ci get cronjob trigger-deck-history-bucket-build
oc --context=app.ci --namespace=ci get builds -l buildconfig=deck-history-bucket
```

Building updates the image tag. The old image ignores the new environment
variable, so wait for the verified build to succeed first. Argo syncs the
OpenShift Template, not the Deployments it contains. On the first rollout,
process the Template from the release checkout and apply **only** the public
Deployment so that the private Deployment and session secret are untouched:

```sh
oc process --local -f clusters/core-ci/prow/03_deployment/deck.yaml -o json \
  | jq -e '.items[] | select(.kind == "Deployment" and .metadata.name == "deck")' \
  | oc --context=core-ci --namespace=ci apply -f -
```

If the environment variable is already set and the Deployment did not change,
restart it to pull the rebuilt image. Check rollout status and verify that the
new pods run the digest produced by the build and have
`DECK_PUBLIC_HIDDEN_REPOS=openshift-priv`:

```sh
oc --context=core-ci --namespace=ci rollout restart deployment/deck
oc --context=core-ci --namespace=ci rollout status deployment/deck
oc --context=core-ci --namespace=ci get deployment deck -o json \
  | jq -e '.spec.template.spec.containers[] | select(.name == "deck") | .env[] | select(.name == "DECK_PUBLIC_HIDDEN_REPOS" and .value == "openshift-priv")'
oc --context=core-ci --namespace=ci get pods -l app=prow,component=deck -o json \
  | jq -e --arg digest "$expected_digest" '
      [.items[] | select(.metadata.deletionTimestamp == null)] as $pods
      | ($pods | length > 0) and all($pods[];
          any(.status.containerStatuses[]?;
            .name == "deck" and .ready and (.imageID | . == $digest or endswith("@" + $digest))))'
```
