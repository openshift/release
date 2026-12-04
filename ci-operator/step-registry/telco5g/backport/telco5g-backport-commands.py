#!/usr/bin/env python3
"""Request selective backports for the merged PRs in a Prow postsubmit push."""

import json
from http.client import HTTPException
import os
from pathlib import Path
import re
import socket
import time
import urllib.error
import urllib.request


def wait_for_retry(request, reason, attempt, delay):
    print(f"GitHub {request.get_method()} failed ({reason}); "
          f"retrying attempt {attempt + 1}/5 in {delay:g}s", flush=True)
    time.sleep(delay)


def github(path, token, body=None):
    request = urllib.request.Request(
        "https://api.github.com" + path,
        data=None if body is None else json.dumps(body).encode(),
        headers={
            "Authorization": "Bearer " + token,
            "Accept": "application/vnd.github+json",
            "Content-Type": "application/json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    # Five attempts in total, including the initial request. Retrying a POST
    # after a lost response can repeat a comment already accepted by GitHub.
    attempt = 0
    while True:
        attempt += 1
        delay = 2 ** attempt
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            headers = error.headers or {}
            rate_limited = error.code == 429 or (
                error.code == 403 and (
                    headers.get("Retry-After") is not None
                    or headers.get("X-RateLimit-Remaining") == "0"
                )
            )
            if error.code == 403 and not rate_limited:
                # Secondary limits may only be identified in the JSON message.
                # Bound the read and never print the response body.
                try:
                    details = json.loads(error.read(65536))
                    rate_limited = isinstance(details, dict) and (
                        "secondary rate limit" in str(details.get("message", "")).lower()
                    )
                except (ValueError, OSError, HTTPException):
                    pass  # Preserve the original 403 if it cannot be classified.
            error.close()
            if attempt == 5 or not (rate_limited or error.code == 408 or 500 <= error.code < 600):
                raise
            if rate_limited:
                delay = max(delay, 60 * 2 ** (attempt - 1))
            try:
                if headers.get("Retry-After") is not None:
                    delay = max(delay, float(headers["Retry-After"]))
                if headers.get("X-RateLimit-Remaining") == "0" and headers.get("X-RateLimit-Reset"):
                    delay = max(delay, float(headers["X-RateLimit-Reset"]) - time.time() + 1)
            except ValueError:
                pass  # Keep the backoff if a server returns a malformed header.
            wait_for_retry(request, f"HTTP {error.code}", attempt, delay)
        except (urllib.error.URLError, TimeoutError, socket.timeout, ConnectionError, HTTPException) as error:
            if attempt == 5:
                raise
            wait_for_retry(request, type(error).__name__, attempt, delay)


def pages(path, token, key=None):
    page = 1
    while True:
        response = github(f"{path}?per_page=100&page={page}", token)
        items = response if key is None else response[key]
        yield from items
        if len(items) < 100:
            return
        page += 1


def main():
    spec = json.loads(os.environ["JOB_SPEC"])
    refs = spec.get("refs") or {}
    repository = os.environ["BACKPORT_REPOSITORY"]
    source = os.environ["SOURCE_BRANCH"]
    target = os.environ["TARGET_BRANCH"]
    if (spec.get("type") != "postsubmit" or refs.get("base_ref") != source
            or f"{refs.get('org')}/{refs.get('repo')}" != repository):
        print("Skipping: not a postsubmit for the configured repository/source branch.")
        return
    if source == target:
        raise ValueError("Source and target branches must differ")

    # Prow's trigger plugin preserves PushEvent.Compare in refs.base_link.
    # Use that range, rather than HEAD~1, to include every PR in a batched push.
    match = re.fullmatch(
        rf"https://github\.com/{re.escape(repository)}/compare/"
        r"([0-9a-f]{7,40})\.\.\.([0-9a-f]{7,40})",
        refs.get("base_link", ""),
    )
    if not match or set(match[1]) == {"0"}:
        print("Skipping: push has no existing source-branch comparison (e.g. branch creation).")
        return
    before, after = match.groups()
    if not refs.get("base_sha", "").startswith(after):
        raise ValueError("Push comparison does not match the postsubmit SHA")
    token = Path(os.environ["GITHUB_TOKEN_PATH"]).read_text(encoding="utf-8").strip()
    api = f"/repos/{repository}"
    comparison = f"{api}/compare/{before}...{refs['base_sha']}"
    summary = github(comparison + "?per_page=1", token)
    if summary["status"] != "ahead":
        print("Skipping: source history did not advance by fast-forward.")
        return
    commits = list(pages(comparison, token, "commits"))
    if len(commits) != summary["total_commits"]:
        raise ValueError("Incomplete pushed commit list")
    pushed_shas = {commit["sha"] for commit in commits}
    merged_prs = {}
    for commit in commits:
        for pr in pages(f"{api}/commits/{commit['sha']}/pulls", token):
            if (pr.get("merged_at") and pr["base"]["ref"] == source
                    and pr["base"]["repo"]["full_name"] == repository
                    and pr.get("merge_commit_sha") in pushed_shas):
                merged_prs[pr["number"]] = pr

    excluded = [re.compile(pattern) for pattern in
                os.environ["EXCLUDED_PATHS"].splitlines() if pattern.strip()]
    for number in merged_prs:
        files = list(pages(f"{api}/pulls/{number}/files", token))
        # The files endpoint has a 3,000-file ceiling. Never classify a partial
        # response as an excluded-only PR.
        if len(files) >= 3000:
            raise ValueError(f"PR #{number} reaches GitHub's file-list limit")
        paths = [item[key] for item in files
                 for key in ("filename", "previous_filename") if key in item]
        if not paths or all(any(pattern.search(path) for pattern in excluded) for path in paths):
            print(f"Skipping PR #{number}: only excluded paths changed.")
            continue
        command = f"/cherry-pick {target}"
        if os.environ.get("BACKPORT_DRY_RUN", "false") == "true":
            print(f"Would comment on {repository}#{number}: {command}")
            continue
        github(f"{api}/issues/{number}/comments", token, {"body": command})
        print(f"Requested cherry-pick of {repository}#{number} to {target}.")


if __name__ == "__main__":
    main()
