#!/usr/bin/env python3
"""Check the Prow step names used to hand off NVIDIA operator YAML."""

import re
import sys
from pathlib import Path

import yaml


REGISTRY = Path("ci-operator/step-registry")
NVIDIA_CONFIG = Path("ci-operator/config/rh-ecosystem-edge/nvidia-ci")
GATHER = "gather-operator-yaml"
STEP_EXPORT = re.compile(r"^[ \t]*export[ \t]+OPERATOR_YAML_STEP=(\S+)", re.MULTILINE)


def load_yaml(path):
    """Load a ci-operator YAML file."""
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def step_commands(steps, registry_files):
    """Yield the alias and command text from literal steps, refs, and chains."""
    for step in steps:
        if "chain" in step:
            path = registry_files[f"{step['chain']}-chain.yaml"]
            yield from step_commands(load_yaml(path)["chain"]["steps"], registry_files)
        elif "ref" in step:
            path = registry_files[f"{step['ref']}-ref.yaml"]
            ref = load_yaml(path)["ref"]
            yield ref["as"], (path.parent / ref["commands"]).read_text(encoding="utf-8")
        else:
            yield step["as"], step["commands"]


def check_steps(steps, registry_files):
    """Report differences between resolved producer aliases and their handoff names."""
    expected = steps.get("env", {}).get("OPERATOR_YAML_STEPS", "").split()
    gather = any(step.get("ref") == GATHER for step in steps.get("post", []))
    if not gather:
        return

    producers = []
    for alias, commands in step_commands(steps.get("pre", []) + steps.get("test", []), registry_files):
        exported = [name.strip("\"'") for name in STEP_EXPORT.findall(commands)]
        if not exported:
            continue
        producers.append(alias)
        if exported != [alias]:
            yield f"{alias} exports OPERATOR_YAML_STEP={', '.join(exported)}, expected {alias}"

    if not producers or sorted(expected) != sorted(producers):
        yield f"OPERATOR_YAML_STEPS lists {expected}, resolved producers are {producers}"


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
