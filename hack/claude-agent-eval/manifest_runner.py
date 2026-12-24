#!/usr/bin/env python3
"""Run PR evaluations selected by the repository's manifest.

The step bundles this file with sync_commands.py because ci-operator distributes
the commands file, not sibling Python files. Only PyYAML and the stdlib are needed.
"""

import json
import os
from pathlib import Path, PurePosixPath
import shlex
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import uuid
import xml.etree.ElementTree as ET
from dataclasses import dataclass

import yaml

try:  # Package imports for repository tooling; direct imports for the CI bundle.
    from .eval_report import render_report
    from .eval_config import (HARNESS_URL, expected_commit_ref, resolve_harness_revision,
                              validate_resolution_result)
    from .eval_changes import changed_files
    from .eval_plan import EvalError, EvalPlan, artifact_name, relative_path, repo_directory, repo_file
    from .eval_plan import validate_thresholds
except ImportError:
    from eval_report import render_report
    from eval_config import (HARNESS_URL, expected_commit_ref, resolve_harness_revision,
                             validate_resolution_result)
    from eval_changes import changed_files
    from eval_plan import EvalError, EvalPlan, artifact_name, relative_path, repo_directory, repo_file
    from eval_plan import validate_thresholds


MANIFEST = "evals.yaml"
STEP_TIMEOUT = 13800  # Leave ten minutes inside the Prow step's four-hour limit.
EVAL_TIMEOUT = 12600
CONFIG_RESOLUTION_TIMEOUT = 60
SESSION_ARCHIVE = "claude-sessions.tar"  # /ci:continue-session finds claude-session*.tar*.



class Interrupted(BaseException):
    """Stop scheduling evals when Prow terminates the step."""


class UniqueKeyLoader(yaml.SafeLoader):  # pylint: disable=too-many-ancestors
    """Do not silently accept a duplicate manifest setting."""


def unique_mapping(loader, node, deep=False):
    result = {}
    for key_node, value_node in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if not isinstance(key, str) or key in result:
            raise EvalError("manifest keys must be unique strings")
        result[key] = loader.construct_object(value_node, deep=deep)
    return result


UniqueKeyLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, unique_mapping)


@dataclass(frozen=True)
class Eval:
    config: str
    run: str
    parallelism: int
    max_turns: int
    setup_script: str
    triggers: tuple
    eval_cases_dir: str = ""


def load_manifest(repo):
    try:
        with repo_file(repo, MANIFEST, "manifest").open(encoding="utf-8") as stream:
            document = yaml.load(stream, Loader=UniqueKeyLoader)
    except (OSError, yaml.YAMLError) as error:
        raise EvalError(f"cannot read {MANIFEST}: {error}") from error
    if not isinstance(document, dict) or set(document) != {"evals"}:
        raise EvalError("manifest must be a mapping containing only 'evals'")
    if not isinstance(document["evals"], list):
        raise EvalError("evals must be a list (use evals: [] for an empty manifest)")
    entries, seen = [], set()
    fields = {"config", "run", "parallelism", "max_turns", "setup_script", "triggers", "eval_cases_dir"}
    required = {"config", "run", "parallelism", "max_turns"}
    for index, entry in enumerate(document["evals"]):
        label = f"evals[{index}]"
        if not isinstance(entry, dict) or not required <= entry.keys() or entry.keys() - fields:
            raise EvalError(f"{label}: expected {sorted(required)}; optional: setup_script, triggers, eval_cases_dir")
        config = entry["config"]
        repo_file(repo, config, f"{label}.config")
        if PurePosixPath(config).suffix not in (".yaml", ".yml") or config in seen:
            raise EvalError(f"{label}.config must be a unique YAML config path")
        seen.add(config)
        if entry["run"] not in ("pr", "periodic", "manual"):
            raise EvalError(f"{label}.run must be pr, periodic, or manual")
        for field in ("parallelism", "max_turns"):
            if (not isinstance(entry[field], int) or isinstance(entry[field], bool)
                    or entry[field] <= 0):
                raise EvalError(f"{label}.{field} must be a positive integer")
        setup = entry.get("setup_script", "")
        if "setup_script" in entry:
            repo_file(repo, setup, f"{label}.setup_script")
        cases_dir = entry.get("eval_cases_dir", "")
        if "eval_cases_dir" in entry:
            repo_directory(repo, cases_dir, f"{label}.eval_cases_dir")
        triggers = entry.get("triggers", [])
        if not isinstance(triggers, list) or (entry["run"] == "pr" and not triggers):
            raise EvalError(f"{label}.triggers must be a list, nonempty for run: pr")
        for trigger in triggers:
            relative_path(trigger, f"{label}.triggers")
        entries.append(Eval(config, entry["run"], entry["parallelism"],
                            entry["max_turns"], setup, tuple(triggers), cases_dir))
    return entries


def matches_triggers(path, triggers):
    """Match literal paths and descendants, never partial path segments."""
    return any(path == trigger.rstrip("/") or path.startswith(trigger.rstrip("/") + "/")
               for trigger in triggers)


def select_evals(entries, files):
    selected = []
    for entry in entries:
        if entry.run != "pr":
            print(f"SKIP {entry.config}: run: {entry.run} is not executed in PR mode", flush=True)
            continue
        match = next((path for path in files if matches_triggers(path, entry.triggers)), None)
        if match is None:
            print(f"SKIP {entry.config}: no changed file matches triggers {entry.triggers}", flush=True)
        else:
            print(f"MATCH {entry.config}: {match!r}", flush=True)
            selected.append(entry)
    return selected


def select_cases(repo, entry, files, config_chain=()):
    """Return exact changed case IDs, or None to run the full dataset.

    This policy is deliberately separate from eval trigger matching: adding a
    case directory does not enroll new triggers. Prefer a full run whenever a
    relevant change cannot be attributed to a surviving case directory.
    """
    reason = "eval_cases_dir is not set"
    if entry.eval_cases_dir:
        prefix = entry.eval_cases_dir.rstrip("/") + "/"
        # Config/setup/manifest changes invalidate a subset even when omitted
        # from triggers. They do not independently select an otherwise skipped eval.
        controls = {MANIFEST, entry.config, entry.setup_script, *config_chain}
        relevant = [path for path in files if matches_triggers(path, entry.triggers)
                    or path.startswith(prefix) or path in controls]
        reason = "no attributable case changes"
        case_ids = set()
        for path in relevant:
            if path in controls or not path.startswith(prefix):
                reason = f"change outside individual cases: {path!r}"
                break
            case_id, separator, _ = path[len(prefix):].partition("/")
            case_path = (repo / entry.eval_cases_dir / case_id).resolve()
            if (not separator or case_id.startswith("-") or not case_path.is_dir()):
                reason = f"shared file, removed case, or ambiguous case path: {path!r}"
                break
            if not case_path.is_relative_to((repo / entry.eval_cases_dir).resolve()):
                raise EvalError(f"case directory escapes eval_cases_dir: {path!r}")
            case_ids.add(case_id)
        else:
            if case_ids:
                cases = tuple(sorted(case_ids))
                print(f"CASES {entry.config}: changed cases {cases!r}", flush=True)
                return cases
    print(f"CASES {entry.config}: full dataset ({reason})", flush=True)
    return None


def read_eval(repo, entry, harness, result_path, eval_artifacts, env, deadline):  # pylint: disable=too-many-arguments,too-many-positional-arguments
    """Resolve one config in a bounded child using the pinned harness loader."""
    time_left = deadline - time.monotonic()
    if time_left <= 0:
        raise EvalError("step time limit reached during config preflight")
    result_path.unlink(missing_ok=True)
    log = eval_artifacts / "config-resolution.log"
    helper = Path(__file__).with_name("eval_config.py")
    try:
        status = command([sys.executable, str(helper), "--harness", str(harness),
                          "--repo", str(repo), "--config", entry.config,
                          "--result", str(result_path)],
                         repo, env, log, min(CONFIG_RESOLUTION_TIMEOUT, time_left))
    except subprocess.TimeoutExpired as error:
        with log.open("ab") as output:
            output.write(f"config resolver timed out after {error.timeout} seconds\n".encode())
        raise EvalError(f"{entry.config}: config resolver timed out; see config-resolution.log") from error
    if status:
        raise EvalError(f"{entry.config}: configuration resolution failed (exit {status}); "
                        "see config-resolution.log")
    try:
        document = json.loads(result_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        with log.open("ab") as output:
            output.write(f"invalid resolver result: {error}\n".encode())
        raise EvalError(f"{entry.config}: missing or malformed config resolver result: {error}; "
                        "see config-resolution.log") from error
    try:
        return validate_resolution_result(document, repo, entry.config, entry.eval_cases_dir)
    except EvalError as error:
        with log.open("ab") as output:
            output.write(f"parent validation failed: {error}\n".encode())
        raise


def command(args, repo, env, log, timeout, *, stdout=None, append=False, capture_output=False):  # pylint: disable=too-many-arguments
    """Run a bounded process group, optionally capturing its small stdout."""
    if capture_output and stdout is not None:
        raise ValueError("capture_output cannot be combined with a stdout target")
    log.parent.mkdir(parents=True, exist_ok=True)
    mode = "ab" if append else "wb"
    with log.open(mode) as output:
        target = subprocess.PIPE if capture_output else (stdout if stdout is not None else output)
        with subprocess.Popen(args, cwd=repo, env=env, stdin=subprocess.DEVNULL,
                              stdout=target, stderr=output, start_new_session=True,
                              text=capture_output) as process:
            try:
                if capture_output:
                    captured, _ = process.communicate(timeout=max(0.01, timeout))
                    return process.returncode, captured
                return process.wait(timeout=max(0.01, timeout))
            except BaseException:
                # Popen's timeout kills only the immediate child; downloads,
                # Python resolvers, and setup scripts can have descendants.
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                raise


def xml_text(text):
    """Render XML 1.0-illegal code points visibly without changing raw diagnostics."""
    return "".join(
        char if (ord(char) in (9, 10, 13) or 0x20 <= ord(char) <= 0xD7FF
                 or 0xE000 <= ord(char) <= 0xFFFD or 0x10000 <= ord(char) <= 0x10FFFF)
        else f"\\u{ord(char):04x}" for char in text)


def write_junit(artifacts, results):
    suite = ET.Element("testsuite", name="claude-eval", tests=str(len(results)),
                       failures=str(sum(bool(r[2]) for r in results)),
                       time=f"{sum(r[1] for r in results):.3f}")
    for name, duration, failure in results:
        case = ET.SubElement(suite, "testcase", name=xml_text(f"[sig-claude] {name} evaluation"),
                             time=f"{duration:.3f}")
        if failure:
            ET.SubElement(case, "failure", message=xml_text(failure)).text = xml_text(failure)
    destination = artifacts / "junit_claude-eval.xml"
    temporary = destination.with_suffix(".tmp")
    ET.ElementTree(suite).write(temporary, encoding="utf-8", xml_declaration=True)
    ET.parse(temporary)  # Publish only a report that XML consumers can read.
    temporary.replace(destination)


def run_directory(runs, run_id, eval_name):
    """Locate the run exactly where the pinned harness scores and reports it.

    The harness derives that directory from ``EvalConfig.eval_name()``, which
    the config bridge resolved at preflight. While following the skill
    instructions, the orchestrator may guess another name and later add links
    or copies; those never identify the run and are only listed for diagnosis.
    """
    runs = runs.resolve()
    expected = runs / eval_name / run_id
    if not expected.is_dir():
        strays = sorted(str(path.relative_to(runs)) for path in runs.glob(f"*/{run_id}") if path.is_dir())
        hint = f"; other directories named {run_id}: {strays}" if strays else ""
        raise EvalError(f"harness run directory {eval_name}/{run_id} not found under {runs}{hint}")
    directory = expected.resolve()
    if not directory.is_relative_to(runs):
        raise EvalError(f"harness run directory for {run_id} escapes the runs directory")
    return directory


def collect_result(directory, artifacts):
    errors = []
    for filename, suffix in (("summary.yaml", "summary.yaml"),
                             ("report.html", "report-summary.html"),
                             ("run_result.json", "run_result.json")):
        source = directory / filename
        try:
            if source.is_file():
                (artifacts / suffix).write_bytes(source.read_bytes())
        except OSError as error:
            errors.append(f"cannot collect {filename}: {error}")
    if errors:
        raise EvalError("; ".join(errors))


def verify_result(directory, settings):
    thresholds = validate_thresholds(settings.get("thresholds", {}))
    try:
        result = json.loads((directory / "run_result.json").read_text(encoding="utf-8"))
        summary = yaml.safe_load((directory / "summary.yaml").read_text(encoding="utf-8"))
    except (OSError, ValueError, yaml.YAMLError) as error:
        raise EvalError(f"missing or invalid harness results: {error}") from error
    if (not isinstance(result, dict) or not isinstance(result.get("exit_code"), int)
            or isinstance(result["exit_code"], bool) or result["exit_code"] != 0):
        raise EvalError("harness execution failed or did not report an exit_code")
    if not isinstance(summary, dict) or not isinstance(summary.get("judges"), dict):
        raise EvalError("harness did not produce a judges summary")
    if not (directory / "report.html").is_file():
        raise EvalError("harness did not produce report.html")
    # score.py regression currently ignores a completely absent judge. Treat
    # missing thresholded judges as incomplete; let the harness interpret limits.
    for judge in thresholds:
        if judge not in summary["judges"]:
            raise EvalError(f"missing thresholded judge in summary: {judge}")


def planned_cases(plan):
    """Return the case IDs the harness must execute for this plan.

    Mirrors the case-selection rule in the agent-eval-harness skill's
    skills/eval-run/scripts/workspace.py, which real_harness_contract.py's
    test_planned_cases_match_the_harness_workspace_selection covers: every
    immediate subdirectory of the resolved dataset.path is a case,
    ``sorted(d for d in cases_dir.iterdir() if d.is_dir())``, so
    dot-directories and links to directories count and files do not. A
    nonempty --cases keeps matching names and silently drops unknown IDs; the
    runner passes only IDs it selected, so that request is the expected set.
    Called after setup and before the orchestrator starts, so the orchestrator
    cannot change the expectation by adding or removing case directories.
    """
    if plan.cases:
        return frozenset(plan.cases)
    if not plan.dataset_path:
        raise EvalError("dataset.path is unset, so the full-dataset case set cannot be "
                        "verified; set dataset.path in the eval YAML")
    try:
        found = frozenset(path.name for path in Path(plan.dataset_path).iterdir() if path.is_dir())
    except OSError as error:
        raise EvalError(f"cannot list dataset.path {plan.dataset_path}: {error}") from error
    if not found:  # An empty expectation would let an empty per_case pass vacuously.
        raise EvalError(f"dataset.path {plan.dataset_path} contains no case directories")
    return found


def normalize_recorded_path(repo, item):
    """Normalize a recorded config_chain entry the way preflight normalized its chain.

    The harness records entries relative to its working directory, or absolute
    outside it (agent_eval/config.py project_relative); the orchestrator starts
    in the repository root, so relative entries are resolved from there.
    """
    path = Path(item)
    path = (path if path.is_absolute() else repo / path).resolve()
    return path.relative_to(repo).as_posix() if path.is_relative_to(repo) else str(path)


def _compare_cases(source, executed, expected):
    if not isinstance(executed, dict) or not all(isinstance(case, str) for case in executed):
        raise EvalError(f"{source} is missing or is not a mapping of case IDs")
    missing, unexpected = sorted(expected - executed.keys()), sorted(executed.keys() - expected)
    if missing or unexpected:
        raise EvalError(f"{source} does not match the planned cases: missing {missing}, "
                        f"unexpected {unexpected}; the orchestrator must pass exactly the planned "
                        "--cases (none for a full-dataset run) and let every case finish")


def verify_run_identity(directory, plan, expected_cases, repo):
    """Require the run to be exactly the config, model, skill, and cases planned.

    The orchestrator can improvise: evaluate an edited copy of the YAML, drop
    --cases, or stop early. The pinned harness records what it ran in
    run_result.json (execute.py _build_eval_params and the case-mode
    aggregate); every field it writes in case mode is required, so a missing
    field is a contract break that fails the eval rather than passing it.
    """
    try:
        result = json.loads((directory / "run_result.json").read_text(encoding="utf-8"))
        summary = yaml.safe_load((directory / "summary.yaml").read_text(encoding="utf-8"))
    except (OSError, ValueError, yaml.YAMLError) as error:
        raise EvalError(f"missing or invalid harness results: {error}") from error
    params = result.get("eval_params") if isinstance(result, dict) else None
    if not isinstance(params, dict):
        raise EvalError("run_result.json has no eval_params mapping; cannot confirm what the harness ran")
    modes = (result.get("execution_mode"), params.get("execution_mode"))
    if modes != ("case", "case"):
        raise EvalError(f"harness recorded execution_mode {modes[0]!r} (eval_params: {modes[1]!r}); "
                        "manifest evals are verified only in case mode, which records per-case results")

    chain = params.get("config_chain")
    if not isinstance(chain, list) or not chain or not all(isinstance(item, str) and item for item in chain):
        raise EvalError("run_result.json eval_params.config_chain is missing or invalid; "
                        "cannot confirm which config the harness evaluated")
    executed_chain = [normalize_recorded_path(repo.resolve(), item) for item in chain]
    if executed_chain != list(plan.config_chain):
        raise EvalError(f"harness evaluated config chain {executed_chain}, but the runner planned "
                        f"{list(plan.config_chain)}; the orchestrator must run the original --config "
                        "from the repository root, not a copied or edited file (run_result.json "
                        f"recorded eval_params.config_chain {chain})")
    if result.get("model") != plan.model:
        raise EvalError(f"harness ran model {result.get('model')!r}, but the runner planned "
                        f"{plan.model!r} from models.skill; the orchestrator must pass --model unchanged")
    # The harness records eval_params.skill whenever one resolves (execute.py
    # _build_eval_params); absent means None, which only prompt or multi-step
    # configs expect.
    if params.get("skill") != plan.skill:
        raise EvalError(f"harness ran skill {params.get('skill')!r}, but the runner planned "
                        f"{plan.skill!r}; the orchestrator must not pass a different --skill")

    _compare_cases("run_result.json per_case", result.get("per_case"), expected_cases)
    if isinstance(summary, dict) and "per_case" in summary:
        _compare_cases("summary.yaml per_case", summary["per_case"], expected_cases)


def archive(directory, artifacts):
    destination = artifacts / "eval-run.tar"
    temporary = destination.with_suffix(".tmp")
    try:
        # CI artifact processing removes the .gz suffix from compressed files.
        # Use a plain tar so the uploaded name still matches the static index.
        with tarfile.open(temporary, "w") as output:
            output.add(directory, arcname="run")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def archive_strays(runs, run_id, eval_name, artifacts):
    """Preserve runs left under other names for diagnosis; never read them as results.

    Called only when the harness-named run is missing. Physical directories
    named after the run ID elsewhere inside the runs directory are archived
    under their parent name. They do not take part in verification.
    """
    runs = runs.resolve()
    canonical = (runs / eval_name / run_id).resolve()
    strays = {}
    for path in sorted(runs.glob(f"*/{run_id}")):
        resolved = path.resolve()
        if path.is_dir() and resolved != canonical and resolved.is_relative_to(runs):
            strays.setdefault(resolved, path.parent.name)
    if not strays:
        return []
    destination = artifacts / "stray-runs.tar"
    temporary = destination.with_suffix(".tmp")
    try:
        with tarfile.open(temporary, "w") as output:
            for resolved, name in strays.items():
                output.add(resolved, arcname=f"{name}/{run_id}")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)
    return sorted(strays.values())


def archive_sessions(env, artifacts):
    """Archive Claude's projects directory for /ci:continue-session; best effort.

    Claude writes sessions under CLAUDE_CONFIG_DIR (the CI image sets it),
    else ~/.claude. A written archive is announced to openshift-claude-post
    through SHARED_DIR. Archiving never changes the run's result.
    """
    try:
        config = env.get("CLAUDE_CONFIG_DIR") or Path(env.get("HOME") or Path.home()) / ".claude"
        projects = Path(config) / "projects"
        if not projects.is_dir() or not any(projects.iterdir()):
            print(f"No Claude sessions under {projects}; skipping session archive", flush=True)
            return
        # Plain tar for the same reason as eval-run.tar: CI strips .gz suffixes.
        destination = artifacts / SESSION_ARCHIVE
        temporary = destination.with_suffix(".tmp")
        try:
            with tarfile.open(temporary, "w") as output:
                output.add(projects, arcname="projects")
            temporary.replace(destination)
        finally:
            temporary.unlink(missing_ok=True)
        if env.get("SHARED_DIR"):
            (Path(env["SHARED_DIR"]) / "claude-session-available").touch()
        print(f"Archived Claude sessions from {projects} to {SESSION_ARCHIVE}", flush=True)
    except Exception as error:  # pylint: disable=broad-exception-caught
        print(f"WARNING: Claude session archive failed: {type(error).__name__}: {error}", flush=True)


def summary_data(artifacts, entries, errors):
    """Build the versioned, model-independent summary shared by agents and HTML."""
    counts = {status: sum(entry["status"] == status for entry in entries)
              for status in ("passed", "failed", "not run")}
    status = ("failed" if errors or counts["failed"] else
              "not_run" if counts["not run"] else "passed" if entries else "no_evals")
    evaluations = []
    filenames = ("report-summary.html", "summary.yaml", "run_result.json", "claude-eval.log",
                 "config-resolution.log", "setup.log", "regression.log", "metrics.log", "eval-run.tar",
                 "stray-runs.tar")
    for entry in entries:
        directory = Path("evals") / entry["name"]
        files = {name: (directory / name).as_posix() for name in filenames
                 if (artifacts / directory / name).is_file()}
        evaluations.append({"config": entry["config"], "artifact_name": entry["name"],
                            "run_id": entry["run_id"] or None,
                            "status": entry["status"].replace(" ", "_"),
                            "failure": entry["failure"] or None,
                            "artifact_dir": directory.as_posix() + "/"
                            if (artifacts / directory).is_dir() else None,
                            "artifacts": files,
                            # Informational only: warnings never change a status.
                            "warnings": list(entry.get("warnings") or [])})
    install_log = "runner/harness-install.log"
    return {"schema_version": 1, "status": status,
            "counts": {"selected": len(entries), "passed": counts["passed"],
                       "failed": counts["failed"], "not_run": counts["not run"]},
            "errors": list(errors), "evals": evaluations,
            "artifacts": {"harness_install_log": install_log}
            if (artifacts / install_log).is_file() else {}}


def write_summary(artifacts, entries, errors):
    """Publish JSON atomically, including incomplete and failed evaluations."""
    destination = artifacts / "evals-summary.json"
    temporary = destination.with_name(destination.name + ".tmp")
    try:
        # Default ASCII escaping keeps diagnostics UTF-8 cannot encode, such as
        # lone surrogates from undecodable filenames, from failing the report.
        temporary.write_text(json.dumps(summary_data(artifacts, entries, errors), indent=2) + "\n",
                             encoding="utf-8")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def write_index(artifacts, entries, errors):
    """Render the published JSON; retain HTML diagnostics if JSON writing failed."""
    try:
        summary = json.loads((artifacts / "evals-summary.json").read_text(encoding="utf-8"))
        if summary["errors"] != errors:
            summary = summary_data(artifacts, entries, errors)
    except (OSError, ValueError):
        summary = summary_data(artifacts, entries, errors)
    document = render_report(summary, link_json=(artifacts / "evals-summary.json").is_file())
    destination = artifacts / "evals-summary.html"
    temporary = destination.with_name(destination.name + ".tmp")
    try:
        # Show unencodable diagnostics escaped, as JUnit does, instead of losing the page.
        temporary.write_text(document, encoding="utf-8", errors="backslashreplace")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def write_reports(artifacts, results, entries, errors):
    """Try every report even when one output cannot be written."""
    previous_errors = len(errors)
    for label, writer, args in (("JSON summary", write_summary, (artifacts, entries, errors)),
                                ("index", write_index, (artifacts, entries, errors)),
                                ("JUnit", write_junit, (artifacts, results))):
        try:
            writer(*args)
        except Exception as error:  # pylint: disable=broad-exception-caught
            message = f"cannot write {label}: {type(error).__name__}: {error}"
            if message not in errors:
                errors.append(message)
                results.append(("artifact reporting", 0, message))
            print(f"ERROR: {message}", flush=True)
    if len(errors) != previous_errors:
        # Refresh both indexes if a later report writer failed.
        for writer in (write_summary, write_index):
            try:
                writer(artifacts, entries, errors)
            except Exception:  # pylint: disable=broad-exception-caught
                pass  # The original reporting error is already recorded above.


def emit_metrics(env, repo, artifacts, eval_artifacts, *, stream_log, result, run_id, prompt,  # pylint: disable=too-many-arguments
                 timeout=60):
    # Keep accounting bounded and non-fatal, including for incomplete eval runs.
    try:
        if timeout <= 0:
            print(f"WARNING: metrics extraction skipped after the step deadline for {run_id}", flush=True)
            return
        status = command([sys.executable, str(Path(__file__).with_name("eval_metrics.py")),
                          "/opt/ai-helpers/plugins/prow-agent/scripts/extract_metrics.py",
                          str(stream_log), str(result) if result else "",
                          str(artifacts / "claude-session-metrics-autodl.json"),
                          env.get("BUILD_ID", "unknown"), run_id, prompt],
                         repo, env, eval_artifacts / "metrics.log", min(60, timeout))
        if status:
            print(f"WARNING: metrics extraction failed for {run_id}", flush=True)
    except Exception as error:  # pylint: disable=broad-exception-caught
        print(f"WARNING: metrics extraction failed: {error}", flush=True)


def remaining(deadline):
    """Return seconds left in the one step-wide monotonic deadline."""
    return deadline - time.monotonic()


def verified_revisions(verified):
    """Split captured rev-parse output into (named commit, checked-out HEAD)."""
    lines = [line.strip() for line in verified.strip().splitlines()]
    return (lines[0], lines[1]) if len(lines) == 2 else ("", "")


def prepare_harness(repo, env, runner_artifacts, temporary, deadline):
    """Resolve the harness release tag, clone exactly it, and verify the checkout."""
    harness = Path(temporary) / "plugin"
    install_log = runner_artifacts / "harness-install.log"
    left = remaining(deadline)
    if left <= 0:
        raise EvalError("step time limit reached while resolving the harness revision")
    revision, source = resolve_harness_revision(env, min(30, left))
    install_log.write_text(f"Expected harness revision: {revision} ({source})\n", encoding="utf-8")
    # A release tag clones directly, detached at the tag's commit.
    args = ["git", "-c", "advice.detachedHead=false", "clone", "--quiet", "--depth", "1",
            "--branch", revision, HARNESS_URL, str(harness)]
    action = "clone the resolved harness release"
    left = remaining(deadline)
    if left <= 0:
        raise EvalError("step time limit reached during harness preparation; see runner/harness-install.log")
    with install_log.open("ab") as output:
        output.write(("$ " + shlex.join(args) + "\n").encode())
    try:
        status = command(args, repo, env, install_log, min(300, left), append=True)
    except subprocess.TimeoutExpired as error:
        with install_log.open("ab") as output:
            output.write(f"ERROR: {action} timed out after {error.timeout} seconds\n".encode())
        raise EvalError(f"cannot {action}: step time limit reached; see runner/harness-install.log") from error
    except OSError as error:
        with install_log.open("ab") as output:
            output.write(f"{type(error).__name__}: {error}\n".encode())
        raise EvalError(f"cannot {action}; see runner/harness-install.log") from error
    if status:
        with install_log.open("ab") as output:
            output.write(f"ERROR: {action} exited with status {status}\n".encode())
        raise EvalError(f"cannot {action} (exit {status}); see runner/harness-install.log")

    left = remaining(deadline)
    if left <= 0:
        raise EvalError("step time limit reached while verifying the harness; see runner/harness-install.log")
    try:
        # rev-parse prints one line per argument: the commit the release tag
        # names, then the checked-out HEAD. Requiring both to be the same
        # commit verifies the checkout (--branch also accepts a branch name);
        # the resolved SHA is logged so a run stays traceable to an exact
        # commit even if a tag moves.
        status, verified = command(["git", "-C", str(harness), "rev-parse",
                                    expected_commit_ref(revision), "HEAD"],
                                   repo, env, install_log, min(30, left),
                                   append=True, capture_output=True)
    except subprocess.TimeoutExpired as error:
        with install_log.open("ab") as output:
            output.write(f"ERROR: git rev-parse timed out after {error.timeout} seconds\n".encode())
        raise EvalError("step time limit reached while verifying the harness; see runner/harness-install.log") from error
    except OSError as error:
        with install_log.open("ab") as output:
            output.write(f"{type(error).__name__}: {error}\n".encode())
        raise EvalError("cannot verify harness revision; see runner/harness-install.log") from error
    resolved, actual = verified_revisions(verified) if not status else ("", "")
    with install_log.open("ab") as output:
        output.write(f"Verified harness revision: {resolved or '<unavailable>'}\n".encode())
    if status:
        raise EvalError(f"cannot verify harness revision (exit {status}); see runner/harness-install.log")
    if not resolved or resolved != actual:
        message = (f"harness revision mismatch: {revision} resolves to "
                   f"{resolved or '<unavailable>'!r}, HEAD is {actual or '<unavailable>'!r}")
        with install_log.open("ab") as output:
            output.write(f"ERROR: {message}\n".encode())
        raise EvalError(f"{message}; see runner/harness-install.log")
    return harness


def preflight_evals(repo, entries, files, artifacts, harness, temporary, env,  # pylint: disable=too-many-arguments,too-many-positional-arguments
                    deadline, results, errors, index):
    """Resolve every selected config before allowing setup or model execution."""
    plans = []
    failed = False
    for entry, record in zip(entries, index):
        left = remaining(deadline)
        if left <= 0:
            message = f"{entry.config}: step time limit reached before config preflight completed"
            errors.append(message)
            results.append(("config preflight", 0, message))
            print(f"ERROR: {message}", flush=True)
            failed = True
            break
        started = time.monotonic()
        eval_artifacts = artifacts / "evals" / record["name"]
        result_path = Path(temporary) / f"{record['name']}.json"
        try:
            resolved = read_eval(repo, entry, harness, result_path, eval_artifacts, env, deadline)
            # Harness config warnings are reported, never treated as failures.
            record["warnings"] = list(resolved["warnings"])
            for warning in record["warnings"]:
                print(f"WARN {entry.config}: {warning}", flush=True)
            cases = select_cases(repo, entry, files, resolved["config_chain"]) or ()
            plans.append(EvalPlan(entry.config, resolved["settings"], resolved["model"],
                                  entry.parallelism, entry.max_turns, entry.setup_script,
                                  tuple(cases), resolved["config_chain"], resolved["eval_name"],
                                  skill=resolved["skill"], dataset_path=resolved["dataset_path"]))
        except Exception as error:  # pylint: disable=broad-exception-caught
            message = f"{entry.config}: {type(error).__name__}: {error}"
            record.update(status="failed", failure=message)
            errors.append(message)
            results.append((entry.config, time.monotonic() - started, message))
            print(f"ERROR: {message}", flush=True)
            failed = True
    return None if failed else plans


def run_evals(repo, entries, files, artifacts, env, *, deadline=None):  # pylint: disable=too-many-arguments,too-many-statements
    """Prepare, preflight, execute, and report selected manifest entries."""
    deadline = deadline if deadline is not None else time.monotonic() + STEP_TIMEOUT
    results, errors = [], []
    index = [{"config": entry.config, "name": artifact_name(entry.config),
              "run_id": "", "status": "not run", "failure": "", "warnings": []} for entry in entries]
    runs = Path(env.get("AGENT_EVAL_RUNS_DIR") or "eval/runs")
    if not runs.is_absolute():
        runs = repo / runs
    runs = runs.resolve()
    child_env = env.copy()
    child_env.pop("EVAL_SNAPSHOT_DIR", None)
    child_env["AGENT_EVAL_RUNS_DIR"] = str(runs)
    child_env["CLAUDE_CODE_ENTRYPOINT"] = "sdk-cli"
    started = time.monotonic()

    try:
        for record in index:
            (artifacts / "evals" / record["name"]).mkdir(parents=True, exist_ok=True)
        write_reports(artifacts, results, index, errors)
        runner_artifacts = artifacts / "runner"
        runner_artifacts.mkdir(exist_ok=True)
        token_path = Path(env.get("GITHUB_TOKEN_PATH") or "/nonexistent")
        if token_path.is_file():
            child_env["GITHUB_TOKEN"] = token_path.read_text(encoding="utf-8").strip()
        with tempfile.TemporaryDirectory(prefix="agent-eval-harness-") as temporary:
            harness = prepare_harness(repo, child_env, runner_artifacts, temporary, deadline)
            child_env["PYTHONPATH"] = os.pathsep.join(
                [str(harness), str(repo), child_env.get("PYTHONPATH", "")])
            plans = preflight_evals(repo, entries, files, artifacts, harness, temporary,
                                    child_env, deadline, results, errors, index)
            write_reports(artifacts, results, index, errors)
            if plans is None:
                return 1

            for plan, record in zip(plans, index):
                name = record["name"]
                run_id = f"ci-{name}-{uuid.uuid4().hex[:12]}"
                record["run_id"] = run_id
                eval_artifacts = artifacts / "evals" / name
                run_env = child_env.copy()
                run_env["ARTIFACT_DIR"] = str(eval_artifacts)
                begin = time.monotonic()
                failures = []
                execution_completed = False
                invoked = False
                directory = None
                stream_log = eval_artifacts / "claude-eval.log"
                args = ["--config", plan.config, "--model", plan.model,
                        "--run-id", run_id, "--parallelism", str(plan.parallelism)]
                if plan.cases:
                    args.extend(["--cases", *plan.cases])
                prompt = "/eval-run " + shlex.join(args)
                print(f"RUN {plan.config}: model={plan.model}, parallelism={plan.parallelism}, "
                      f"orchestrator max_turns={plan.max_turns}, run={plan.eval_name}/{run_id}", flush=True)
                try:
                    if remaining(deadline) <= 0:
                        raise EvalError("step time limit reached before this eval could start")
                    if plan.setup_script:
                        setup_log = eval_artifacts / "setup.log"
                        with tempfile.TemporaryFile() as output:
                            status = command(["bash", plan.setup_script], repo, run_env, setup_log,
                                             remaining(deadline), stdout=output)
                            output.seek(0)
                            snapshot = output.read().decode().rstrip("\n")
                        if status:
                            raise EvalError(f"setup_script failed (exit {status}); see {setup_log.name}")
                        run_env["EVAL_SNAPSHOT_DIR"] = snapshot
                    if remaining(deadline) <= 0:
                        raise EvalError("step time limit reached during setup")
                    expected_cases = planned_cases(plan)
                    invoked = True
                    status = command(["claude", "--model", env.get("CLAUDE_MODEL", "claude-opus-4-6"),
                                      "--plugin-dir", str(harness), "--allowedTools",
                                      "Bash Read Write Edit Grep Glob Agent Skill",
                                      "--output-format", "stream-json", "--max-turns", str(plan.max_turns),
                                      "-p", prompt, "--verbose"], repo, run_env, stream_log,
                                     min(EVAL_TIMEOUT, remaining(deadline)))
                    if status:
                        raise EvalError(f"Claude orchestrator failed (exit {status}); see {stream_log.name}")
                    directory = run_directory(runs, run_id, plan.eval_name)
                    verify_run_identity(directory, plan, expected_cases, repo)
                    verify_result(directory, plan.settings)
                    if remaining(deadline) <= 0:
                        raise EvalError("step time limit reached before regression scoring")
                    # Score the verified physical run through the same harness
                    # checkout that resolved this original overlay config. The
                    # orchestrator had write access to the checkout, so the
                    # thresholds come from preflight rather than a re-read.
                    status = command([sys.executable, str(Path(__file__).with_name("eval_regression.py")),
                                      "--harness", str(harness), "--run-dir", str(directory),
                                      "--thresholds", json.dumps(plan.settings.get("thresholds", {}))],
                                     repo, run_env, eval_artifacts / "regression.log",
                                     min(60, remaining(deadline)))
                    if status:
                        raise EvalError("harness regression check failed; see regression log")
                    execution_completed = True
                except Exception as error:  # pylint: disable=broad-exception-caught
                    failures.append(f"{type(error).__name__}: {error}")
                except Interrupted as error:
                    failures.append(str(error))
                    raise
                finally:
                    finalized = False
                    try:
                        if invoked:
                            directory = None
                            try:
                                directory = run_directory(runs, run_id, plan.eval_name)
                            except Exception as error:  # pylint: disable=broad-exception-caught
                                failures.append(f"locate run: {type(error).__name__}: {error}")
                                try:  # Keep whatever the orchestrator produced for debugging.
                                    strays = archive_strays(runs, run_id, plan.eval_name, eval_artifacts)
                                    if strays:
                                        print(f"STRAY {plan.config}: archived {strays} to stray-runs.tar", flush=True)
                                except Exception as stray_error:  # pylint: disable=broad-exception-caught
                                    failures.append(f"archive stray runs: {type(stray_error).__name__}: {stray_error}")
                            if directory is not None:
                                for label, action in (("collect results", collect_result), ("archive run", archive)):
                                    try:
                                        action(directory, eval_artifacts)
                                    except Exception as error:  # pylint: disable=broad-exception-caught
                                        failures.append(f"{label}: {type(error).__name__}: {error}")
                            emit_metrics(env, repo, artifacts, eval_artifacts, stream_log=stream_log,
                                         result=directory / "run_result.json" if directory else None,
                                         run_id=run_id, prompt=prompt,
                                         timeout=remaining(deadline))
                        finalized = True
                    finally:
                        # Escaping control-flow exceptions must not become success.
                        if not (execution_completed and finalized) and not failures:
                            failures.append("eval did not complete")
                        failure = "; ".join(dict.fromkeys(failures))
                        record.update(status="failed" if failure else "passed", failure=failure)
                        results.append((plan.config, time.monotonic() - begin, failure))
                        write_reports(artifacts, results, index, errors)
                print(f"{'FAIL' if failure else 'PASS'} {plan.config}: {failure or 'complete'}", flush=True)
    except (Exception, Interrupted) as error:  # pylint: disable=broad-exception-caught
        message = f"{type(error).__name__}: {error}"
        errors.append(message)
        results.append(("eval runner", time.monotonic() - started, message))
        print(f"ERROR: {error}", flush=True)
    finally:
        write_reports(artifacts, results, index, errors)
        archive_sessions(env, artifacts)
    return int(any(result[2] for result in results))


def interrupted(signum, _frame):
    raise Interrupted(f"interrupted by signal {signum}")


def select_manifest_entries(repo, env, *, github=None):
    """Validate manifest and PR change inputs, then select only explicit triggers.

    Changed files come from Prow's JOB_SPEC and the GitHub pull request files
    API, never from Git history in the checkout; github injects the API client.
    """
    if env.get("EVAL_DISCOVER") or env.get("EVAL_CONFIG", "eval.yaml") not in ("", "eval.yaml"):
        raise EvalError("the manifest workflow does not accept EVAL_DISCOVER or explicit EVAL_CONFIG")
    if env.get("EVAL_EXTRA_ARGS"):
        raise EvalError("EVAL_EXTRA_ARGS is not supported in manifest mode; settings belong in the manifest/eval YAML")
    if env.get("JOB_TYPE", "presubmit") not in ("presubmit", "batch"):
        raise EvalError("manifest mode currently supports PR runs only: presubmit and batch jobs "
                        "(periodic/manual are follow-on work)")
    entries = load_manifest(repo)
    files = changed_files(env, github) if any(e.run == "pr" for e in entries) else []
    return select_evals(entries, files), files


def main():
    env = dict(os.environ)
    deadline = time.monotonic() + STEP_TIMEOUT
    repo = Path(env.get("EVAL_WORKDIR") or os.getcwd()).resolve()
    artifacts = Path(env["ARTIFACT_DIR"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    env["ARTIFACT_DIR"] = str(artifacts)
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    try:
        selected, files = select_manifest_entries(repo, env)
        if not selected:
            print("No evaluations selected; exiting without setup, harness installation, or Claude calls.",
                  flush=True)
            results = []
            write_reports(artifacts, results, [], [])
            return int(bool(results))
    except (EvalError, Interrupted, OSError, ValueError) as error:
        print(f"ERROR: {error}", flush=True)
        write_reports(artifacts, [("eval selection", 0, str(error))], [], [str(error)])
        return 1
    return run_evals(repo, selected, files, artifacts, env, deadline=deadline)


if __name__ == "__main__":
    sys.exit(main())
