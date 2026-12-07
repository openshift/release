"""standalone-ha: weekly AWS periodics and a master presubmit, rendered from a
scenario template, no cluster."""

from typing import Any

import pytest
from generate import (
    GENERATOR_DIR,
    SCENARIO_AS_BY_TEST,
    SCENARIO_KIND_BY_TEST,
    build_config,
    expand_cells,
)

TEST = "standalone-ha"


def _matrix(layout: str = "variant", branch: str = "redhat-3.18", **job: Any) -> dict[str, Any]:
    job = {"cron": "weekly", "clouds": ["aws"], "ocp": ["4.22"], "test": TEST,
           "variant": "aws-standalone-ha", **job}
    return {
        "global_defaults": {"repo": "quay/quay"},
        "quay": [{"branch": branch, "layout": layout, "jobs": [job]}],
    }


def test_standalone_ha_renders_the_weekly_periodic() -> None:
    [cell] = expand_cells(_matrix())
    assert cell.filename == "quay-quay-redhat-3.18__aws-standalone-ha.yaml"
    config = build_config(cell, GENERATOR_DIR / "templates")
    [test] = config["tests"]
    # Prow names it periodic-ci-quay-quay-redhat-3.18-aws-standalone-ha-e2e.
    assert test["as"] == "e2e"
    assert test["cron"] == "@weekly"
    assert test["steps"] == {
        "cluster_profile": "aws-quay-qe",
        "env": {
            "QUAY_INDEX_IMAGE_REPO": "quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc",
            "QUAY_INDEX_IMAGE_TAG": "quay-3.18__v4.22__quay-rhel9-operator",
        },
        "workflow": "quay-standalone-aws-ha",
    }
    assert [item["to"] for item in config["images"]["items"]] == ["quay-playwright-runner"]
    assert config["releases"]["latest"]["release"]["channel"] == "stable"
    assert config["zz_generated_metadata"]["variant"] == "aws-standalone-ha"
    rendered = str(config)
    assert "ipi-" not in rendered
    assert "QUAY_OPERATOR" not in rendered


def test_standalone_ha_renders_the_master_presubmit() -> None:
    # The second master entry in matrix.yaml.in: branch env supplies the FBC
    # pin master cannot derive and switches Playwright to the PR-built runner.
    matrix = {
        "global_defaults": {"repo": "quay/quay"},
        "quay": [
            {
                "branch": "master",
                "env": {
                    "QUAY_INDEX_IMAGE_REPO": "quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc",
                    "QUAY_INDEX_IMAGE_TAG": "quay-3.18__v4.22__quay-rhel9-operator",
                    "PLAYWRIGHT_USE_IMAGE_TESTS": "true",
                },
                "jobs": [
                    {
                        "kind": "presubmit",
                        "clouds": ["aws"],
                        "ocp": ["4.22"],
                        "test": TEST,
                        "variant": "aws-standalone-ha",
                        "always_run": False,
                        "optional": True,
                        "pipeline_run_if_changed": "^web/(?:Containerfile\\.playwright|playwright(?:\\.config\\.ts|/.*))$",
                    }
                ],
            }
        ],
    }
    [cell] = expand_cells(matrix)
    assert cell.filename == "quay-quay-master__aws-standalone-ha.yaml"
    config = build_config(cell, GENERATOR_DIR / "templates")
    [test] = config["tests"]
    # Prow names it pull-ci-quay-quay-master-aws-standalone-ha-e2e.
    assert test["as"] == "e2e"
    assert "cron" not in test
    assert test["optional"] is True
    assert test["always_run"] is False
    assert test["pipeline_run_if_changed"].startswith("^web/")
    assert test["steps"]["workflow"] == "quay-standalone-aws-ha"
    # No quay_version on master: the FBC pin comes from branch env, not the
    # template, and PLAYWRIGHT_USE_IMAGE_TESTS rides along in the same env.
    assert test["steps"]["env"] == {
        "QUAY_INDEX_IMAGE_REPO": "quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc",
        "QUAY_INDEX_IMAGE_TAG": "quay-3.18__v4.22__quay-rhel9-operator",
        "PLAYWRIGHT_USE_IMAGE_TESTS": "true",
    }
    assert "reporter_config" not in test


def test_standalone_ha_ocp_channel_candidate() -> None:
    # OCP 5.0 has no stable channel yet; the scenario template must honor it.
    [cell] = expand_cells(_matrix(branch="redhat-5.0", ocp=["5.0"], ocp_channel="candidate"))
    config = build_config(cell, GENERATOR_DIR / "templates")
    assert config["releases"]["latest"]["release"]["channel"] == "candidate"
    assert config["base_images"]["upi-installer"]["name"] == "5.0"
    env = config["tests"][0]["steps"]["env"]
    assert env["QUAY_INDEX_IMAGE_TAG"] == "quay-5.0__v5.0__quay-rhel9-operator"
    # Mirrors _e2e-install.defaults.j2: the robot API token endpoints answer
    # 405 unless FEATURE_ROBOT_API_TOKENS is on, and it defaults to off.
    assert env["QUAY_STANDALONE_EXTRA_CONFIG"] == '{"FEATURE_ROBOT_API_TOKENS": true}'


def test_standalone_ha_no_extra_config_before_quay_5() -> None:
    [cell] = expand_cells(_matrix())
    config = build_config(cell, GENERATOR_DIR / "templates")
    assert "QUAY_STANDALONE_EXTRA_CONFIG" not in config["tests"][0]["steps"]["env"]


def test_standalone_ha_derives_the_fbc_tag_per_version() -> None:
    [cell] = expand_cells(_matrix(branch="redhat-3.16", ocp=["4.21"]))
    config = build_config(cell, GENERATOR_DIR / "templates")
    env = config["tests"][0]["steps"]["env"]
    assert env["QUAY_INDEX_IMAGE_TAG"] == "quay-3.16__v4.21__quay-rhel9-operator"
    # No rhel-9-release-golang image exists for 4.21; the build root reuses 4.22.
    assert config["build_root"]["image_stream_tag"]["tag"].endswith("openshift-4.22")


@pytest.mark.parametrize(
    ("matrix", "match"),
    [
        (_matrix(kind="presubmit", cron="weekly"), "presubmit job must not set cron"),
        (_matrix(clouds=["gcp"]), "supports only clouds: \\[aws\\]"),
        (_matrix(storage="s3"), "does not support storage"),
        (_matrix(dualstack=True), "does not support dualstack"),
        (_matrix(arches=["arm64"]), "does not support arches"),
        (_matrix(source="nightly"), "does not support source"),
        (_matrix(layout="base"), "requires layout: variant"),
        (_matrix(variant="Standalone_HA"), "variant must be lowercase"),
    ],
)
def test_standalone_ha_rejects(matrix: dict[str, Any], match: str) -> None:
    with pytest.raises(ValueError, match=match):
        expand_cells(matrix)


def test_standalone_ha_rejects_non_amd64_default_arch() -> None:
    matrix = _matrix()
    matrix["global_defaults"]["arch"] = "arm64"
    with pytest.raises(ValueError, match="supports only arch amd64"):
        expand_cells(matrix)


def test_variant_defaults_to_derived() -> None:
    matrix = _matrix()
    del matrix["quay"][0]["jobs"][0]["variant"]
    [cell] = expand_cells(matrix)
    assert cell.variant == f"aws-ocp422-{TEST}"


def test_variant_requires_layout_variant() -> None:
    matrix = _matrix(layout="base", test="e2e-install")
    with pytest.raises(ValueError, match="variant requires layout: variant"):
        expand_cells(matrix)


def test_every_scenario_test_has_a_kind() -> None:
    assert SCENARIO_KIND_BY_TEST.keys() == SCENARIO_AS_BY_TEST.keys()
