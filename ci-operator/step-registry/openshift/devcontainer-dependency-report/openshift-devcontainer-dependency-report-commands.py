#!/usr/bin/env python3
"""Report public devcontainer dependency versions without changing repositories."""

# Keep annotations and UTC handling compatible with Python 3.9.
# ruff: noqa: UP007, UP017, UP045

from __future__ import annotations

import argparse
import datetime as dt
import http.client
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from email.errors import MessageError
from importlib import metadata
from pathlib import Path
from typing import Any, Optional, Union

STABLE_COMPONENT = r"(?:0|[1-9]\d*)"
STABLE_VERSION = re.compile(
    rf"^({STABLE_COMPONENT})\.({STABLE_COMPONENT})\.({STABLE_COMPONENT})$"
)
COMMIT_SHA = re.compile(r"^[0-9a-f]{40}$")
REPOSITORY_NAME = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
NPM_PACKAGE = re.compile(r"^(?:[A-Za-z0-9_.~-]+|@[A-Za-z0-9_.~-]+/[A-Za-z0-9_.~-]+)$")
PYPI_PACKAGE = re.compile(r"^[A-Za-z0-9_.-]+$")
CLASSIFICATIONS = {"pinned", "floating", "repo-coupled", "manual"}
AGENTIC_CI_METADATA_LIMIT: int = 2 * 1024 * 1024
AGENTIC_CI_LOOKUP_TIMEOUT: int = 30
AGENTIC_CI_SERIES: tuple[int, int] = (0, 5)
PYTHON_BOUND: str = r"[0-9]{1,3}(?:\.[0-9]{1,3}){0,2}"
PYTHON_RANGE: re.Pattern[str] = re.compile(
    rf">=\s*({PYTHON_BOUND})(?:\s*,\s*<\s*({PYTHON_BOUND}))?"
)

SOURCES: dict[str, dict[str, str]] = {
    "agentic-ci": {"kind": "pypi", "package": "agentic-ci"},
    "apm-cli": {"kind": "pypi", "package": "apm-cli"},
    "delve": {
        "kind": "git_tags",
        "repository": "go-delve/delve",
        "tag_prefix": "v",
    },
    "gh": {"kind": "git_tags", "repository": "cli/cli", "tag_prefix": "v"},
    "golangci-lint": {
        "kind": "git_tags",
        "repository": "golangci/golangci-lint",
        "tag_prefix": "v",
    },
    "gopls": {
        "kind": "git_tags",
        "repository": "golang/tools",
        "tag_prefix": "gopls/v",
    },
    "gotestsum": {
        "kind": "git_tags",
        "repository": "gotestyourself/gotestsum",
        "tag_prefix": "v",
    },
    "playwright": {"kind": "npm", "package": "playwright"},
    "prometheus": {
        "kind": "git_tags",
        "repository": "prometheus/prometheus",
        "tag_prefix": "v",
    },
    "staticcheck": {
        "kind": "git_tags",
        "repository": "dominikh/go-tools",
        "tag_prefix": "v",
    },
    "uv": {"kind": "pypi", "package": "uv"},
}

DEPENDENCIES: dict[str, dict[str, Any]] = {
    "fedora-base": {
        "name": "fedora-base",
        "classification": "manual",
        "file": ".devcontainer/Dockerfile",
        "pattern": r"^FROM registry\.fedoraproject\.org/fedora:(?P<version>[0-9]+)$",
        "version_source": "registry.fedoraproject.org/fedora tags",
        "rationale": (
            "Base-image changes also change the distribution toolchain and require "
            "target-repository compatibility validation; no automatic proposal is made."
        ),
    },
    "golangci-lint": {
        "name": "golangci-lint",
        "classification": "pinned",
        "file": ".devcontainer/Dockerfile",
        "pattern": r"^ARG GOLANGCI_LINT_VERSION=(?P<version>\S+)$",
        "source": "golangci-lint",
        "policy": {"min_inclusive": "2.0.0"},
        "ceiling": {
            "file": "Dockerfile.buildroot",
            "pattern": (
                r"^ARG GOLANGCI_LINT_VERSION=(?P<quote>\"?)(?P<version>[^\"\s]+)"
                r"(?P=quote)$"
            ),
        },
        "rationale": (
            "Report a stable candidate no newer than the repository's CI build root "
            "pin, so the devcontainer lints with the version CI uses."
        ),
    },
    "golangci-lint-tool-module": {
        "name": "golangci-lint",
        "classification": "pinned",
        "file": ".devcontainer/Dockerfile",
        "pattern": r"^ARG GOLANGCI_LINT_VERSION=(?P<version>\S+)$",
        "source": "golangci-lint",
        "policy": {"min_inclusive": "2.0.0"},
        "ceiling": {
            "file": "test/shared/go.mod",
            "pattern": (
                r"^(?:require)?[ \t]+github\.com/golangci/golangci-lint(?:/v[0-9]+)?[ \t]+"
                r"v(?P<version>\S+)(?:[ \t]+//[ \t]*indirect)?[ \t]*$"
            ),
        },
        "rationale": (
            "Report a stable candidate no newer than the golangci-lint tool pinned "
            "in the repository's Go module, so the devcontainer lints with the "
            "version the repository uses."
        ),
    },
    "github-cli": {
        "name": "github-cli",
        "classification": "pinned",
        "file": ".devcontainer/Dockerfile",
        "pattern": r"^ARG GH_VERSION=(?P<version>\S+)$",
        "source": "gh",
        "policy": {"min_inclusive": "2.0.0", "max_exclusive": "3.0.0"},
        "rationale": "Report a stable 2.x tag only; this is not a compatibility claim.",
    },
    "gotestsum-pinned": {
        "name": "gotestsum",
        "classification": "pinned",
        "file": ".devcontainer/Dockerfile",
        "pattern": (
            r"(?P<quote>[\"']?)gotest\.tools/gotestsum@v"
            r"(?P<version>[^\"'\s]+)(?P=quote)(?=$|\s)"
        ),
        "source": "gotestsum",
        "policy": {"min_inclusive": "1.0.0", "max_exclusive": "2.0.0"},
        "rationale": (
            "Report a stable 1.x tag only; maintainers must validate repository tests."
        ),
    },
    "gotestsum-floating": {
        "name": "gotestsum",
        "classification": "floating",
        "file": ".devcontainer/Dockerfile",
        "pattern": (
            r"(?P<quote>[\"']?)gotest\.tools/gotestsum@(?P<version>latest)"
            r"(?P=quote)(?=$|\s)"
        ),
        "version_source": "https://github.com/gotestyourself/gotestsum.git tags",
        "rationale": (
            "The declaration explicitly tracks latest; the report records that token "
            "without inventing a deterministic current version."
        ),
    },
    "gopls": {
        "name": "gopls",
        "classification": "pinned",
        "file": ".devcontainer/post-create.sh",
        "pattern": (
            r"^[ \t]*go[ \t]+install(?:[ \t]+|[ \t]*\\\r?\n[ \t]+)"
            r"(?P<quote>[\"']?)golang\.org/x/tools/gopls@v"
            r"(?P<version>[^\"'\s]+)(?P=quote)(?=$|\s)"
        ),
        "source": "gopls",
        "policy": {"min_inclusive": "0.21.0", "max_exclusive": "0.22.0"},
        "rationale": "Report a stable tag only within the explicitly approved 0.21 line.",
    },
    "delve": {
        "name": "delve",
        "classification": "pinned",
        "file": ".devcontainer/post-create.sh",
        "pattern": (
            r"(?P<quote>[\"']?)github\.com/go-delve/delve/cmd/dlv@v"
            r"(?P<version>[^\"'\s]+)(?P=quote)(?=$|\s)"
        ),
        "source": "delve",
        "policy": {"min_inclusive": "1.27.0", "max_exclusive": "2.0.0"},
        "rationale": (
            "Report a stable 1.x tag only; maintainers must validate debugger support."
        ),
    },
    "staticcheck": {
        "name": "staticcheck",
        "classification": "pinned",
        "file": ".devcontainer/post-create.sh",
        "pattern": (
            r"(?P<quote>[\"']?)honnef\.co/go/tools/cmd/staticcheck@v"
            r"(?P<version>[^\"'\s]+)(?P=quote)(?=$|\s)"
        ),
        "source": "staticcheck",
        "policy": {"min_inclusive": "0.7.0", "max_exclusive": "0.8.0"},
        "rationale": "Report a stable tag only within the explicitly approved 0.7 line.",
    },
    "uv": {
        "name": "uv",
        "classification": "pinned",
        "file": ".devcontainer/Dockerfile",
        "pattern": r"^ARG UV_VERSION=(?P<version>\S+)$",
        "source": "uv",
        "policy": {"min_inclusive": "0.7.0", "max_exclusive": "0.8.0"},
        "rationale": "Report a stable candidate only within the approved 0.7 line.",
    },
    "playwright": {
        "name": "playwright",
        "classification": "pinned",
        "file": ".devcontainer/Dockerfile",
        "pattern": r"npx playwright@(?P<version>\S+) install",
        "source": "playwright",
        "policy": {"min_inclusive": "1.62.0", "max_exclusive": "1.63.0"},
        "rationale": (
            "Report a stable candidate only within the approved 1.62 line; browser "
            "compatibility must be validated."
        ),
    },
    "prometheus": {
        "name": "prometheus",
        "classification": "pinned",
        "file": ".devcontainer/Dockerfile",
        "pattern": r"^ARG PROMETHEUS_VERSION=(?P<version>\S+)$",
        "source": "prometheus",
        "policy": {"min_inclusive": "3.4.0", "max_exclusive": "4.0.0"},
        "rationale": (
            "Report a stable 3.x tag only; maintainers must validate Prometheus data "
            "and flags."
        ),
    },
    "opencode-cli": {
        "name": "opencode-cli",
        "classification": "floating",
        "file": ".devcontainer/post-create.sh",
        "pattern": r"@opencode/cli@\$\{OPENCODE_VERSION:-(?P<version>latest)\}",
        "version_source": "registry.npmjs.org/@opencode/cli",
        "rationale": (
            "The default is latest and can be overridden by users; the report does not "
            "reinterpret that policy."
        ),
    },
    "postgres-service-image": {
        "name": "postgres-service-image",
        "classification": "repo-coupled",
        "file": ".devcontainer/init-services.sh",
        "pattern": r"^POSTGRES_IMAGE=(?P<version>\S+)$",
        "authority": "OpenShift CI image promotion configuration",
        "rationale": (
            "The explicit CI image tag is promotion-coupled and requires its owning "
            "authority; no independent bump is proposed."
        ),
    },
    "redis-service-image": {
        "name": "redis-service-image",
        "classification": "repo-coupled",
        "file": ".devcontainer/init-services.sh",
        "pattern": r"^REDIS_IMAGE=(?P<version>\S+)$",
        "authority": "OpenShift CI image promotion configuration",
        "rationale": (
            "The explicit CI image tag is promotion-coupled and requires its owning "
            "authority; no independent bump is proposed."
        ),
    },
    "apm-cli": {
        "name": "apm-cli",
        "classification": "pinned",
        "file": ".devcontainer/post-create.sh",
        "pattern": (
            r"(?P<quote>[\"']?)apm-cli==(?P<version>[^\"'\s]+)"
            r"(?P=quote)(?=$|\s)"
        ),
        "source": "apm-cli",
        "policy": {"min_inclusive": "0.11.0", "max_exclusive": "0.12.0"},
        "rationale": "Report a stable candidate only within the approved 0.11 line.",
    },
}

REPOSITORIES: dict[str, list[str]] = {
    "openshift/sippy": [
        "fedora-base",
        "golangci-lint",
        "github-cli",
        "gotestsum-pinned",
        "gopls",
        "delve",
        "staticcheck",
        "opencode-cli",
        "postgres-service-image",
        "redis-service-image",
    ],
    "openshift/origin": [
        "fedora-base",
        "golangci-lint-tool-module",
        "github-cli",
        "gotestsum-pinned",
        "gopls",
        "delve",
        "staticcheck",
        "opencode-cli",
    ],
    "openshift-eng/ship-status-dash": [
        "fedora-base",
        "golangci-lint",
        "github-cli",
        "uv",
        "playwright",
        "gotestsum-floating",
        "prometheus",
        "gopls",
        "delve",
        "staticcheck",
        "opencode-cli",
        "apm-cli",
    ],
}

REPORT_NOTES = [
    "Only declarations with an explicit version token are inventoried.",
    (
        "Unversioned OS package sets, installer URLs, module graphs, lockfiles, and "
        "repository build targets remain owned by the target repository and are not "
        "represented as pseudo-version rows."
    ),
    (
        "Repository-coupled values are reported only when an explicit token exists; "
        "they never receive an independent update proposal."
    ),
]


class CheckError(RuntimeError):
    """An expected lookup, extraction, or policy failure."""


def parse_version(value: str, prefix: str = "") -> tuple[int, int, int]:
    if prefix and not value.startswith(prefix):
        raise CheckError(f"{value!r} does not start with required prefix {prefix!r}")
    candidate = value[len(prefix) :]
    match = STABLE_VERSION.fullmatch(candidate)
    if not match:
        raise CheckError(f"{value!r} is not a stable three-part version")
    try:
        return tuple(int(part) for part in match.groups())
    except ValueError as exc:
        raise CheckError(f"{value!r} has an invalid numeric component") from exc


def version_in_policy(version: tuple[int, int, int], policy: dict[str, str]) -> bool:
    if version < parse_version(policy["min_inclusive"]):
        return False
    # No max_exclusive only with a ceiling: the repository pin is the upper bound.
    return "max_exclusive" not in policy or version < parse_version(
        policy["max_exclusive"]
    )


def policy_range_text(policy: dict[str, str]) -> str:
    if "max_exclusive" not in policy:
        return f"at or above {policy['min_inclusive']}"
    return f"inside [{policy['min_inclusive']}, {policy['max_exclusive']})"


def validate_repository_name(repository: str) -> None:
    if not REPOSITORY_NAME.fullmatch(repository):
        raise CheckError(f"invalid public GitHub repository name {repository!r}")


def require_string(value: Any, description: str) -> str:
    if not isinstance(value, str) or not value:
        raise CheckError(f"{description} must be a non-empty string")
    return value


def ceiling_pattern_key(dependency_id: str) -> str:
    return f"{dependency_id}#ceiling"


def required_files(dependencies: list[tuple[str, dict[str, Any]]]) -> list[str]:
    """Every file the selected rows read: declarations and repository pin ceilings."""
    file_paths: list[str] = []
    for _, dependency in dependencies:
        file_paths.append(dependency["file"])
        if dependency.get("ceiling"):
            file_paths.append(dependency["ceiling"]["file"])
    return file_paths


def validate_policy() -> dict[str, re.Pattern[str]]:
    for source_name, source in SOURCES.items():
        require_string(source_name, "source name")
        if not isinstance(source, dict):
            raise CheckError(f"source {source_name!r} must be an object")
        kind = source.get("kind")
        if kind == "git_tags":
            repository = require_string(
                source.get("repository"), f"source {source_name!r} repository"
            )
            validate_repository_name(repository)
            require_string(
                source.get("tag_prefix"), f"source {source_name!r} tag_prefix"
            )
        elif kind == "npm":
            package = require_string(
                source.get("package"), f"source {source_name!r} package"
            )
            if not NPM_PACKAGE.fullmatch(package):
                raise CheckError(f"source {source_name!r} has an invalid npm package")
        elif kind == "pypi":
            package = require_string(
                source.get("package"), f"source {source_name!r} package"
            )
            if not PYPI_PACKAGE.fullmatch(package):
                raise CheckError(f"source {source_name!r} has an invalid PyPI package")
        else:
            raise CheckError(f"source {source_name!r} has unsupported kind {kind!r}")

    patterns: dict[str, re.Pattern[str]] = {}
    for dependency_id, dependency in DEPENDENCIES.items():
        require_string(dependency_id, "dependency identifier")
        if not isinstance(dependency, dict):
            raise CheckError(f"dependency {dependency_id!r} must be an object")
        for field in ("name", "file", "pattern", "rationale"):
            require_string(
                dependency.get(field), f"dependency {dependency_id!r} field {field}"
            )
        classification = dependency.get("classification")
        if classification not in CLASSIFICATIONS:
            raise CheckError(
                f"dependency {dependency_id!r} has invalid classification {classification!r}"
            )
        try:
            pattern = re.compile(dependency["pattern"], re.MULTILINE)
        except re.error as exc:
            raise CheckError(
                f"dependency {dependency_id!r} has invalid extraction regex: {exc}"
            ) from exc
        if "version" not in pattern.groupindex:
            raise CheckError(
                f"dependency {dependency_id!r} extraction requires a named version group"
            )
        patterns[dependency_id] = pattern
        if classification == "pinned":
            source_name = require_string(
                dependency.get("source"), f"dependency {dependency_id!r} source"
            )
            if source_name not in SOURCES:
                raise CheckError(
                    f"dependency {dependency_id!r} references unknown source {source_name!r}"
                )
            policy = dependency.get("policy")
            if not isinstance(policy, dict):
                raise CheckError(f"dependency {dependency_id!r} requires policy bounds")
            minimum = parse_version(
                require_string(
                    policy.get("min_inclusive"),
                    f"dependency {dependency_id!r} minimum policy bound",
                )
            )
            ceiling = dependency.get("ceiling")
            if not set(policy) <= {"min_inclusive", "max_exclusive"}:
                raise CheckError(
                    f"dependency {dependency_id!r} has unknown policy bounds"
                )
            if "max_exclusive" in policy or ceiling is None:
                # Only a ceiling, the repository's own pin, may stand in for the
                # upper bound.
                maximum = require_string(
                    policy.get("max_exclusive"),
                    f"dependency {dependency_id!r} maximum policy bound",
                )
                if minimum >= parse_version(maximum):
                    raise CheckError(
                        f"dependency {dependency_id!r} policy range is empty"
                    )
            if ceiling is not None:
                if not isinstance(ceiling, dict) or set(ceiling) != {"file", "pattern"}:
                    raise CheckError(
                        f"dependency {dependency_id!r} ceiling requires exactly "
                        "file and pattern"
                    )
                for field in ("file", "pattern"):
                    require_string(
                        ceiling.get(field),
                        f"dependency {dependency_id!r} ceiling {field}",
                    )
                try:
                    ceiling_pattern = re.compile(ceiling["pattern"], re.MULTILINE)
                except re.error as exc:
                    raise CheckError(
                        f"dependency {dependency_id!r} has invalid ceiling regex: {exc}"
                    ) from exc
                if "version" not in ceiling_pattern.groupindex:
                    raise CheckError(
                        f"dependency {dependency_id!r} ceiling requires a named "
                        "version group"
                    )
                patterns[ceiling_pattern_key(dependency_id)] = ceiling_pattern
        elif any(field in dependency for field in ("source", "policy", "ceiling")):
            raise CheckError(
                f"dependency {dependency_id!r} may not define source, policy, "
                "or ceiling"
            )
        if classification == "repo-coupled":
            require_string(
                dependency.get("authority"), f"dependency {dependency_id!r} authority"
            )
        elif classification != "pinned":
            require_string(
                dependency.get("version_source"),
                f"dependency {dependency_id!r} version_source",
            )

    for repository, dependency_ids in REPOSITORIES.items():
        validate_repository_name(repository)
        if not isinstance(dependency_ids, list) or not dependency_ids:
            raise CheckError(f"repository {repository!r} requires dependencies")
        if not all(isinstance(item, str) for item in dependency_ids):
            raise CheckError(
                f"repository {repository!r} dependency names must be strings"
            )
        if len(dependency_ids) != len(set(dependency_ids)):
            raise CheckError(f"repository {repository!r} has duplicate dependencies")
        missing = sorted(set(dependency_ids) - set(DEPENDENCIES))
        if missing:
            raise CheckError(
                f"repository {repository!r} references unknown dependencies: "
                + ", ".join(missing)
            )
    return patterns


def source_url(source: dict[str, str]) -> str:
    if source["kind"] == "git_tags":
        return f"https://github.com/{source['repository']}.git"
    if source["kind"] == "npm":
        package = urllib.parse.quote(source["package"], safe="@")
        return f"https://registry.npmjs.org/{package}"
    if source["kind"] == "pypi":
        return f"https://pypi.org/pypi/{source['package']}/json"
    raise CheckError(f"unsupported source kind {source['kind']!r}")


def source_description(source: dict[str, str]) -> str:
    url = source_url(source)
    return f"{url} tags" if source["kind"] == "git_tags" else url


def validate_fixed_endpoint(url: str, expected_url: str) -> None:
    try:
        parsed = urllib.parse.urlsplit(url)
        expected = urllib.parse.urlsplit(expected_url)
        port = parsed.port
    except (TypeError, ValueError) as exc:
        raise CheckError(f"invalid package lookup URL: {exc}") from exc
    if (
        parsed.scheme != "https"
        or parsed.hostname != expected.hostname
        or parsed.path != expected.path
        or parsed.query
        or parsed.fragment
        or parsed.username is not None
        or parsed.password is not None
        or port is not None
    ):
        raise CheckError("package lookup redirected outside its fixed public endpoint")


class FixedEndpointRedirectHandler(urllib.request.HTTPRedirectHandler):
    def __init__(self, expected_url: str) -> None:
        self.expected_url = expected_url
        super().__init__()

    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: Any,
        code: int,
        msg: str,
        headers: Any,
        newurl: str,
    ) -> Optional[urllib.request.Request]:
        validate_fixed_endpoint(newurl, self.expected_url)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def safe_error_detail(exc: Exception) -> str:
    """Summarize a failure without exposing paths, URLs, or response data."""
    name = type(exc).__name__
    if isinstance(exc, urllib.error.HTTPError):
        return f"HTTP {exc.code}"
    if isinstance(exc, urllib.error.URLError):
        return f"{name} ({type(exc.reason).__name__})"
    if isinstance(exc, OSError) and exc.errno is not None:
        return f"{name} (errno {exc.errno})"
    return name


class Fetcher:
    def __init__(self) -> None:
        self.cache: dict[str, Any] = {}

    def get_package_json(
        self, source: dict[str, str], *, max_bytes: Optional[int] = None
    ) -> dict[str, Any]:
        url = source_url(source)
        if url in self.cache:
            return self.cache[url]
        validate_fixed_endpoint(url, url)
        accept = (
            "application/vnd.npm.install-v1+json"
            if source["kind"] == "npm"
            else "application/json"
        )
        request = urllib.request.Request(
            url,
            headers={
                "Accept": accept,
                "User-Agent": "openshift-release-devcontainer-dependency-report/1",
            },
        )
        opener = urllib.request.build_opener(FixedEndpointRedirectHandler(url))
        try:
            with opener.open(request, timeout=30) as response:
                validate_fixed_endpoint(response.geturl(), url)
                body = (
                    response.read()
                    if max_bytes is None
                    else response.read(max_bytes + 1)
                )
                if max_bytes is not None and len(body) > max_bytes:
                    raise CheckError(
                        f"package metadata for {source['package']} exceeds the "
                        f"{max_bytes}-byte response size limit"
                    )
                text = body.decode("utf-8")
        except (
            OSError,
            UnicodeError,
            urllib.error.HTTPError,
            http.client.HTTPException,
        ) as exc:
            detail = str(exc) if max_bytes is None else safe_error_detail(exc)
            raise CheckError(
                f"package lookup failed for {source_description(source)}: {detail}"
            ) from exc
        try:
            payload = json.loads(text)
        except json.JSONDecodeError as exc:
            raise CheckError(
                f"package lookup returned invalid JSON for {source_description(source)}: {exc}"
            ) from exc
        except (ValueError, RecursionError) as exc:
            if max_bytes is None:
                raise
            raise CheckError(
                f"package lookup could not parse JSON for {source_description(source)} "
                f"({safe_error_detail(exc)})"
            ) from exc
        if not isinstance(payload, dict):
            raise CheckError(
                f"package lookup returned a non-object for {source_description(source)}"
            )
        self.cache[url] = payload
        return payload


def sanitize_git_stderr(stderr: str) -> str:
    message = " ".join(stderr.splitlines())
    message = re.sub(r"(https?://)[^/@\s]+@", r"\1<redacted>@", message)
    message = re.sub(r"(ssh://)[^@\s]+@", r"\1<redacted>@", message)
    return message[-500:] or "no stderr"


def run_git(
    repository_root: Optional[Path], arguments: list[str]
) -> subprocess.CompletedProcess[str]:
    command = ["git"]
    if repository_root is not None:
        command.extend(["-C", str(repository_root)])
    command.extend(arguments)
    try:
        return subprocess.run(
            command,
            check=False,
            capture_output=True,
            text=True,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise CheckError(f"could not run git: {exc}") from exc


def checked_git(
    repository_root: Optional[Path], arguments: list[str], operation: str
) -> str:
    completed = run_git(repository_root, arguments)
    if completed.returncode != 0:
        raise CheckError(
            f"{operation} failed (git exit {completed.returncode}): "
            f"{sanitize_git_stderr(completed.stderr)}"
        )
    return completed.stdout


def repository_from_remote(remote: str) -> Optional[str]:
    scp_match = re.fullmatch(
        r"git@github\.com:([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?", remote
    )
    if scp_match:
        return scp_match.group(1)
    try:
        parsed = urllib.parse.urlsplit(remote)
        port = parsed.port
    except ValueError:
        return None
    if (
        parsed.scheme not in {"https", "ssh"}
        or parsed.hostname != "github.com"
        or parsed.query
        or parsed.fragment
        or port is not None
    ):
        return None
    if parsed.scheme == "https" and (
        parsed.username is not None or parsed.password is not None
    ):
        return None
    if parsed.scheme == "ssh" and parsed.username not in {None, "git"}:
        return None
    path = parsed.path.removeprefix("/").removesuffix(".git")
    return path if REPOSITORY_NAME.fullmatch(path) else None


def job_spec_workdir_repository() -> str:
    raw_spec = os.environ.get("JOB_SPEC")
    if not raw_spec:
        raise CheckError(
            "checkout has no public origin remote and JOB_SPEC is unavailable for identity"
        )
    try:
        spec = json.loads(raw_spec)
    except json.JSONDecodeError as exc:
        raise CheckError(f"JOB_SPEC is not valid JSON: {exc}") from exc
    if not isinstance(spec, dict):
        raise CheckError("JOB_SPEC root is not an object")
    refs: list[dict[str, Any]] = []
    primary = spec.get("refs")
    if "refs" in spec:
        if not isinstance(primary, dict):
            raise CheckError("JOB_SPEC refs is not a reference object")
        refs.append(primary)
    extra_refs = spec.get("extra_refs", [])
    if not isinstance(extra_refs, list) or not all(
        isinstance(ref, dict) for ref in extra_refs
    ):
        raise CheckError("JOB_SPEC extra_refs is not a list of reference objects")
    refs.extend(extra_refs)
    if not refs:
        raise CheckError("JOB_SPEC contains no checkout references")
    for ref in refs:
        if "workdir" in ref and not isinstance(ref["workdir"], bool):
            raise CheckError("JOB_SPEC reference workdir must be boolean")
    explicit_workdirs = [ref for ref in refs if ref.get("workdir") is True]
    if len(explicit_workdirs) > 1:
        raise CheckError("JOB_SPEC contains multiple workdir references")
    workdir_ref = explicit_workdirs[0] if explicit_workdirs else refs[0]
    org = workdir_ref.get("org")
    repo = workdir_ref.get("repo")
    if not isinstance(org, str) or not isinstance(repo, str):
        raise CheckError("JOB_SPEC workdir reference has no repository identity")
    repository = f"{org}/{repo}"
    validate_repository_name(repository)
    return repository


def validate_checkout_identity(repository: str, repository_root: Path) -> str:
    remote = run_git(repository_root, ["config", "--get", "remote.origin.url"])
    if remote.returncode == 0:
        remote_repository = repository_from_remote(remote.stdout.strip())
        if remote_repository != repository:
            raise CheckError(
                "local checkout origin does not match the selected public repository"
            )
        return "public-origin-remote"
    if remote.returncode != 1 or remote.stdout.strip() or remote.stderr.strip():
        raise CheckError(
            f"could not inspect checkout origin (git exit {remote.returncode}): "
            f"{sanitize_git_stderr(remote.stderr)}"
        )
    if repository_root != Path("/workspace"):
        raise CheckError(
            "local checkout without a public origin remote must be the CI /workspace workdir"
        )
    if job_spec_workdir_repository() != repository:
        raise CheckError("JOB_SPEC workdir does not match the selected repository")
    return "job-spec-workdir"


def local_repository_revision(repository_root: Path) -> str:
    output = checked_git(
        repository_root,
        ["rev-parse", "--show-toplevel", "HEAD"],
        "determining local checkout revision",
    ).splitlines()
    if len(output) != 2:
        raise CheckError("git returned an unexpected checkout root/revision response")
    checkout_root, revision = output
    try:
        root_matches = Path(checkout_root).resolve() == repository_root.resolve()
    except (OSError, RuntimeError) as exc:
        raise CheckError(
            f"could not validate the local Git checkout root: {exc}"
        ) from exc
    if not root_matches:
        raise CheckError("--repository-root is not the selected Git checkout root")
    if not COMMIT_SHA.fullmatch(revision):
        raise CheckError("git returned an invalid local HEAD revision")
    return revision


def local_inventory_source(
    repository_root: Path,
    file_paths: list[str],
    revision: str,
    captured_files: dict[str, Union[bytes, CheckError]],
) -> str:
    output = checked_git(
        repository_root,
        [
            "--no-optional-locks",
            "status",
            "--porcelain=v1",
            "--untracked-files=all",
            "--",
            *sorted(set(file_paths)),
        ],
        "inspecting local working tree",
    )
    dirty = bool(output)
    for file_path, captured in captured_files.items():
        if isinstance(captured, CheckError):
            dirty = True
            continue
        entry = checked_git(
            repository_root,
            ["ls-tree", "--full-tree", revision, "--", file_path],
            f"finding committed input {file_path}",
        ).strip()
        if not entry:
            dirty = True
            continue
        fields = entry.partition("\t")[0].split()
        if len(fields) != 3 or fields[1] != "blob":
            raise CheckError(f"git returned an invalid tree entry for {file_path}")
        try:
            hashed = subprocess.run(
                [
                    "git",
                    "-C",
                    str(repository_root),
                    "hash-object",
                    f"--path={file_path}",
                    "--stdin",
                ],
                input=captured,
                check=False,
                capture_output=True,
                timeout=30,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            raise CheckError(
                f"could not hash captured input {file_path}: {exc}"
            ) from exc
        if hashed.returncode != 0:
            raise CheckError(
                f"hashing captured input {file_path} failed (git exit "
                f"{hashed.returncode}): "
                f"{sanitize_git_stderr(hashed.stderr.decode('utf-8', errors='replace'))}"
            )
        if hashed.stdout.decode("ascii", errors="replace").strip() != fields[2]:
            dirty = True
    return "local-checkout-dirty" if dirty else "local-checkout-clean"


def git_tag_versions(source: dict[str, str]) -> list[str]:
    prefix = source["tag_prefix"]
    output = checked_git(
        None,
        [
            "ls-remote",
            "--tags",
            "--refs",
            source_url(source),
            f"refs/tags/{prefix}*",
        ],
        f"listing public tags for source {source['repository']}",
    )
    versions: list[str] = []
    for line in output.splitlines():
        fields = line.split()
        if len(fields) != 2 or not fields[1].startswith("refs/tags/"):
            raise CheckError("git ls-remote returned an unexpected tag record")
        versions.append(fields[1].removeprefix("refs/tags/"))
    return versions


def source_versions(source: dict[str, str], fetcher: Fetcher) -> list[str]:
    kind = source["kind"]
    if kind == "git_tags":
        return git_tag_versions(source)
    payload = fetcher.get_package_json(source)
    if kind == "npm":
        releases = payload.get("versions")
        if not isinstance(releases, dict):
            raise CheckError("npm response has no version map")
        versions: list[str] = []
        for version, metadata in releases.items():
            if not isinstance(version, str) or not isinstance(metadata, dict):
                raise CheckError("npm version map has an invalid entry")
            if not metadata.get("deprecated"):
                versions.append(version)
        return versions
    if kind == "pypi":
        releases = payload.get("releases")
        if not isinstance(releases, dict):
            raise CheckError("PyPI response has no version map")
        versions = []
        for version, files in releases.items():
            if not isinstance(version, str) or not isinstance(files, list):
                raise CheckError("PyPI version map has an invalid entry")
            if not all(isinstance(item, dict) for item in files):
                raise CheckError("PyPI version file list has an invalid entry")
            if files and any(not item.get("yanked") for item in files):
                versions.append(version)
        return versions
    raise CheckError(f"unsupported source kind {kind!r}")


def latest_allowed(
    source: dict[str, str],
    policy: dict[str, str],
    fetcher: Fetcher,
    ceiling: Optional[tuple[int, int, int]] = None,
) -> tuple[str, tuple[int, int, int]]:
    prefix = source.get("tag_prefix", "")
    candidates: list[tuple[tuple[int, int, int], str]] = []
    for value in source_versions(source, fetcher):
        try:
            parsed = parse_version(value, prefix)
        except CheckError:
            continue
        if version_in_policy(parsed, policy) and (ceiling is None or parsed <= ceiling):
            candidates.append((parsed, value.removeprefix(prefix)))
    if not candidates:
        raise CheckError(
            "version source returned no stable version inside the policy range"
            + ("" if ceiling is None else " at or below the repository pin")
        )
    parsed, rendered = max(candidates)
    return rendered, parsed


def selected_dependencies(repository: str) -> list[tuple[str, dict[str, Any]]]:
    validate_repository_name(repository)
    dependency_ids = REPOSITORIES.get(repository)
    if dependency_ids is None:
        raise CheckError(
            f"selected repository {repository!r} is not in embedded policy"
        )
    return [
        (dependency_id, DEPENDENCIES[dependency_id]) for dependency_id in dependency_ids
    ]


def repository_file(repository_root: Path, file_path: str) -> Path:
    relative = Path(file_path)
    if relative.is_absolute() or ".." in relative.parts:
        raise CheckError(f"repository file must be a safe relative path: {file_path!r}")
    try:
        root = repository_root.resolve()
        candidate = (root / relative).resolve()
    except (OSError, RuntimeError) as exc:
        raise CheckError(
            f"could not resolve local repository file {file_path!r}: {exc}"
        ) from exc
    try:
        candidate.relative_to(root)
    except ValueError as exc:
        raise CheckError(
            f"repository file escapes the local checkout: {file_path!r}"
        ) from exc
    return candidate


def capture_repository_files(
    repository_root: Path, file_paths: list[str]
) -> dict[str, Union[bytes, CheckError]]:
    captured: dict[str, Union[bytes, CheckError]] = {}
    for file_path in sorted(set(file_paths)):
        try:
            captured[file_path] = repository_file(
                repository_root, file_path
            ).read_bytes()
        except (CheckError, OSError) as exc:
            captured[file_path] = CheckError(
                f"could not read local repository file {file_path}: {exc}"
            )
    return captured


def ensure_output_outside_repository(output_dir: Path, repository_root: Path) -> None:
    try:
        root = repository_root.resolve()
        output = output_dir.resolve()
    except (OSError, RuntimeError) as exc:
        raise CheckError(
            f"could not resolve repository or output directory: {exc}"
        ) from exc
    try:
        output.relative_to(root)
    except ValueError:
        return
    raise CheckError(
        f"output directory {output} is inside target repository {root}; refusing to write"
    )


def atomic_write_text(destination: Path, content: str) -> None:
    temporary: Optional[Path] = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=destination.parent,
            prefix=f".{destination.name}.",
            delete=False,
        ) as stream:
            temporary = Path(stream.name)
            stream.write(content)
        temporary.chmod(0o644)
        temporary.replace(destination)
    except BaseException:
        if temporary is not None:
            try:
                temporary.unlink()
            except OSError:
                pass
        raise


def extract_current(content: str, pattern: re.Pattern[str]) -> str:
    matches = list(pattern.finditer(content))
    if len(matches) != 1:
        raise CheckError(
            f"extraction pattern matched {len(matches)} times; exactly one match is required"
        )
    return matches[0].group("version")


def check(
    repository: str,
    dependencies: list[tuple[str, dict[str, Any]]],
    patterns: dict[str, re.Pattern[str]],
    fetcher: Fetcher,
    captured_files: dict[str, Union[bytes, CheckError]],
    repository_revision: str,
) -> list[dict[str, Any]]:
    results: list[dict[str, Any]] = []
    file_cache: dict[str, Union[str, CheckError]] = {}
    source_cache: dict[
        tuple[str, str, str, Optional[tuple[int, int, int]]],
        tuple[str, tuple[int, int, int]],
    ] = {}

    def read_file(file_path: str) -> str:
        if file_path not in file_cache:
            try:
                captured = captured_files[file_path]
                if isinstance(captured, CheckError):
                    raise captured
                file_cache[file_path] = captured.decode("utf-8")
            except (CheckError, UnicodeError) as exc:
                file_cache[file_path] = CheckError(
                    f"could not read local repository file {file_path}: {exc}"
                )
        content = file_cache[file_path]
        if isinstance(content, CheckError):
            raise content
        return content

    for dependency_id, dependency in dependencies:
        file_path = dependency["file"]
        row: dict[str, Any] = {
            "repository": repository,
            "revision": repository_revision,
            "file": file_path,
            "dependency": dependency["name"],
            "classification": dependency["classification"],
            "current": None,
            "proposed": None,
            "version_source": dependency.get("version_source")
            or dependency.get("authority"),
            "authority": dependency.get("authority"),
            "status": dependency["classification"],
            "rationale": dependency["rationale"],
            "error": None,
        }
        try:
            current = extract_current(read_file(file_path), patterns[dependency_id])
            row["current"] = current
            if dependency["classification"] == "pinned":
                source_name = dependency["source"]
                source = SOURCES[source_name]
                row["version_source"] = source_description(source)
                current_parsed = parse_version(current)
                if not version_in_policy(current_parsed, dependency["policy"]):
                    raise CheckError(
                        "current version is outside the explicit policy range"
                    )
                ceiling_parsed: Optional[tuple[int, int, int]] = None
                ceiling_text = ""
                if dependency.get("ceiling"):
                    ceiling_file = dependency["ceiling"]["file"]
                    try:
                        ceiling = extract_current(
                            read_file(ceiling_file),
                            patterns[ceiling_pattern_key(dependency_id)],
                        )
                    except CheckError as exc:
                        raise CheckError(
                            f"repository pin in {ceiling_file}: {exc}"
                        ) from exc
                    ceiling_parsed = parse_version(ceiling)
                    if not version_in_policy(ceiling_parsed, dependency["policy"]):
                        raise CheckError(
                            f"repository pin {ceiling} in {ceiling_file} is outside "
                            "the explicit policy range"
                        )
                    ceiling_text = (
                        f" and at or below the {ceiling} pinned in {ceiling_file}"
                    )
                    if current_parsed >= ceiling_parsed:
                        # Already at (or past) the repository pin: nothing newer
                        # may be proposed, and a downgrade never is.
                        row["proposed"] = current
                        row["status"] = "no_change"
                        row["rationale"] = (
                            f"{dependency['rationale']} The current version already "
                            f"reaches the {ceiling} pinned in {ceiling_file}; "
                            "downgrades are never proposed."
                        )
                        results.append(row)
                        continue
                cache_key = (
                    source_name,
                    dependency["policy"]["min_inclusive"],
                    dependency["policy"].get("max_exclusive", ""),
                    ceiling_parsed,
                )
                if cache_key not in source_cache:
                    source_cache[cache_key] = latest_allowed(
                        source, dependency["policy"], fetcher, ceiling_parsed
                    )
                proposed, proposed_parsed = source_cache[cache_key]
                if proposed_parsed > current_parsed:
                    row["proposed"] = proposed
                    row["status"] = "update_available"
                    row["rationale"] = (
                        f"{dependency['rationale']} Newest stable version "
                        f"{policy_range_text(dependency['policy'])}{ceiling_text} "
                        f"is {proposed}."
                    )
                else:
                    row["proposed"] = current
                    row["status"] = "no_change"
                    row["rationale"] = (
                        f"{dependency['rationale']} No newer stable version was found "
                        f"inside the explicit policy range{ceiling_text}; downgrades "
                        "are never proposed."
                    )
        except (CheckError, re.error) as exc:
            row["status"] = "error"
            row["error"] = str(exc)
        results.append(row)
    return results


def non_yanked_pypi_files(version: str, files: Any) -> list[dict[str, Any]]:
    if not isinstance(files, list) or any(
        not isinstance(file, dict) or not isinstance(file.get("yanked"), bool)
        for file in files
    ):
        raise CheckError(f"release {version} has invalid file or yanked metadata")
    return [file for file in files if not file["yanked"]]


def agentic_ci_wheel(
    version: str, files: list[dict[str, Any]], python: tuple[int, ...]
) -> Optional[dict[str, str]]:
    filename = f"agentic_ci-{version}-py3-none-any.whl"
    for file in files:
        if file.get("filename") != filename or file.get("packagetype") != "bdist_wheel":
            continue
        requirement = file.get("requires_python")
        if not isinstance(requirement, str):
            continue
        bounds = PYTHON_RANGE.fullmatch(requirement.strip())
        if not bounds:
            continue
        lower, upper = (
            tuple(int(part) for part in value.split(".")) if value else ()
            for value in bounds.groups()
        )
        if python < lower or (upper and python >= upper):
            continue
        digests = file.get("digests")
        sha256 = digests.get("sha256") if isinstance(digests, dict) else None
        if isinstance(sha256, str) and re.fullmatch(r"[a-f0-9]{64}", sha256):
            return {
                "filename": filename,
                "requires_python": requirement,
                "sha256": sha256,
            }
    return None


def fetch_agentic_ci_metadata(
    fetcher: Fetcher, source: dict[str, str]
) -> dict[str, Any]:
    if not hasattr(signal, "SIGALRM"):
        raise CheckError("bounded PyPI advisory lookup requires POSIX timing support")

    def timed_out(_signum: int, _frame: Any) -> None:
        raise CheckError("public PyPI advisory lookup exceeded its deadline")

    previous = signal.signal(signal.SIGALRM, timed_out)
    signal.alarm(AGENTIC_CI_LOOKUP_TIMEOUT)
    try:
        return fetcher.get_package_json(source, max_bytes=AGENTIC_CI_METADATA_LIMIT)
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)


def check_agentic_ci(repository: str, fetcher: Fetcher) -> dict[str, Any]:
    """Compare one runtime observation with PyPI without inferring a config pin."""
    source = SOURCES["agentic-ci"]
    package = source["package"]
    series_display = ".".join(map(str, AGENTIC_CI_SERIES)) + ".x"
    python = tuple(sys.version_info[:3])
    owner, name = repository.split("/")
    advisory: dict[str, Any] = {
        "schema_version": 1,
        "advisory_only": True,
        "package": package,
        "job_repository": repository,
        "observation_source": "running interpreter importlib.metadata",
        "observed_version": None,
        "python_version": ".".join(map(str, python)),
        "python_release_level": sys.version_info.releaselevel,
        "release_config": {
            "repository": "openshift/release",
            "path": f"ci-operator/config/{repository}/{owner}-{name}-main__agentic.yaml",
            "revision": None,
            "pin": None,
        },
        "version_source": source_description(source),
        "status": "unverified",
        "candidate": None,
        "newer_series": [],
        "newer_patches_without_verified_wheel": [],
    }
    try:
        distributions = list(metadata.distributions(name=package))
        if len(distributions) != 1:
            raise CheckError(
                f"expected one {package} distribution, found {len(distributions)}"
            )
        installed = distributions[0].metadata
        names = installed.get_all("Name") or []
        versions = installed.get_all("Version") or []
        if (
            len(names) != 1
            or not isinstance(names[0], str)
            or re.sub(r"[-_.]+", "-", names[0].lower()) != package
            or len(versions) != 1
            or not isinstance(versions[0], str)
        ):
            raise CheckError("requires one matching Name and one version")
        observed = versions[0]
        if (
            len(observed) > 80
            or not observed.isascii()
            or not STABLE_VERSION.fullmatch(observed)
        ):
            raise CheckError("version is not a stable three-part version")
        current = parse_version(observed)
        advisory["observed_version"] = observed
        if current[:2] != AGENTIC_CI_SERIES:
            raise CheckError(
                f"version is outside the maintained {series_display} series"
            )
        if sys.version_info.releaselevel != "final":
            raise CheckError("wheel compatibility requires a final Python interpreter")
    except CheckError as exc:
        advisory["reason"] = f"Installed {package} metadata: {exc}"
        return advisory
    except (OSError, UnicodeError, MessageError) as exc:
        advisory["reason"] = (
            f"Could not read installed {package} metadata ({safe_error_detail(exc)})"
        )
        return advisory

    try:
        payload = fetch_agentic_ci_metadata(fetcher, source)
        info, releases = payload.get("info"), payload.get("releases")
        if not isinstance(info, dict) or info.get("name") != package:
            raise CheckError(f"project metadata does not identify {package}")
        if not isinstance(releases, dict) or observed not in releases:
            raise CheckError(f"release metadata is missing observed version {observed}")
        observed_files = non_yanked_pypi_files(observed, releases[observed])
        if not agentic_ci_wheel(observed, observed_files, python):
            raise CheckError(
                f"observed version {observed} has no verified non-yanked wheel "
                "for this interpreter"
            )

        patches: dict[tuple[int, int, int], list[dict[str, Any]]] = {}
        later_series: dict[tuple[int, ...], tuple[int, int, int]] = {}
        for version, files in releases.items():
            try:
                parsed = parse_version(version)
            except CheckError:
                continue
            if parsed <= current or version != ".".join(map(str, parsed)):
                continue
            published = non_yanked_pypi_files(version, files)
            if not published:
                continue
            if parsed[:2] == AGENTIC_CI_SERIES:
                patches[parsed] = published
            else:
                series = parsed[:2]
                later_series[series] = max(parsed, later_series.get(series, parsed))
        advisory["newer_series"] = [
            ".".join(map(str, version))
            for version in sorted(later_series.values(), reverse=True)
        ]
        if not patches:
            advisory.update(
                status="no_newer_patch",
                reason=f"PyPI has no newer final {series_display} patch with non-yanked files",
            )
            return advisory
        for parsed in sorted(patches, reverse=True):
            version = ".".join(map(str, parsed))
            wheel = agentic_ci_wheel(version, patches[parsed], python)
            if wheel:
                advisory.update(
                    status="candidate_available",
                    candidate={"version": version, **wheel},
                    reason="PyPI wheel metadata matches this interpreter",
                )
                return advisory
            advisory["newer_patches_without_verified_wheel"].append(version)
        raise CheckError(
            f"no newer final {series_display} patch has a verified wheel for this interpreter"
        )
    except CheckError as exc:
        advisory["reason"] = f"PyPI {package} advisory: {exc}"
    return advisory


def write_reports(
    results: list[dict[str, Any]],
    output_dir: Path,
    *,
    repository: str,
    repository_revision: str,
    inventory_source: str,
    checkout_identity: str,
) -> str:
    output_dir.mkdir(parents=True, exist_ok=True)
    generated_at = dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat()
    document = {
        "schema_version": 1,
        "generated_at": generated_at,
        "policy": {
            "source": "embedded in openshift-devcontainer-dependency-report-commands.py",
            "schema_version": 1,
        },
        "repository": {
            "name": repository,
            "revision": repository_revision,
            "inventory_source": inventory_source,
            "checkout_identity": checkout_identity,
        },
        "scope_notes": REPORT_NOTES,
        "results": results,
    }
    atomic_write_text(
        output_dir / "devcontainer-dependency-report.json",
        json.dumps(document, indent=2, sort_keys=True) + "\n",
    )
    counts: dict[str, int] = {}
    for row in results:
        counts[row["status"]] = counts.get(row["status"], 0) + 1
    lines = [
        "# Devcontainer dependency report",
        "",
        f"Generated: {generated_at}",
        "",
        "Policy: embedded and co-versioned with the checker script",
        "",
        f"Repository revision: `{repository}@{repository_revision}`",
        "",
        f"Inventory source: `{inventory_source}`",
        "",
        f"Checkout identity: `{checkout_identity}`",
        "",
        "This report is advisory. It does not claim compatibility or modify dependencies.",
        "",
        "## Scope notes",
        "",
        *[f"- {note}" for note in REPORT_NOTES],
        "",
        "## Summary",
        "",
    ]
    lines.extend(f"- {key}: {counts[key]}" for key in sorted(counts))
    lines.extend(
        [
            "",
            "## Inventory",
            "",
            "| Repository | File | Dependency | Class | Current | Proposed | Status | Version source / authority | Rationale |",
            "|---|---|---|---|---|---|---|---|---|",
        ]
    )
    for row in results:
        values = [
            row["repository"],
            row["file"],
            row["dependency"],
            row["classification"],
            row["current"] or "—",
            row["proposed"] or "—",
            row["status"],
            row["version_source"] or row["authority"] or "—",
            row["error"] or row["rationale"],
        ]
        lines.append(
            "| "
            + " | ".join(
                str(value).replace("|", "\\|").replace("\n", " ") for value in values
            )
            + " |"
        )
    markdown = "\n".join(lines) + "\n"
    atomic_write_text(output_dir / "devcontainer-dependency-report.md", markdown)
    return markdown


def write_agentic_ci_advisory(
    output_dir: Path, inventory_markdown: str, agentic_ci: dict[str, Any]
) -> None:
    detail = "- Details and later series: [agentic-ci-advisory.json](agentic-ci-advisory.json)."
    try:
        atomic_write_text(
            output_dir / "agentic-ci-advisory.json",
            json.dumps(agentic_ci, indent=2, sort_keys=True) + "\n",
        )
    except OSError as exc:
        print(
            f"could not write agentic-ci advisory artifact ({safe_error_detail(exc)})",
            file=sys.stderr,
        )
        detail = "- The separate advisory artifact could not be written."
    candidate = agentic_ci["candidate"]
    lines = [
        "",
        "## openshift/release advisory",
        "",
        f"- agentic-ci observed in this runtime: `{agentic_ci['observed_version'] or 'unknown'}`",
        f"- Python: `{agentic_ci['python_version']}` ({agentic_ci['python_release_level']})",
        f"- Status: `{agentic_ci['status']}`. {agentic_ci['reason']}.",
        f"- Candidate for this interpreter: `{candidate['version'] if candidate else 'none'}`",
        "- The configured pin and release config revision are unverified.",
        detail,
    ]
    try:
        atomic_write_text(
            output_dir / "devcontainer-dependency-report.md",
            inventory_markdown + "\n".join(lines) + "\n",
        )
    except OSError as exc:
        print(
            f"could not append agentic-ci advisory to Markdown ({safe_error_detail(exc)})",
            file=sys.stderr,
        )


def parse_args(argv: list[str]) -> argparse.Namespace:
    default_output = os.environ.get(
        "ARTIFACT_DIR", "artifacts/devcontainer-dependency-report"
    )
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repository",
        default=os.environ.get("DEVCONTAINER_DEPENDENCY_REPOSITORY"),
        help="one public repository named in the embedded policy",
    )
    parser.add_argument(
        "--repository-root",
        default=Path("/workspace"),
        type=Path,
        help="local checkout of the selected repository (default: /workspace)",
    )
    parser.add_argument("--output-dir", default=default_output, type=Path)
    parser.add_argument(
        "--fail-on-errors", action=argparse.BooleanOptionalAction, default=True
    )
    return parser.parse_args(argv)


def main(argv: Optional[list[str]] = None) -> int:
    args = parse_args(argv or sys.argv[1:])
    phase = "validating embedded policy"
    try:
        patterns = validate_policy()
        if not args.repository:
            raise CheckError(
                "--repository or DEVCONTAINER_DEPENDENCY_REPOSITORY is required"
            )
        phase = "selecting repository policy"
        dependencies = selected_dependencies(args.repository)
        file_paths = required_files(dependencies)
        phase = "validating target checkout"
        if not args.repository_root.is_dir():
            raise CheckError(
                f"target repository checkout does not exist: {args.repository_root}"
            )
        revision = local_repository_revision(args.repository_root)
        checkout_identity = validate_checkout_identity(
            args.repository, args.repository_root
        )
        captured_files = capture_repository_files(args.repository_root, file_paths)
        inventory_source = local_inventory_source(
            args.repository_root, file_paths, revision, captured_files
        )
        ensure_output_outside_repository(args.output_dir, args.repository_root)
        phase = "checking dependency versions"
        fetcher = Fetcher()
        results = check(
            args.repository,
            dependencies,
            patterns,
            fetcher,
            captured_files,
            revision,
        )
        phase = "writing report artifacts"
        inventory_markdown = write_reports(
            results,
            args.output_dir,
            repository=args.repository,
            repository_revision=revision,
            inventory_source=inventory_source,
            checkout_identity=checkout_identity,
        )
    except (OSError, CheckError) as exc:
        print(
            f"devcontainer dependency report failed during {phase}: {exc}",
            file=sys.stderr,
        )
        return 2
    agentic_ci = check_agentic_ci(args.repository, fetcher)
    write_agentic_ci_advisory(args.output_dir, inventory_markdown, agentic_ci)
    for row in results:
        suffix = f": {row['error']}" if row["error"] else ""
        print(
            f"{row['repository']} {row['file']} {row['dependency']}: "
            f"{row['status']}{suffix}"
        )
    errors = sum(row["status"] == "error" for row in results)
    print(f"wrote {len(results)} inventory rows to {args.output_dir}; errors={errors}")
    return 1 if errors and args.fail_on_errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
