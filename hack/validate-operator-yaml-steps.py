#!/usr/bin/env python3
"""Check the Prow step names used to hand off NVIDIA operator YAML."""

import re
import sys
from pathlib import Path

import yaml


REGISTRY = Path("ci-operator/step-registry")
NVIDIA_CONFIG = Path("ci-operator/config/rh-ecosystem-edge/nvidia-ci")
GATHER = "gather-operator-yaml"


def load_yaml(path):
    """Load a ci-operator YAML file."""
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def expand_chains(steps, registry_files):
    """Yield the steps in a phase with chains expanded in place."""
    for step in steps:
        if "chain" in step:
            path = registry_files[f"{step['chain']}-chain.yaml"]
            yield from expand_chains(load_yaml(path)["chain"]["steps"], registry_files)
        else:
            yield step


def step_commands(steps, registry_files):
    """Yield the alias and command text from literal steps and refs."""
    for step in expand_chains(steps, registry_files):
        if "ref" in step:
            path = registry_files[f"{step['ref']}-ref.yaml"]
            ref = load_yaml(path)["ref"]
            yield ref["as"], (path.parent / ref["commands"]).read_text(encoding="utf-8")
        else:
            yield step["as"], step["commands"]


def exported_values(commands, name):
    """Read literal exports from a step's commands."""
    pattern = rf"^[ \t]*export[ \t]+{name}=(\S+)"
    return [value.strip("\"'") for value in re.findall(pattern, commands, re.MULTILINE)]


def producer_steps(steps, registry_files):
    """Yield producers, their handoff names, and whether they publish the archive."""
    commands_by_step = step_commands(steps.get("pre", []) + steps.get("test", []), registry_files)
    for alias, commands in commands_by_step:
        names = exported_values(commands, "OPERATOR_YAML_STEP")
        if names:
            archive_here = exported_values(commands, "OPERATOR_YAML_ARCHIVE_IN_STEP") == ["true"]
            yield alias, names, archive_here


def check_steps(steps, registry_files):
    """Validate handoff names and how the workflow publishes its archive."""
    env = steps.get("env", {})
    post = expand_chains(steps.get("post", []), registry_files)
    gathers = any(step.get("ref") == GATHER for step in post)
    if not gathers and "workflow" in steps:
        return  # The referenced workflow is checked separately.

    producers = []
    archives_in_step = []
    for alias, exported, archive_here in producer_steps(steps, registry_files):
        producers.append(alias)
        if archive_here:
            archives_in_step.append(alias)
        if exported != [alias]:
            yield f"{alias} exports OPERATOR_YAML_STEP={', '.join(exported)}, expected {alias}"

    if archives_in_step:
        if archives_in_step != producers or len(producers) != 1 or gathers or "OPERATOR_YAML_STEPS" in env:
            yield "OPERATOR_YAML_ARCHIVE_IN_STEP requires one producer without a separate gather step"
        return
    if not gathers:
        if producers or "OPERATOR_YAML_STEPS" in env:
            yield f"operator YAML producers require the {GATHER} post step"
        return

    expected = env.get("OPERATOR_YAML_STEPS", "").split()
    if not producers or sorted(expected) != sorted(producers):
        yield f"OPERATOR_YAML_STEPS lists {expected}, resolved producers are {producers}"
    if steps.get("allow_best_effort_post_steps") is not True:
        yield f"{GATHER} requires allow_best_effort_post_steps"


def configurations():
    """Find operator workflows and inline nvidia-ci jobs to check."""
    for directory in ("nno", "nvidia-gpu-operator"):
        for path in sorted((REGISTRY / directory).rglob("*-workflow.yaml")):
            workflow = load_yaml(path)["workflow"]
            yield path, workflow["as"], workflow["steps"]

    for path in sorted(NVIDIA_CONFIG.glob("*.yaml")):
        for test in load_yaml(path).get("tests", []):
            if "steps" in test:
                yield path, test["as"], test["steps"]


def main():
    """Check all relevant workflow and job definitions in the release checkout."""
    registry_files = {
        path.name: path
        for suffix in ("*-ref.yaml", "*-chain.yaml")
        for path in REGISTRY.rglob(suffix)
    }
    errors = [
        f"{path} ({name}): {error}"
        for path, name, steps in configurations()
        for error in check_steps(steps, registry_files)
    ]
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
