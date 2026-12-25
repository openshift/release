#!/usr/bin/env python3
"""Resolve eval configuration and the harness revision through the harness's own APIs."""

import argparse
import importlib
import json
import re
import urllib.error
import urllib.request
import warnings
from dataclasses import dataclass
from pathlib import Path
import sys
from typing import Optional

try:
    from .eval_plan import EvalError, relative_path, repo_directory, repo_file, validate_eval_name, validate_thresholds
except ImportError:
    from eval_plan import EvalError, relative_path, repo_directory, repo_file, validate_eval_name, validate_thresholds


HARNESS_URL = "https://github.com/fullsend-ai/agent-eval-harness.git"
# The public GitHub releases API for HARNESS_URL's repository. The endpoint
# needs no token; GITHUB_TOKEN is attached when the environment provides one
# only to lift shared-IP rate limits.
HARNESS_LATEST_RELEASE = "https://api.github.com/repos/fullsend-ai/agent-eval-harness/releases/latest"
# Set to an exact release tag to stop following the latest release, e.g. to
# bisect a harness regression; empty or unset means latest.
REVISION_OVERRIDE = "EVAL_HARNESS_REVISION"
RELEASE_TAG = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?")
RESULT_SCHEMA_VERSION = 3


def validate_harness_revision(revision):
    """Accept only a release tag, never a moving branch or a bare commit.

    The value reaches git clone --branch and rev-parse arguments, so anything
    that is not exactly a release tag is rejected outright.
    """
    if RELEASE_TAG.fullmatch(revision):
        return revision
    raise EvalError(f"harness revision must be a release tag like v1.62.0, "
                    f"never a branch or commit SHA: {revision!r}")


def expected_commit_ref(revision):
    """The ref naming the pinned commit: the release tag's commit."""
    return f"refs/tags/{revision}^{{commit}}"


def latest_release_tag(document):
    """Validate a GitHub releases/latest document and return its tag name."""
    tag = document.get("tag_name") if isinstance(document, dict) else None
    if not isinstance(tag, str) or not RELEASE_TAG.fullmatch(tag):
        raise EvalError(f"{HARNESS_LATEST_RELEASE} returned an unusable release tag: {tag!r}")
    return tag


def resolve_latest_release(env, timeout):
    """Ask the public GitHub releases API for the latest published release tag."""
    headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
               "User-Agent": "openshift-release-manifest-eval-runner"}
    token = env.get("GITHUB_TOKEN", "").strip()
    if token:  # The endpoint is public; the token only lifts rate limits.
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(HARNESS_LATEST_RELEASE, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            document = json.load(response)
    except (urllib.error.URLError, OSError, ValueError) as error:
        raise EvalError(f"cannot resolve the latest harness release from "
                        f"{HARNESS_LATEST_RELEASE}: {type(error).__name__}: {error}") from error
    return latest_release_tag(document)


def resolve_harness_revision(env, timeout):
    """Return the revision this run uses and where it came from.

    REVISION_OVERRIDE pins an exact release tag when set (bisecting a
    harness regression); otherwise the latest published release is resolved,
    so the step never runs the moving main branch, which may be broken.
    """
    override = env.get(REVISION_OVERRIDE, "").strip()
    if override:
        return validate_harness_revision(override), f"{REVISION_OVERRIDE} override"
    return resolve_latest_release(env, timeout), "latest release"


@dataclass(frozen=True)
class ResolvedConfig:  # pylint: disable=too-many-instance-attributes
    """The minimal resolved runner settings and structured harness config."""

    config: str
    model: str
    eval_name: str
    settings: dict
    dataset_path: Optional[str]
    config_chain: tuple
    skill: Optional[str]
    harness_config: object
    warnings: tuple = ()

    def as_dict(self):
        """Return the versioned bridge contract without dataclass internals."""
        return {
            "schema_version": RESULT_SCHEMA_VERSION,
            "config": self.config,
            "model": self.model,
            "eval_name": self.eval_name,
            "settings": self.settings,
            "dataset_path": self.dataset_path,
            "config_chain": list(self.config_chain),
            "skill": self.skill,
            "warnings": list(self.warnings),
        }


def _import_harness_config(harness):
    """Import the config API from this checkout, never a consumer's package."""
    root = Path(harness).resolve()
    module_path = root / "agent_eval" / "config.py"
    if not module_path.is_file():
        raise EvalError(f"harness checkout does not contain {module_path.relative_to(root)}")

    # A caller may have imported a consumer-local package already. Remove only
    # foreign agent_eval modules so sys.path precedence also applies to the
    # import cache, not just to future module lookups.
    for name in list(sys.modules):
        if name == "agent_eval" or name.startswith("agent_eval."):
            module = sys.modules[name]
            location = getattr(module, "__file__", None)
            if not location or not Path(location).resolve().is_relative_to(root):
                del sys.modules[name]
    root_string = str(root)
    sys.path[:] = [item for item in sys.path if item and Path(item).resolve() != root]
    sys.path.insert(0, root_string)
    try:
        config_module = importlib.import_module("agent_eval.config")
    except (ImportError, OSError) as error:
        raise EvalError(f"cannot import agent_eval.config from {root}: {error}") from error
    imported_path = Path(config_module.__file__).resolve()
    if not imported_path.is_relative_to(root):
        raise EvalError(f"agent_eval.config was imported from outside the supplied harness: {imported_path}")
    if not callable(getattr(config_module, "load_raw", None)):
        raise EvalError("pinned harness agent_eval.config is missing load_raw()")
    eval_config = getattr(config_module, "EvalConfig", None)
    if eval_config is None or not callable(getattr(eval_config, "from_yaml", None)):
        raise EvalError("pinned harness agent_eval.config is missing EvalConfig.from_yaml()")
    return config_module


def _normalize_chain(repo, config_path, chain):
    if not isinstance(chain, (list, tuple)) or not chain:
        raise EvalError("harness load_raw() returned an empty or invalid config chain")
    normalized = []
    resolved_paths = []
    for item in chain:
        if not isinstance(item, str) or not item:
            raise EvalError("harness config chain entries must be nonempty path strings")
        path = Path(item)
        if not path.is_absolute():
            raise EvalError(f"harness config chain entry is not absolute: {item!r}")
        path = path.resolve()
        if not path.is_relative_to(repo) or not path.is_file():
            raise EvalError(f"inherited config must resolve to an existing file inside the repository: {item}")
        resolved_paths.append(path)
        normalized.append(path.relative_to(repo).as_posix())
    if len(set(resolved_paths)) != len(resolved_paths):
        raise EvalError("harness returned a config chain with repeated files")
    if resolved_paths[-1] != config_path:
        raise EvalError("harness config chain does not end at the selected overlay config")
    return tuple(normalized)


def _resolve_skill(identity, harness_config):
    """The skill the harness records as run_result.json eval_params.skill.

    That is the value without a --skill override; None for prompt and
    multi-step configs, which run no single skill.
    """
    resolver = getattr(harness_config, "resolve_skill", None)
    if not callable(resolver):
        raise EvalError(f"{identity}: pinned harness EvalConfig is missing resolve_skill()")
    try:
        skill = resolver()
    except Exception as error:
        raise EvalError(f"{identity}: harness resolve_skill() failed: {type(error).__name__}: {error}") from error
    if skill is not None and (not isinstance(skill, str) or not skill.strip()):
        raise EvalError(f"{identity}: harness resolve_skill() must return a nonempty string or None")
    return skill


def _warning_text(warning):
    """A stable one-line label for a captured warning, safe to encode as UTF-8."""
    text = f"{warning.category.__name__}: {warning.message}"
    return text.encode("utf-8", "backslashreplace").decode("utf-8")


def _load_harness_config(harness_config_module, config_path):
    """Run EvalConfig.from_yaml() and return its config and the warnings it emitted.

    Every warning is recorded, such as a DeprecationWarning for a renamed key
    that the default filters would hide, so the runner can surface it. Each is
    still written to stderr, which the runner keeps as config-resolution.log,
    even when from_yaml() raises. Warnings never fail resolution.
    """
    captured = []
    try:
        with warnings.catch_warnings(record=True) as captured:
            warnings.simplefilter("always")
            harness_config = harness_config_module.EvalConfig.from_yaml(config_path)
    finally:
        for warning in captured:
            warnings.showwarning(warning.message, warning.category, warning.filename, warning.lineno,
                                 file=sys.stderr, line=warning.line)
    return harness_config, tuple(dict.fromkeys(_warning_text(warning) for warning in captured))


def resolve_config(harness, repo, config):
    """Resolve and validate one original config path using the harness APIs."""
    repo = Path(repo).resolve()
    config_value = Path(config)
    if config_value.is_absolute():
        config_path = config_value.resolve()
        if not config_path.is_relative_to(repo):
            raise EvalError(f"config must be inside the repository: {config}")
        identity = config_path.relative_to(repo).as_posix()
    else:
        identity = relative_path(config_value.as_posix(), "config")
        config_path = repo_file(repo, identity, "config")
    config_path = repo_file(repo, identity, "config")

    harness_config_module = _import_harness_config(harness)
    try:
        merged, chain = harness_config_module.load_raw(config_path)
    except Exception as error:  # harness exceptions need the selected config context
        raise EvalError(f"{identity}: harness load_raw() failed: {type(error).__name__}: {error}") from error
    if not isinstance(merged, dict):
        raise EvalError(f"{identity}: harness load_raw() did not return a mapping")

    # Keep release's structural guard on the merged value. In particular,
    # explicit null must not become the no-threshold default.
    validate_thresholds(merged.get("thresholds", {}))
    try:
        harness_config, config_warnings = _load_harness_config(harness_config_module, config_path)
    except Exception as error:  # the harness owns structured eval validation
        raise EvalError(f"{identity}: EvalConfig.from_yaml() failed: {type(error).__name__}: {error}") from error

    models = getattr(harness_config, "models", None)
    model = getattr(models, "skill", None)
    if not isinstance(model, str) or not model.strip():
        raise EvalError(f"{identity}: models.skill is required; EVAL_MODEL is ignored")
    thresholds = validate_thresholds(getattr(harness_config, "thresholds", None))
    # The harness scores, reports, and preflights a run under
    # AGENT_EVAL_RUNS_DIR/<eval_name>/<run_id>; the runner must look there, not
    # at a directory derived from the config name or the orchestrator's guess.
    namer = getattr(harness_config, "eval_name", None)
    if not callable(namer):
        raise EvalError(f"{identity}: pinned harness EvalConfig is missing eval_name()")
    try:
        eval_name = namer()
    except Exception as error:
        raise EvalError(f"{identity}: harness eval_name() failed: {type(error).__name__}: {error}") from error
    eval_name = validate_eval_name(eval_name, f"{identity}: harness eval_name()")
    config_chain = _normalize_chain(repo, config_path, chain)
    skill = _resolve_skill(identity, harness_config)

    dataset = getattr(harness_config, "dataset", None)
    dataset_value = getattr(dataset, "path", None)
    if dataset_value in (None, ""):
        dataset_path = None
    elif not isinstance(dataset_value, str):
        raise EvalError(f"{identity}: harness dataset.path must be a string")
    else:
        resolver = getattr(harness_config, "resolve_path", None)
        if not callable(resolver):
            raise EvalError(f"{identity}: pinned harness EvalConfig is missing resolve_path()")
        try:
            dataset_path = str(resolver(dataset_value).resolve())
        except Exception as error:
            raise EvalError(f"{identity}: harness could not resolve dataset.path: {error}") from error

    resolved = ResolvedConfig(identity, model, eval_name, {"thresholds": thresholds},
                              dataset_path, config_chain, skill, harness_config, config_warnings)
    try:
        encoded = json.dumps(resolved.as_dict(), ensure_ascii=False, allow_nan=False)
        if json.loads(encoded) != resolved.as_dict():
            raise ValueError("JSON encoding would change resolved settings")
    except (TypeError, ValueError) as error:
        raise EvalError(f"{identity}: resolved settings are not JSON-safe: {error}") from error
    return resolved


def validate_resolution_result(document, repo, config, eval_cases_dir=""):
    """Validate the child's result file before it enters an eval plan."""
    required = {"schema_version", "config", "model", "eval_name", "settings", "dataset_path", "config_chain",
                "skill"}
    # warnings is optional: a result without it has no warnings.
    if not isinstance(document, dict) or set(document) not in (required, required | {"warnings"}):
        raise EvalError("config resolver returned an incompatible result schema")
    version = document["schema_version"]
    if not isinstance(version, int) or isinstance(version, bool) or version != RESULT_SCHEMA_VERSION:
        raise EvalError(f"config resolver returned unsupported schema_version: {version!r}")
    if document["config"] != config:
        raise EvalError(f"config resolver identity mismatch: expected {config!r}, got {document['config']!r}")
    model = document["model"]
    if not isinstance(model, str) or not model.strip():
        raise EvalError("config resolver returned an empty or invalid model")
    eval_name = validate_eval_name(document["eval_name"], "config resolver eval_name")
    settings = document["settings"]
    if not isinstance(settings, dict) or set(settings) != {"thresholds"}:
        raise EvalError("config resolver returned invalid settings")
    thresholds = validate_thresholds(settings["thresholds"])

    chain = document["config_chain"]
    if not isinstance(chain, list) or not chain:
        raise EvalError("config resolver returned an empty or invalid config_chain")
    resolved_chain = []
    for item in chain:
        relative_path(item, "config_chain")
        resolved_chain.append(repo_file(repo, item, "config_chain"))
    if len(set(resolved_chain)) != len(resolved_chain):
        raise EvalError("config resolver returned a config_chain with repeated files")
    expected_config = repo_file(repo, config, "config")
    if resolved_chain[-1] != expected_config:
        raise EvalError("config resolver returned a config_chain that does not end at the selected config")

    dataset_path = document["dataset_path"]
    if dataset_path is not None and (
            not isinstance(dataset_path, str) or not dataset_path or not Path(dataset_path).is_absolute()):
        raise EvalError("config resolver returned an invalid dataset_path")
    if eval_cases_dir:
        cases_path = repo_directory(repo, eval_cases_dir, "eval_cases_dir").resolve()
        resolved_dataset = Path(dataset_path).resolve() if dataset_path is not None else None
        if resolved_dataset != cases_path:
            raise EvalError(f"{config}: eval_cases_dir must point to the same directory "
                            "as the harness-resolved dataset.path")
    skill = document["skill"]
    if skill is not None and (not isinstance(skill, str) or not skill.strip()):
        raise EvalError("config resolver returned an invalid skill")
    config_warnings = document.get("warnings", [])
    if not isinstance(config_warnings, list) or not all(isinstance(item, str) for item in config_warnings):
        raise EvalError("config resolver returned invalid warnings")
    return {"model": model, "eval_name": eval_name, "settings": {"thresholds": thresholds},
            "dataset_path": dataset_path, "config_chain": tuple(chain), "skill": skill,
            "warnings": list(config_warnings)}


def _write_result(destination, document):
    path = Path(destination)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(document, ensure_ascii=False, allow_nan=False,
                                    indent=2) + "\n", encoding="utf-8")
    temporary.replace(path)


def main(argv=None):
    """CLI used by the bounded runner child; diagnostics remain on stderr."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--harness", type=Path, required=True)
    parser.add_argument("--repo", type=Path, required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--result", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        resolved = resolve_config(args.harness, args.repo, args.config)
        _write_result(args.result, resolved.as_dict())
    except Exception as error:  # pylint: disable=broad-exception-caught
        # Harness imports and validation may raise implementation-specific errors.
        print(f"configuration resolution failed: {type(error).__name__}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
