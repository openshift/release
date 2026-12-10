# Preparing a downstream merge without publishing

`github-downstream-sync-prepare-commands.sh` merges an upstream branch into a
downstream branch in a local clone, at pinned commits, and runs the downstream
sync and validation stages. Neither mode publishes: the helper makes no GitHub
API calls and never pushes. Prepare also sets the push URL of both remotes in
its clone to `/dev/null`; the clean clone that validate checks keeps `origin`
pointing at the local repair checkout.

It is kept next to the `github-downstream-sync` step, and its file name follows
the step registry's naming rules, but no step reference or job runs it. Run it
by hand as described below.

Git runs without credentials: credential helpers, askpass programs, prompts
and inherited HTTP extra headers are disabled, and only HTTPS and local
transports are allowed. Clone and fetch get only the git settings they need:
no home directory, `~/.netrc` or `NETRC` file, no global, system or inherited
runtime git configuration, and no client certificates from the environment.
The tool's local commits are unsigned and run no hooks.

## Where to run it

The stages run code from the repositories being merged. `go mod tidy` and
`go mod vendor` resolve and download the merged modules, and the downstream
`openshift/hack/update-tests-annotation.sh` and `validate-test-lists.sh` run as
they are in the merge, or in the committed candidate during validate. The git
settings above do not sandbox those commands. Run the helper only in a
disposable, isolated workspace that holds no credentials, such as a Chai
workspace or a throwaway container: no tokens or keys in the environment or
the home directory, no `~/.netrc`, SSH agent, or cloud or cluster
configuration, and nothing else you need to protect. Remove the workspace, or
at least the work directories, when you are done.

## Requirements

- Linux, bash 4.4 or later, git 2.31 or later, and GNU coreutils 8.25 or later
- the Go toolchain that the downstream repository builds with
- read access to GitHub and the Go module proxy. Prepare rejects proxy
  settings (`http_proxy`, `https_proxy`, `all_proxy` or their upper-case forms)
  that contain a user name or password, because git would send them to the
  proxy; proxies without credentials work
- a git user identity for the local commits

## Pin the helper

Run the script from a checkout of this repository at a fixed commit, so every
run in a session uses the same helper:

```bash
git -C /path/to/release checkout --detach <release-commit>
HELPER=/path/to/release/ci-operator/step-registry/github/downstream-sync/prepare/github-downstream-sync-prepare-commands.sh
```

## Inputs

All inputs are environment variables. The mode is the only argument.

| Variable | Used by | Meaning |
| --- | --- | --- |
| `DOWNSTREAM_REPO`, `UPSTREAM_REPO` | prepare (required) | GitHub `owner/name` of each repository |
| `DEFAULT_BRANCH` | prepare (required) | downstream branch |
| `UPSTREAM_BRANCH` | prepare | upstream branch; defaults to `DEFAULT_BRANCH` |
| `MIN_COMMITS` | prepare (required) | fewer new upstream commits than this is `skipped` |
| `DOWNSTREAM_SHA`, `UPSTREAM_SHA` | prepare (optional), validate (required) | full commit IDs to pin; prepare defaults to the fetched branch tips |
| `PREPARE_ELIGIBILITY` | prepare | `enforce` (default) or `bypass`, which ignores `MIN_COMMITS` and records `eligibility=bypassed` |
| `DOWNSTREAM_SYNC_REPO_DIR` | validate (required) | the clone with the committed repair |
| `ARTIFACT_DIR` | both (optional) | where `downstream-sync/` is written; defaults to the run's new temporary work directory |
| `SYNC_TIMEOUT_SECONDS`, `GIT_COMMAND_TIMEOUT_SECONDS` | prepare (optional) | bound only prepare's network clone and fetch retries: a deadline those retries share (3600) and a limit per git command (1200). Local git commands in either mode, the go commands and the downstream scripts have no time limit, so use an outer timeout if you need to bound the whole run |

A pin must be a commit in the history of its branch. `outcome.env` records
paths one per line, so `TMPDIR`, `ARTIFACT_DIR` and `DOWNSTREAM_SYNC_REPO_DIR`
must not contain a newline, as given or once symlinks are resolved; for the
repair checkout this also applies to its root. Spaces are fine. Each run first
removes the previous `outcome.env` and `logs` under
`$ARTIFACT_DIR/downstream-sync`, so give each run its own `ARTIFACT_DIR`.

## Recipe

1. Prepare, and read the outcome:
   ```bash
   export DOWNSTREAM_REPO=openshift/ovn-kubernetes UPSTREAM_REPO=ovn-kubernetes/ovn-kubernetes \
     DEFAULT_BRANCH=main UPSTREAM_BRANCH=master MIN_COMMITS=5
   rc=0; ARTIFACT_DIR=/path/to/run-1 bash "$HELPER" prepare || rc=$?
   OUTCOME=/path/to/run-1/downstream-sync/outcome.env
   field() { sed -n "s/^$1=//p" "$OUTCOME"; }
   if [[ -s "$OUTCOME" ]]; then
     echo "exit ${rc}: $(field outcome) $(field failed_stages)"
     work_repo=$(field work_repo) downstream_sha=$(field downstream_sha) upstream_sha=$(field upstream_sha)
   else
     echo "exit ${rc}: no outcome; stop"
   fi
   ```
   Keep the prepare `outcome.env`: it records the pins and how eligibility was
   evaluated. To repeat a run exactly, set `DOWNSTREAM_SHA` and `UPSTREAM_SHA`
   to its pins.
2. Act on the recorded outcome as described under "Outcomes and exit status"
   below. `prepared` and `skipped` need nothing more. Only a recorded `blocked`
   outcome leads to a repair; never infer it from exit status 1 alone.
3. Repair a `blocked` result in `$work_repo`. `failed_stages` names the failed
   checks, and `logs/<stage>.log` holds each one's output. Fix them and commit
   on top of the prepared branch; do not rebase it, because both pins must stay
   in its history. Delete every line a conflict left, including each `=======`
   separator.
4. Validate the committed repair with the command that the blocked run
   prints, or:
   ```bash
   rc=0; ARTIFACT_DIR=/path/to/run-2 DOWNSTREAM_SYNC_REPO_DIR="$work_repo" \
     DOWNSTREAM_SHA="$downstream_sha" UPSTREAM_SHA="$upstream_sha" \
     PREPARE_ELIGIBILITY=enforce bash "$HELPER" validate || rc=$?
   OUTCOME=/path/to/run-2/downstream-sync/outcome.env
   ```
   Validate merges and fetches nothing. The repair checkout must be a full
   clone: a partial clone, or one with a promisor remote, is rejected because
   it could fetch missing objects. Validate checks out the committed `HEAD` in
   a clean clone, so untracked files are ignored and uncommitted changes to
   tracked files are an error, and runs the conflict-marker check and the same
   stages there. Before it reports a result, it copies the objects it borrowed
   from the repair checkout into that clone, so `work_repo` stays usable on its
   own. Repeat steps 3 and 4, with a new `ARTIFACT_DIR` each time, until the
   outcome is `prepared`.
5. Stop on `rejected` or `error`, on a missing `outcome.env` or one that still
   says `running` after the run has ended, and on exit status 2 or higher. Read
   the output and logs, and fix the input or environment instead of retrying
   blindly.
6. Publishing is not part of this tool. A prepared result stays in the local
   clone. Never publish a `bypassed`, `blocked` or `error` result.

## Outcomes and exit status

| `outcome` | Exit | Meaning |
| --- | --- | --- |
| `prepared` | 0 | merge and validation passed; `prepared_sha` in `work_repo` is the result |
| `skipped` | 0 | nothing to merge, or fewer new upstream commits than `MIN_COMMITS` |
| `blocked` | 1 | a check failed; see `failed_stages` and the repair command in the output |
| `rejected` | 2 | a pin or the candidate does not qualify: a pin outside its branch history, uncommitted changes to tracked files, a candidate without both pins, a partial clone as the repair checkout or one whose root contains a newline, tracked files marked assume-unchanged or skip-worktree in it, or a `DEFAULT_BRANCH` named like `upstream/<UPSTREAM_BRANCH>` |
| `error` | 3 or higher | the run stopped during the stage named in `failed_stages`, for example on a missing tool, a failed git command, a stage command that exited with a status above 128, as an interrupted command does, or a merge that left `HEAD` without both pins |
| `running` | none | still running, or killed before recording a result |

An invalid invocation or input exits with status 2 before any work starts,
without an outcome file. A run that fails before it can record a result also
leaves no outcome file, and exits with status 3 or higher. Treat a missing
`outcome.env` after any exit status other than 2, or one that still says
`running` after the run has ended, as an error. Once a run has recorded its
final outcome, its exit status follows that outcome even if the console output
cannot be written.

`outcome.env` has one `key=value` per line and is only ever replaced by a
complete record; read it as text rather than sourcing it. It also records the
repositories and branches, `new_commits`, `eligibility`, `merge_sha`,
`prepared_ref`, `prepared_tree`, the `go_mod_synced` and
`test_annotations_synced` flags, and `logs_dir`. A validate outcome adds
`candidate_repo` and `candidate_sha`, the commit that was validated, and its
`work_repo` is the clean clone, which may hold extra sync commits.

## Stages and logs

`logs/` holds one log per stage: `merge` (prepare), `conflicts` (the
conflicted files, their conflict snippets and the upstream commits that
touched them), `conflict-markers` (validate), `go-mod-tidy`,
`test-annotations` (`go mod vendor` and `update-tests-annotation.sh`) and
`test-list-validation` (`validate-test-lists.sh`). That check passes only when
the script reports `Test lists are in sync`; an exit status of 0 without that
line, for example after it skipped the comparison, fails the stage. Runs leave
their work directory in place; delete it when you are done.

In validate mode a file blocks when `git diff --check` reports a
conflict-start (`<<<<<<<`) or conflict-end (`>>>>>>>`) marker line in it that
is new relative to both pins. git decides which lines are markers, including
their width for the file's `conflict-marker-size` attribute, 7 by default; the
script only reads the line's first character to tell a start or end marker
from a separator.
A lone `=======` separator is not detected, and neither is a conflict without
text markers, such as a modify/delete conflict. Review those by hand.
