# Private multi-architecture verification jobs

`config.yaml` selects the three 4.22 public jobs that have private multi release-controller references. `make jobs` copies their generated definitions into separate `*-private-periodics.yaml` shards in their existing job directories, appending `-priv` to each name.

The copies retain the public workflows, release dependencies, cluster profiles, and build clusters. They are hidden from public Deck and use the `origin-ci-private` artifact bucket and its credentials. They follow prowgen's `release_controller` convention (`@yearly` plus the release-controller label), instead of the public jobs' regular cadence, and public PR rehearsals are disabled.

This provisions job definitions. Enabling verification in a private nightly or overlay stream is a separate configuration change. The jobs reuse the public ci-operator configurations; the release controller supplies the payload under test through its release-image overrides.

Regenerate and format the jobs with:

```sh
make jobs
```

The private-copy step runs before the standard Prow sanitizer, which applies the canonical YAML format required by CI.

Run the generator checks with:

```sh
python3 -m unittest discover -s hack/generators/private-multi-jobs -p 'test_*.py'
```
