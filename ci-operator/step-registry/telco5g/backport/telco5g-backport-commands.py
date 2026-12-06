#!/usr/bin/env python3
"""Request one sequential backport per hourly Prow run within a seven-day window."""

from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import json
from http.client import HTTPException
import os
from pathlib import Path
import re
import socket
import time
import urllib.error
import urllib.request
from urllib.parse import quote, urlencode


def wait_for_retry(request, reason, attempt, delay):
    print(f"GitHub {request.get_method()} failed ({reason}); "
          f"retrying attempt {attempt + 1}/5 in {delay:g}s", flush=True)
    time.sleep(delay)


def github(path, token, body=None, recover=None):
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
    # Five attempts total. Reconcile comment creation before retrying a POST
    # whose response may have been lost. GitHub has no idempotency key here.
    attempt = 0
    while True:
        attempt += 1
        delay = 2 ** attempt
        if attempt > 1 and recover is not None:
            recovered = recover()
            if recovered is not None:
                return recovered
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
                except ValueError:
                    pass  # Readable, malformed responses remain non-retryable.
                except (OSError, HTTPException) as read_error:
                    error.close()
                    if attempt == 5:
                        raise
                    wait_for_retry(request, type(read_error).__name__, attempt, delay)
                    continue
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


def pages(path, token):
    separator = "&" if "?" in path else "?"
    page = 1
    while True:
        items = github(f"{path}{separator}per_page=100&page={page}", token)
        yield from items
        if len(items) < 100:
            return
        page += 1


def timestamp(value):
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("Timestamps must include a timezone")
    return parsed


def merge_order(pr):
    return timestamp(pr["merged_at"]), pr["number"]


def merged_prs(repository, source, token, cutoff, now):
    query = urlencode({"state": "closed", "base": source,
                       "sort": "updated", "direction": "desc"})
    result = []
    for pr in pages(f"/repos/{repository}/pulls?{query}", token):
        # GitHub cannot sort by merged_at. An older update cannot hide a
        # newer merge, but recent comments can bring old merges to the front.
        if timestamp(pr["updated_at"]) < cutoff:
            break
        if (pr.get("merged_at") and cutoff <= timestamp(pr["merged_at"]) <= now
                and pr["base"]["ref"] == source
                and pr["base"]["repo"]["full_name"] == repository):
            result.append(pr)
    return sorted(result, key=merge_order)


def is_cherry_pick(comment, target):
    return f"/cherry-pick {target}" in (comment.get("body") or "").splitlines()


def is_request(comment, target):
    return comment["user"]["login"] == "openshift-ci-robot" and is_cherry_pick(comment, target)


def latest_attempt(repository, number, target, token, request):
    attempts = [request] + [comment for comment in pages(f"/repos/{repository}/issues/{number}/comments", token)
                            if is_cherry_pick(comment, target)]
    return max(attempts, key=lambda comment: (timestamp(comment["created_at"]), comment["id"]))


def latest_request(repository, target, token, candidates, cutoff):
    numbers = {pr["number"] for pr in candidates}
    query = urlencode({"sort": "created", "direction": "desc", "since": cutoff.isoformat()})
    for comment in pages(f"/repos/{repository}/issues/comments?{query}", token):
        # 'since' filters updated_at, not created_at. Stop at the creation
        # boundary even if an old edited comment was returned by the API.
        if timestamp(comment["created_at"]) < cutoff:
            break
        number = int(comment["issue_url"].rsplit("/", 1)[1])
        if number in numbers and is_request(comment, target):
            return number, comment
    return None


def manual_backport_state(repository, number, target, token, comments):
    # A new authorized comment replaces an earlier reference. The command must
    # be the whole comment, so examples, quotes and our own notice are ignored.
    for comment in sorted(comments, key=lambda item: (timestamp(item["created_at"]), item["id"]), reverse=True):
        match = re.fullmatch(r"/backport-pr #([1-9][0-9]*)", (comment.get("body") or "").strip())
        if not match:
            continue
        author = comment["user"]["login"]
        permission = github(f"/repos/{repository}/collaborators/{quote(author, safe='')}/permission", token)
        # GitHub maps maintain/custom roles to their legacy base permission.
        if permission.get("permission") not in ("write", "admin"):
            print(f"Ignoring manual backport reference from {author}: repository write access required.")
            continue
        manual_number = int(match[1])
        pr = github(f"/repos/{repository}/pulls/{manual_number}", token)
        if (manual_number == number or pr["base"]["ref"] != target
                or pr["base"]["repo"]["full_name"] != repository):
            raise ValueError(f"Manual PR #{manual_number} must be a different PR in {repository} targeting {target}")
        print(f"Monitoring manual backport https://github.com/{repository}/pull/{manual_number}")
        if pr["merged"]:
            return "merged"
        if pr["state"] == "closed":
            raise ValueError(f"Manual backport #{manual_number} is closed without merge; reopen it to continue")
        return "waiting"
    return None


def backport_state(repository, number, target, token, request):
    comments = list(pages(f"/repos/{repository}/issues/{number}/comments", token))
    requests = [request] + [comment for comment in comments if is_cherry_pick(comment, target)]
    request_urls = {comment["html_url"] for comment in requests}
    first_request = min(timestamp(comment["created_at"]) for comment in requests)
    comments = [comment for comment in comments if timestamp(comment["created_at"]) >= first_request]
    linked = {}
    failed = False
    conflict = False
    responded = False
    issue_reported = False
    for comment in comments:
        if comment["user"]["login"] != "openshift-cherrypick-robot":
            continue
        body = comment.get("body") or ""
        # Replies to any attempt count, including a delayed reply to an older
        # request after a timeout retry. Other branches never acknowledge it.
        responding = any(f"({url})" in body for url in request_urls)
        responded = responded or responding
        response = body.split("<details>", 1)[0]
        created = re.search(r"new pull request created: #(\d+)\b", response)
        existing = re.search(
            rf"already been cherry picked in https://github\.com/{re.escape(repository)}/pull/(\d+)\b",
            response,
        )
        for match in (created, existing):
            if match:
                linked[int(match[1])] = linked.get(int(match[1]), False) or responding
        apply_failure = f'#{number} failed to apply on top of branch "{target}"' in response
        apply_conflict = apply_failure and bool(re.search(r"CONFLICT|Patch failed at|patch failed:", response))
        conflict = conflict or responding and apply_conflict
        # Optional issue-on-conflict replies identify an issue, not a backport.
        issue_reported = issue_reported or responding and "new issue created for failed cherrypick:" in response
        other_failure = any(message in response for message in (
            "cannot checkout", "cannot decide how to push",
            "failed to push cherry-picked changes", "new pull request could not be created",
            "org members may request cherry picks", "cannot cherry-pick",
            "Failed to get PR patch from GitHub",
            "needs to differ from target branch",
            "new issue could not be created for failed cherrypick",
        ))
        failed = failed or responding and (other_failure or apply_failure and not apply_conflict)
    states = []
    for backport_number in sorted(linked):
        pr = github(f"/repos/{repository}/pulls/{backport_number}", token)
        if (pr["base"]["ref"] != target or pr["base"]["repo"]["full_name"] != repository
                or pr["user"]["login"] != "openshift-cherrypick-robot"
                or not re.search(rf"^This is an automated cherry-pick of #{number}\b",
                                 pr.get("body") or "", re.MULTILINE)):
            if linked[backport_number]:
                raise ValueError(f"Unexpected backport #{backport_number} linked to PR #{number}")
            continue
        states.append("merged" if pr["merged"] else pr["state"])
    # A later successful retry must be able to resolve an earlier failure.
    if "merged" in states:
        return "merged"
    if "open" in states:
        return "waiting"
    if "closed" in states or failed or (issue_reported and not conflict):
        raise ValueError(f"Backport of PR #{number} to {target} failed or was closed without merging")
    if conflict:
        return manual_backport_state(repository, number, target, token, comments) or "needs-manual"
    return "waiting" if responded else "unanswered"


def eligible(repository, number, token, excluded):
    files = list(pages(f"/repos/{repository}/pulls/{number}/files", token))
    if len(files) >= 3000:
        raise ValueError(f"PR #{number} reaches GitHub's 3,000-file limit; review/backport it manually")
    paths = [item[key] for item in files
             for key in ("filename", "previous_filename") if key in item]
    return bool(paths) and not all(any(pattern.search(path) for pattern in excluded) for path in paths)


def ensure_comment(path, token, body, matches):
    def existing_comment():
        return next((comment for comment in pages(path, token) if matches(comment)), None)

    # Recheck before posting and before retrying an ambiguous POST failure.
    if existing_comment() is None:
        github(path, token, {"body": body}, recover=existing_comment)


def request_backport(repository, number, target, token):
    ensure_comment(f"/repos/{repository}/issues/{number}/comments", token,
                   f"/cherry-pick {target}", lambda comment: is_request(comment, target))
    print(f"Requested cherry-pick of {repository}#{number} to {target}.")


def retry_backport(config, number, token, request, now):
    repository, target = config.repository, config.target
    # A reply may arrive while this run is reading other API pages.
    if backport_state(repository, number, target, token, request) != "unanswered":
        print(f"WAIT: PR #{number} received a response; not repeating the command.")
        return
    request = latest_attempt(repository, number, target, token, request)
    if now - timestamp(request["created_at"]) < timedelta(hours=3):
        print(f"WAIT: PR #{number} has a newer cherry-pick request; waiting three hours from that comment.")
        return
    # Ignore the old request when deduplicating this deliberate retry. A newer
    # request also recovers a successful POST whose response was lost.
    ensure_comment(f"/repos/{repository}/issues/{number}/comments", token,
                   f"/cherry-pick {target}", lambda comment: is_cherry_pick(comment, target)
                   and comment["id"] > request["id"])
    print(f"Repeated cherry-pick request for {repository}#{number}: no reply for three hours.")


def manual_notice(repository, target):
    return (
        f"The automatic cherry-pick to `{target}` encountered conflicts.\n\n"
        f"Please create a manual backport PR in `{repository}` targeting `{target}`, "
        "then add a new comment on **this original PR** containing exactly:\n\n"
        "```text\n/backport-pr #456\n```\n\n"
        "Replace `456` with the manual PR number. The comment must be posted by someone "
        "with write, maintain or admin access to this repository.\n\n"
        "The hourly job will monitor that PR and resume only after it is merged. "
        "Do not close it without merging: that fails the job, which will keep checking it "
        "while the original PR remains within the seven-day scan window."
    )


def request_manual_backport(repository, number, target, token):
    body = manual_notice(repository, target)
    ensure_comment(f"/repos/{repository}/issues/{number}/comments", token, body,
                   lambda comment: comment["user"]["login"] == "openshift-ci-robot"
                   and comment.get("body") == body)


@dataclass
class ScanConfig:
    repository: str
    source: str
    target: str
    excluded: list
    dry_run: bool = False


def scan(config, token, cutoff, now):
    repository, source, target = config.repository, config.source, config.target
    candidates = merged_prs(repository, source, token, cutoff, now)
    if not candidates:
        print("OK: no merged PRs in the scan window.")
        return
    previous = latest_request(repository, target, token, candidates, cutoff)
    if previous:
        number, request = previous
        state = backport_state(repository, number, target, token, request)
        if state == "unanswered":
            request = latest_attempt(repository, number, target, token, request)
            if now - timestamp(request["created_at"]) >= timedelta(hours=3):
                if config.dry_run:
                    print(f"Would repeat /cherry-pick {target} on {repository}#{number}: no reply for three hours.")
                else:
                    retry_backport(config, number, token, request, now)
            else:
                print(f"WAIT: PR #{number} has no reply; three hours have not elapsed since the last request.")
            return
        if state == "needs-manual":
            if config.dry_run:
                print(f"Would request a manual backport on {repository}#{number}:\n{manual_notice(repository, target)}")
            else:
                request_manual_backport(repository, number, target, token)
            print(f"WAIT: PR #{number} needs a manual backport reference: /backport-pr #NUMBER")
            return
        if state == "waiting":
            print(f"WAIT: PR #{number} is awaiting the cherrypicker or its backport merge.")
            return
        position = next(merge_order(pr) for pr in candidates if pr["number"] == number)
        candidates = [pr for pr in candidates if merge_order(pr) > position]
    for pr in candidates:
        number = pr["number"]
        if not eligible(repository, number, token, config.excluded):
            print(f"Skipping PR #{number}: only excluded paths changed.")
            continue
        if config.dry_run:
            print(f"Would comment on {repository}#{number}: /cherry-pick {target}")
        else:
            request_backport(repository, number, target, token)
        return  # At most one new request per repository and execution.
    print("OK: no remaining eligible PRs in the scan window.")


def main():
    spec = json.loads(os.environ["JOB_SPEC"])
    repository = os.environ["BACKPORT_REPOSITORY"]
    source = os.environ["SOURCE_BRANCH"]
    target = os.environ["TARGET_BRANCH"]
    refs = spec.get("extra_refs") or []
    if spec.get("type") != "periodic" or not any(
            ref.get("base_ref") == source and f"{ref.get('org')}/{ref.get('repo')}" == repository
            for ref in refs):
        print("Skipping: not a periodic for the configured repository/source branch.")
        return
    if source == target:
        raise ValueError("Source and target branches must differ")
    now = datetime.now(timezone.utc)
    cutoff = max(now - timedelta(days=7), timestamp(os.environ["BACKPORT_START_TIME"]))
    token = Path(os.environ["GITHUB_TOKEN_PATH"]).read_text(encoding="utf-8").strip()
    excluded = [re.compile(pattern) for pattern in
                os.environ["EXCLUDED_PATHS"].splitlines() if pattern.strip()]
    print(f"Scanning {repository}: {cutoff.isoformat()} through {now.isoformat()}")
    config = ScanConfig(repository, source, target, excluded,
                        os.environ.get("BACKPORT_DRY_RUN", "false") == "true")
    scan(config, token, cutoff, now)


if __name__ == "__main__":
    main()
