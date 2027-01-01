#!/usr/bin/env python3
"""Exempt one branch of a repository from acknowledge-critical-fixes-only.

The acknowledge-critical-fixes-only lifecycle phase adds the label to every
inline Tide query of a guarded repository that targets main or master. Run this
script after that phase to remove the label again from the repository's queries
whose includedBranches is exactly the given branch. Queries that also target
other branches, and all other labels and fields, are left untouched.
"""

import argparse
from pathlib import Path

import yaml

LABEL = "acknowledge-critical-fixes-only"
BRANCH_FIELDS = ("includedBranches", "excludedBranches")
DEFAULT_CONFIG_DIR = Path(__file__).resolve().parents[1] / "core-services/prow/02_config"


def mapping_value(node, name):
    """Find a value in a YAML mapping while retaining its source location."""
    if not isinstance(node, yaml.MappingNode):
        return None
    return next((value for key, value in node.value if key.value == name), None)


def sequence_items(node):
    """Return the items of a YAML sequence node, or nothing for other nodes."""
    return node.value if isinstance(node, yaml.SequenceNode) else []


def branch_presets(config_dir):
    """Return the names of the Tide query presets that set branch filters."""
    config = yaml.safe_load((Path(config_dir) / "_config.yaml").read_text(encoding="utf-8"))
    presets = config.get("tide", {}).get("query_presets", [])
    return {preset["name"] for preset in presets if any(preset.get(field) for field in BRANCH_FIELDS)}


def exempt_branch(config_dir, repo, branch):
    """Remove LABEL from the repo's queries that target only branch.

    Returns the number of label entries removed. Raises ValueError when the
    exemption cannot take effect for every author, or when a matching query
    inherits branch filters from a preset and could therefore cover more
    branches than the one requested.
    """
    path = Path(config_dir) / repo / "_prowconfig.yaml"
    if not path.is_file():
        raise ValueError(f"{path}: sharded Prow configuration not found")
    source = path.read_text(encoding="utf-8")
    queries = mapping_value(mapping_value(yaml.compose(source, Loader=yaml.SafeLoader), "tide"), "queries")

    any_author = False
    filtered_presets = None
    lines_to_remove = []
    for query in sequence_items(queries):
        branches = [item.value for item in sequence_items(mapping_value(query, "includedBranches"))]
        repos = [item.value for item in sequence_items(mapping_value(query, "repos"))]
        if branches != [branch] or repos != [repo]:
            continue
        presets = {item.value for item in sequence_items(mapping_value(query, "presets"))}
        if presets and filtered_presets is None:
            filtered_presets = branch_presets(config_dir)
        if presets & (filtered_presets or set()):
            raise ValueError(f"{path}: a {branch} query uses presets that set branch filters: {sorted(presets)}")
        any_author = any_author or mapping_value(query, "author") is None
        labels = sequence_items(mapping_value(query, "labels"))
        for item in labels:
            if item.value == LABEL:
                if len(labels) == 1:
                    raise ValueError(f"{path}: refusing to remove the only required label of a query")
                lines_to_remove.append(item.start_mark.line)

    if not any_author:
        raise ValueError(f"{path}: no Tide query without an author restriction targets only {branch!r} for {repo}")

    # Edit only the affected lines to keep the determinized formatting intact.
    lines = source.splitlines(keepends=True)
    for line in sorted(lines_to_remove, reverse=True):
        if lines[line].strip() != f"- {LABEL}":
            raise ValueError(f"{path}:{line + 1}: expected a block sequence entry for {LABEL}")
        del lines[line]
    if lines_to_remove:
        path.write_text("".join(lines), encoding="utf-8")
    return len(lines_to_remove)


def main():
    """Apply the exemption from the command line."""
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("repo", help="org/repo whose sharded Prow configuration is updated")
    parser.add_argument("branch", help="the only branch a query may target to be exempted")
    parser.add_argument("--config-dir", type=Path, default=DEFAULT_CONFIG_DIR,
                        help="Prow configuration directory (default: %(default)s)")
    args = parser.parse_args()
    try:
        removed = exempt_branch(args.config_dir, args.repo, args.branch)
    except ValueError as error:
        parser.exit(1, f"{error}\n")
    print(f"Removed {LABEL} from {removed} {args.repo} {args.branch} quer{'y' if removed == 1 else 'ies'}")


if __name__ == "__main__":
    main()
