#!/usr/bin/env python3
"""Add or remove a required label in a Tide query preset."""

import argparse
from pathlib import Path
from textwrap import indent

import yaml


def mapping_value(node, name):
    """Find a value in a YAML mapping while retaining its source location."""
    if not isinstance(node, yaml.MappingNode):
        return None
    return next((value for key, value in node.value if key.value == name), None)


def update_preset(config_path, preset_name, label, apply):
    """Update a preset while preserving the surrounding Prow YAML formatting."""
    source = config_path.read_text(encoding="utf-8")
    tide = mapping_value(yaml.compose(source, Loader=yaml.SafeLoader), "tide")
    presets = mapping_value(tide, "query_presets")
    for preset_node in presets.value if presets else ():
        name = mapping_value(preset_node, "name")
        if name is not None and name.value == preset_name:
            break
    else:
        raise ValueError(f"Tide query preset {preset_name!r} not found in {config_path}")

    # Prow's YAML emitter quotes some values differently from PyYAML.
    # Limit serialization to the selected preset to preserve those values' formatting.
    lines = source.splitlines(keepends=True)
    start = preset_node.start_mark.line
    end = preset_node.end_mark.line
    if preset_node.end_mark.index == len(source):
        end = len(lines)
    (preset,) = yaml.safe_load("".join(lines[start:end]))

    labels = preset.get("labels", [])
    if labels.count(label) == int(apply):
        return
    labels = [existing for existing in labels if existing != label]
    if apply:
        labels.append(label)
    if labels:
        preset["labels"] = sorted(labels)
    else:
        del preset["labels"]

    rendered = yaml.safe_dump([preset], sort_keys=True, default_flow_style=False, indent=2)
    lines[start:end] = [indent(rendered, " " * presets.start_mark.column)]
    config_path.write_text("".join(lines), encoding="utf-8")


def main():
    """Update the main Prow configuration from the command line."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("apply", "revert"))
    parser.add_argument("preset")
    parser.add_argument("label")
    args = parser.parse_args()

    config_path = Path(__file__).resolve().parents[1] / "core-services/prow/02_config/_config.yaml"
    try:
        update_preset(config_path, args.preset, args.label, args.action == "apply")
    except ValueError as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
