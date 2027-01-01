#!/usr/bin/env python3
"""Regression tests for the acknowledge-critical-fixes-only branch exemption.

The Makefile freeze targets run tide-config-manager, which adds the label to
(or removes it from) every repository-scoped inline Tide query that targets
main or master; additions are limited to the guarded repositories. These tests
mirror that behaviour (ackCriticalFixesEvent and revertCriticalFixesEvent in
openshift/ci-tools cmd/branchingconfigmanagers/tide-config-manager), run this
repository's preset and exemption scripts in the order the Makefile targets
use, and check the resolved Tide policy after enabling, disabling and
re-enabling the freeze on a disposable copy of the Prow configuration.

A synthetic control repository with the exempt repository's queries checks
that the exemption is limited to the exempt repository, and the exempt
repository's master branch checks that it is limited to the exempt branch.
"""

import importlib.util
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
CONFIG_DIR = ROOT / "core-services/prow/02_config"
GUARDED_REPOS = ROOT / "hack/acknowledge-critical-fix-repos.txt"
SCRIPT = ROOT / "hack/acknowledge_critical_fixes_exemption.py"
LABEL = "acknowledge-critical-fixes-only"
ENABLE, DISABLE = "acknowledge-critical-fixes-only", "revert-critical-fixes-only"
EXEMPT_REPO, EXEMPT_BRANCH = "openshift/hypershift", "main"
CONTROL_REPO = "example-org/exemption-control"
DEVELOPMENT_PRESET = "ocp-branch-development"
LIST_FIELDS = ("labels", "missingLabels", "includedBranches", "excludedBranches")
Loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def load_module(path):
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


tide_query_preset = load_module(ROOT / "hack/tide_query_preset.py")
exemption = load_module(SCRIPT)


def freeze_steps(target):
    """Return the Tide-changing steps of a Makefile target in recipe order."""
    lines = (ROOT / "Makefile").read_text(encoding="utf-8").splitlines()
    start = next(i for i, line in enumerate(lines) if re.match(rf"{re.escape(target)}:(\s|$)", line))
    steps = []
    for line in lines[start + 1:]:
        if not line.startswith("\t"):
            break
        line = line.strip()
        if "--lifecycle-phase" in line:
            steps.append(("lifecycle", line.split("--lifecycle-phase", 1)[1].split()[0]))
        elif "tide_query_preset.py" in line:
            steps.append(("preset", *shlex.split(line)[1:]))
        elif SCRIPT.name in line:
            steps.append(("exempt", *shlex.split(line)[1:]))
        elif line == "$(MAKE) prow-config":
            steps.append(("prow-config",))
    return steps


def run_lifecycle(config_dir, phase, guarded):
    """Mirror tide-config-manager's critical-fixes phases on sharded configs."""
    for path in config_dir.rglob("_prowconfig.yaml"):
        data = yaml.load(path.read_text(encoding="utf-8"), Loader=Loader) or {}
        changed = False
        for query in data.get("tide", {}).get("queries", []):
            repos = query.get("repos", [])
            if not repos or not {"main", "master"} & set(query.get("includedBranches", [])):
                continue
            labels = set(query.get("labels", []))
            if phase == ENABLE and guarded & set(repos):
                labels.add(LABEL)
            elif phase == DISABLE:
                labels.discard(LABEL)
            if sorted(labels) != query.get("labels", []):
                query["labels"] = sorted(labels)
                changed = True
        if changed:
            path.write_text(yaml.safe_dump(data, default_flow_style=False), encoding="utf-8")


def run_steps(config_dir, steps, guarded, exempt=True):
    for step in steps:
        if step[0] == "lifecycle":
            run_lifecycle(config_dir, step[1], guarded)
        elif step[0] == "preset":
            action, preset, label = step[1:]
            tide_query_preset.update_preset(config_dir / "_config.yaml", preset, label, action == "apply")
        elif step[0] == "exempt" and exempt:
            exemption.exempt_branch(config_dir, *step[1:])


def snapshot(config_dir):
    """Parse the Tide query presets and every sharded config."""
    shards = {
        str(path.relative_to(config_dir)): yaml.load(path.read_text(encoding="utf-8"), Loader=Loader)
        for path in config_dir.rglob("_prowconfig.yaml")
    }
    config = yaml.load((config_dir / "_config.yaml").read_text(encoding="utf-8"), Loader=Loader)
    return {"presets": {p["name"]: p for p in config["tide"]["query_presets"]}, "shards": shards}


def repo_queries(state, repo):
    return state["shards"][f"{repo}/_prowconfig.yaml"]["tide"]["queries"]


def resolve(state, query):
    """Union a query's inline list fields with its presets (pkg/config/tide_query.go)."""
    resolved = {field: set(query.get(field, [])) for field in LIST_FIELDS}
    for name in query.get("presets", []):
        for field in LIST_FIELDS:
            resolved[field] |= set(state["presets"][name].get(field, []))
    return resolved


def mergeable(state, repo, branch, labels, author="someone"):
    """Return whether any resolved query of repo admits a PR (pkg/tide/status.go requirementDiff)."""
    labels = set(labels)
    for query in repo_queries(state, repo):
        resolved = resolve(state, query)
        if repo not in query.get("repos", []) or branch in resolved["excludedBranches"]:
            continue
        if resolved["includedBranches"] and branch not in resolved["includedBranches"]:
            continue
        if query.get("author") and query["author"].lower() != author.lower():
            continue
        if all(any(alt in labels for alt in label.split(",")) for label in resolved["labels"]) \
                and not resolved["missingLabels"] & labels:
            return True
    return False


def exempt_queries(state):
    """Return the exempt repository's queries that target only the exempt branch."""
    return [q for q in repo_queries(state, EXEMPT_REPO) if q.get("includedBranches") == [EXEMPT_BRANCH]]


SHARD = """\
tide:
  queries:
  - author: robot[bot]
    includedBranches:
    - main
    labels:
    - acknowledge-critical-fixes-only
    - approved
    repos:
    - org/repo
  - includedBranches:
    - main
    labels:
    - acknowledge-critical-fixes-only
    - approved
    - lgtm
    missingLabels:
    - do-not-merge/hold
    repos:
    - org/repo
  - includedBranches:
    - main
    - master
    labels:
    - acknowledge-critical-fixes-only
    - approved
    repos:
    - org/repo
  - includedBranches:
    - main
    labels:
    - acknowledge-critical-fixes-only
    - approved
    repos:
    - org/other
"""


class ExemptBranchTests(unittest.TestCase):
    def setUp(self):
        self.config_dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.config_dir)
        self.shard = self.config_dir / "org/repo/_prowconfig.yaml"
        self.shard.parent.mkdir(parents=True)
        self.shard.write_text(SHARD, encoding="utf-8")

    def write_shard(self, text):
        self.shard.write_text(text, encoding="utf-8")
        return text

    def assert_cli_fails(self, repo, branch, message):
        before = self.shard.read_text(encoding="utf-8")
        result = subprocess.run(
            [sys.executable, str(SCRIPT), repo, branch, "--config-dir", str(self.config_dir)],
            capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(message, result.stderr)
        self.assertEqual(self.shard.read_text(encoding="utf-8"), before)

    def test_removes_label_only_from_queries_targeting_only_the_branch(self):
        self.assertEqual(exemption.exempt_branch(self.config_dir, "org/repo", "main"), 2)
        queries = yaml.safe_load(self.shard.read_text(encoding="utf-8"))["tide"]["queries"]
        self.assertEqual([LABEL in q["labels"] for q in queries], [False, False, True, True])
        self.assertEqual(queries[0]["author"], "robot[bot]")
        self.assertEqual(queries[1]["missingLabels"], ["do-not-merge/hold"])
        # Only the two label entries are removed; every other line is unchanged.
        lines = SHARD.splitlines(keepends=True)
        del lines[13], lines[6]
        self.assertEqual(self.shard.read_text(encoding="utf-8"), "".join(lines))

    def test_is_idempotent(self):
        exemption.exempt_branch(self.config_dir, "org/repo", "main")
        before = self.shard.read_text(encoding="utf-8")
        self.assertEqual(exemption.exempt_branch(self.config_dir, "org/repo", "main"), 0)
        self.assertEqual(self.shard.read_text(encoding="utf-8"), before)

    def test_fails_when_no_query_targets_only_the_branch(self):
        self.assert_cli_fails("org/repo", "master", "no Tide query without an author restriction targets only 'master'")
        self.assert_cli_fails("org/missing", "main", "sharded Prow configuration not found")

    def test_fails_when_only_author_restricted_queries_target_the_branch(self):
        self.write_shard(SHARD.split("  - includedBranches:\n", 1)[0])
        self.assert_cli_fails("org/repo", "main", "no Tide query without an author restriction targets only 'main'")

    def test_rejects_queries_inheriting_branch_filters_from_presets(self):
        (self.config_dir / "_config.yaml").write_text(
            "tide:\n  query_presets:\n  - includedBranches:\n    - main\n    - master\n    name: branches\n"
            "  - missingLabels:\n    - do-not-merge/hold\n    name: blockers\n", encoding="utf-8")
        self.write_shard(SHARD.replace("    missingLabels:\n    - do-not-merge/hold\n",
                                       "    presets:\n    - blockers\n    - branches\n"))
        self.assert_cli_fails("org/repo", "main", "uses presets that set branch filters")
        self.write_shard(SHARD.replace("    missingLabels:\n    - do-not-merge/hold\n", "    presets:\n    - blockers\n"))
        self.assertEqual(exemption.exempt_branch(self.config_dir, "org/repo", "main"), 2)


class FreezeLifecycleTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.enable_steps = freeze_steps("acknowledge-critical-fixes-only")
        cls.disable_steps = freeze_steps("revert-acknowledge-critical-fixes-only")
        # The repository list is regenerated from a payload for every freeze;
        # guard the exempt and control repositories regardless of its content.
        guarded = {line.strip() for line in GUARDED_REPOS.read_text(encoding="utf-8").splitlines()}
        guarded |= {EXEMPT_REPO, CONTROL_REPO}
        exempt_shard = (CONFIG_DIR / EXEMPT_REPO / "_prowconfig.yaml").read_text(encoding="utf-8")
        workdir = Path(tempfile.mkdtemp())
        try:
            states = {}
            for name, exempt in (("exempt", True), ("unexempted", False)):
                config_dir = workdir / name
                shutil.copytree(CONFIG_DIR, config_dir)
                control = config_dir / CONTROL_REPO / "_prowconfig.yaml"
                control.parent.mkdir(parents=True)
                control.write_text(exempt_shard.replace(EXEMPT_REPO, CONTROL_REPO), encoding="utf-8")
                states[name] = []
                for steps in (cls.disable_steps, cls.enable_steps, cls.disable_steps, cls.enable_steps):
                    run_steps(config_dir, steps, guarded, exempt)
                    states[name].append(snapshot(config_dir))
        finally:
            shutil.rmtree(workdir)
        cls.disabled, cls.enabled, cls.disabled_again, cls.reenabled = states["exempt"]
        cls.unexempted = states["unexempted"][1]
        cls.checked_in = snapshot(CONFIG_DIR)
        development = [q for q in repo_queries(cls.enabled, EXEMPT_REPO) if DEVELOPMENT_PRESET in q.get("presets", [])]
        cls.development = resolve(cls.enabled, development[0])
        cls.required = cls.development["labels"] - {LABEL}

    def test_enable_target_exempts_after_every_label_source(self):
        steps = self.enable_steps
        exempt = steps.index(("exempt", EXEMPT_REPO, EXEMPT_BRANCH))
        sources = [i for i, step in enumerate(steps) if step == ("lifecycle", ENABLE) or step[:2] == ("preset", "apply")]
        self.assertTrue(sources)
        self.assertGreater(exempt, max(sources))
        self.assertLess(exempt, steps.index(("prow-config",)))
        self.assertIn(("lifecycle", DISABLE), self.disable_steps)

    def test_reapplication_is_stable(self):
        self.assertEqual(self.reenabled, self.enabled)
        self.assertEqual(self.disabled_again, self.disabled)

    def test_checked_in_exempt_repo_config_is_a_fixed_point(self):
        shard = f"{EXEMPT_REPO}/_prowconfig.yaml"
        for state in (self.disabled, self.enabled):
            self.assertEqual(state["shards"][shard], self.checked_in["shards"][shard])

    def test_exemption_changes_only_main_only_queries_of_the_exempt_repo(self):
        shard = f"{EXEMPT_REPO}/_prowconfig.yaml"
        self.assertEqual(self.enabled["presets"], self.unexempted["presets"])
        for name, data in self.unexempted["shards"].items():
            if name != shard:
                self.assertEqual(self.enabled["shards"][name], data, name)
        expected = [q for q in exempt_queries(self.unexempted) if LABEL in q["labels"]]
        self.assertTrue(expected)
        changed = 0
        for exempted, original in zip(repo_queries(self.enabled, EXEMPT_REPO), repo_queries(self.unexempted, EXEMPT_REPO)):
            if exempted != original:
                changed += 1
                self.assertEqual(original.get("includedBranches"), [EXEMPT_BRANCH])
                self.assertEqual(exempted, {**original, "labels": [l for l in original["labels"] if l != LABEL]})
        self.assertEqual(changed, len(expected))

    def test_exempt_query_matches_development_policy_without_acknowledgement(self):
        self.assertIn(LABEL, self.development["labels"])
        self.assertIn(EXEMPT_BRANCH, self.development["includedBranches"])
        general = [resolve(self.enabled, q) for q in exempt_queries(self.enabled) if "author" not in q]
        self.assertIn({**self.development, "labels": self.required, "includedBranches": {EXEMPT_BRANCH}}, general)

    def test_exempt_branch_keeps_other_requirements_while_enabled(self):
        self.assertTrue(mergeable(self.enabled, EXEMPT_REPO, EXEMPT_BRANCH, self.required))
        for label in self.required:
            self.assertFalse(mergeable(self.enabled, EXEMPT_REPO, EXEMPT_BRANCH, self.required - {label}), label)
        for blocker in self.development["missingLabels"]:
            self.assertFalse(mergeable(self.enabled, EXEMPT_REPO, EXEMPT_BRANCH, self.required | {blocker}), blocker)
        for query in exempt_queries(self.enabled):
            if "author" not in query:
                continue
            required = resolve(self.enabled, query)["labels"]
            self.assertNotIn(LABEL, required)
            self.assertTrue(mergeable(self.enabled, EXEMPT_REPO, EXEMPT_BRANCH, required, query["author"]))
            for label in required:
                self.assertFalse(mergeable(self.enabled, EXEMPT_REPO, EXEMPT_BRANCH, required - {label}, query["author"]))
            if not self.required <= required:
                self.assertFalse(mergeable(self.enabled, EXEMPT_REPO, EXEMPT_BRANCH, required), query["author"])

    def test_non_exempt_controls_require_acknowledgement_while_enabled(self):
        for repo, branch in ((EXEMPT_REPO, "master"), (CONTROL_REPO, EXEMPT_BRANCH)):
            self.assertFalse(mergeable(self.enabled, repo, branch, self.required), (repo, branch))
            self.assertTrue(mergeable(self.enabled, repo, branch, self.required | {LABEL}), (repo, branch))

    def test_disabled_freeze_requires_no_acknowledgement(self):
        for repo, branch in ((EXEMPT_REPO, EXEMPT_BRANCH), (EXEMPT_REPO, "master"), (CONTROL_REPO, EXEMPT_BRANCH)):
            self.assertTrue(mergeable(self.disabled, repo, branch, self.required), (repo, branch))
        for query in exempt_queries(self.disabled):
            if "author" in query:
                required = resolve(self.disabled, query)["labels"]
                self.assertTrue(mergeable(self.disabled, EXEMPT_REPO, EXEMPT_BRANCH, required, query["author"]))


if __name__ == "__main__":
    unittest.main()
