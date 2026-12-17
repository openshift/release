#!/usr/bin/env python3
"""Offline hourly state-machine and retry tests: python3 -B hack/test_telco5g_backport.py."""

import contextlib
from datetime import datetime, timezone
from email.message import Message
from http.client import IncompleteRead
import importlib.util
import io
import json
from pathlib import Path
import socket
import sys
import unittest
from unittest.mock import call, patch
from urllib.error import HTTPError, URLError


# Do not leave __pycache__ files inside the step registry.
sys.dont_write_bytecode = True
SCRIPT = Path(__file__).resolve().parents[1] / (
    "ci-operator/step-registry/telco5g/backport/telco5g-backport-commands.py"
)
SPEC = importlib.util.spec_from_file_location("backport", SCRIPT)
backport = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(backport)


def http_error(code, body=b"", **headers):
    message = Message()
    for name, value in headers.items():
        message[name] = value
    return HTTPError("https://api.github.com/test", code, "failure", message, io.BytesIO(body))


class RetryTests(unittest.TestCase):
    def setUp(self):
        contexts = contextlib.ExitStack()
        self.addCleanup(contexts.close)
        self.urlopen = contexts.enter_context(patch.object(backport.urllib.request, "urlopen"))
        self.sleep = contexts.enter_context(patch.object(backport.time, "sleep"))
        contexts.enter_context(patch.object(backport.time, "time", return_value=1000))
        self.output = contexts.enter_context(contextlib.redirect_stdout(io.StringIO()))

    def request(self, body=None):
        return backport.github("/test", "secret-token", body)

    def test_success_without_retry(self):
        self.urlopen.side_effect = [io.BytesIO(b'{"ok": true}')]
        self.assertEqual(self.request(), {"ok": True})
        self.sleep.assert_not_called()
        self.assertEqual(self.urlopen.call_count, 1)

    def test_transient_failures_recover_on_fifth_attempt(self):
        for method in (None, {"body": "/cherry-pick release-4.23"}):
            with self.subTest(body=method):
                self.urlopen.reset_mock()
                self.sleep.reset_mock()
                self.urlopen.side_effect = [http_error(503) for _ in range(4)] + [io.BytesIO(b'{}')]
                self.assertEqual(self.request(method), {})
                self.assertEqual(self.urlopen.call_count, 5)
                self.assertEqual(self.sleep.call_args_list, [call(2), call(4), call(8), call(16)])
                for args in self.urlopen.call_args_list:
                    request = args.args[0]
                    self.assertEqual(request.get_method(), "GET" if method is None else "POST")
                    if method is not None:
                        self.assertEqual(json.loads(request.data), method)
                self.assertNotIn("secret-token", self.output.getvalue())

    def test_fifth_failure_raises_without_sixth_attempt(self):
        errors = [http_error(502) for _ in range(5)]
        self.urlopen.side_effect = errors
        with self.assertRaises(HTTPError) as raised:
            self.request()
        self.assertIs(raised.exception, errors[-1])
        self.assertEqual(self.urlopen.call_count, 5)
        self.assertEqual(self.sleep.call_count, 4)

    def test_permanent_errors_fail_immediately(self):
        for code in (400, 401, 403, 404, 422):
            with self.subTest(code=code):
                self.urlopen.reset_mock()
                self.urlopen.side_effect = http_error(code)
                with self.assertRaises(HTTPError):
                    self.request()
                self.assertEqual(self.urlopen.call_count, 1)
                self.sleep.assert_not_called()

    def test_network_failure_exhausts_five_attempts(self):
        self.urlopen.side_effect = TimeoutError("unavailable")
        with self.assertRaises(TimeoutError):
            self.request()
        self.assertEqual(self.urlopen.call_count, 5)
        self.assertEqual(self.sleep.call_args_list, [call(2), call(4), call(8), call(16)])

    def test_network_and_server_failures_retry(self):
        for error in (URLError("offline"), TimeoutError(), ConnectionResetError(),
                      IncompleteRead(b"partial"), http_error(408), http_error(500), http_error(504)):
            with self.subTest(error=type(error).__name__):
                self.sleep.reset_mock()
                self.urlopen.side_effect = [error, io.BytesIO(b'{}')]
                self.assertEqual(self.request(), {})
                self.sleep.assert_called_once_with(2)

    def test_rate_limit_headers_and_fallback(self):
        cases = [
            (http_error(429), 60),
            (http_error(403, **{"Retry-After": "120"}), 120),
            (http_error(429, **{"Retry-After": "invalid"}), 60),
            (http_error(403, **{"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1200"}), 201),
            (http_error(503, **{"Retry-After": "30"}), 30),
        ]
        for error, delay in cases:
            with self.subTest(code=error.code, delay=delay):
                self.sleep.reset_mock()
                self.urlopen.side_effect = [error, io.BytesIO(b'{}')]
                self.assertEqual(self.request(), {})
                self.sleep.assert_called_once_with(delay)

    def test_rate_limit_backoff_increases(self):
        self.urlopen.side_effect = [http_error(429) for _ in range(4)] + [io.BytesIO(b'{}')]
        self.assertEqual(self.request(), {})
        self.assertEqual(self.sleep.call_args_list, [call(60), call(120), call(240), call(480)])

    def test_response_read_socket_timeout_retries(self):
        class TimeoutResponse(io.BytesIO):
            def read(self, *args):
                raise socket.timeout("simulated response read timeout")

        failed = TimeoutResponse()
        self.urlopen.side_effect = [failed, io.BytesIO(b'{}')]
        self.assertEqual(self.request(), {})
        self.assertTrue(failed.closed)
        self.assertEqual(self.urlopen.call_count, 2)
        self.sleep.assert_called_once_with(2)

    def test_secondary_limit_without_retry_headers_recovers(self):
        body = b'{"message":"You have exceeded a secondary rate limit. Please wait."}'
        error = http_error(403, body, **{"X-RateLimit-Remaining": "4999"})
        self.urlopen.side_effect = [error, io.BytesIO(b'{}')]
        self.assertEqual(self.request(), {})
        self.assertTrue(error.closed)
        self.sleep.assert_called_once_with(60)
        self.assertNotIn("Please wait", self.output.getvalue())

    def test_secondary_limit_body_exhausts_five_attempts(self):
        body = b'{"message":"You have exceeded a secondary rate limit."}'
        errors = [http_error(403, body) for _ in range(5)]
        self.urlopen.side_effect = errors
        with self.assertRaises(HTTPError) as raised:
            self.request()
        self.assertIs(raised.exception, errors[-1])
        self.assertEqual(self.urlopen.call_count, 5)
        self.assertEqual(self.sleep.call_args_list, [call(60), call(120), call(240), call(480)])

    def test_other_403_bodies_fail_without_retry(self):
        for body in (b'{"message":"Resource not accessible by integration"}',
                     b'<html>Forbidden</html>', b'null', b'[]'):
            with self.subTest(body=body):
                self.urlopen.reset_mock()
                error = http_error(403, body, **{"X-RateLimit-Remaining": "4999"})
                self.urlopen.side_effect = error
                with self.assertRaises(HTTPError) as raised:
                    self.request()
                self.assertIs(raised.exception, error)
                self.assertTrue(error.closed)
                self.assertEqual(self.urlopen.call_count, 1)
                self.sleep.assert_not_called()


    def test_403_read_timeout_retries(self):
        for count in (1, 5):
            with self.subTest(failures=count):
                self.sleep.reset_mock()
                self.urlopen.reset_mock()
                errors = [http_error(403) for _ in range(count)]
                for error in errors:
                    error.read = lambda *_args: self.raise_timeout()
                self.urlopen.side_effect = errors + [io.BytesIO(b'{}')]
                if count == 5:
                    with self.assertRaises(socket.timeout):
                        self.request()
                    self.assertEqual(self.urlopen.call_count, 5)
                else:
                    self.assertEqual(self.request(), {})
                    self.sleep.assert_called_once_with(2)
                self.assertTrue(all(error.closed for error in errors))

    @staticmethod
    def raise_timeout():
        raise socket.timeout("simulated error-response read timeout")

    def test_lost_post_response_reconciles_before_retry(self):
        self.urlopen.side_effect = TimeoutError()
        with patch.object(backport, "pages", return_value=iter([
                {"user": {"login": "openshift-ci-robot"}, "body": "/cherry-pick release-4.23"}
        ])) as comments:
            result = backport.github("/test", "secret-token", {"body": "command"},
                                     recover=lambda: next(comments()))
        self.assertEqual(result["body"], "/cherry-pick release-4.23")
        self.assertEqual(self.urlopen.call_count, 1)
        self.sleep.assert_called_once_with(2)


REPOSITORY = "example/operator"
SOURCE = "release-5.0"
TARGET = "release-4.23"
CUTOFF = backport.timestamp("2026-12-04T00:00:00Z")
NOW = backport.timestamp("2026-12-11T00:00:00Z")


def source_pr(number, merged="2026-12-05T12:00:00Z", updated="2026-12-10T12:00:00Z"):
    return {"number": number, "merged_at": merged, "updated_at": updated,
            "base": {"ref": SOURCE, "repo": {"full_name": REPOSITORY}}}


def request_comment(number=1, created="2026-12-06T12:00:00Z", author="openshift-ci-robot",
                    body="/cherry-pick release-4.23", comment_id=100):
    return {"id": comment_id, "user": {"login": author}, "body": body, "created_at": created,
            "issue_url": f"https://api.github.com/repos/{REPOSITORY}/issues/{number}",
            "html_url": f"https://github.com/{REPOSITORY}/pull/{number}#issuecomment-{comment_id}"}


def robot_reply(response, request=None):
    request = request or request_comment()
    return request_comment(author="openshift-cherrypick-robot", created="2026-12-07T12:00:00Z",
                           body=response + f"\n<details>\nIn response to [this]({request['html_url']}):"
                           + "\n>/cherry-pick release-4.23\n</details>")


def target_pr(merged=False, state="open", target=TARGET, original=1):
    return {"merged": merged, "state": state, "user": {"login": "openshift-cherrypick-robot"},
            "base": {"ref": target, "repo": {"full_name": REPOSITORY}},
            "body": f"This is an automated cherry-pick of #{original}\n\n/assign user"}


class DiscoveryTests(unittest.TestCase):
    def test_pagination_preserves_query_parameters(self):
        with patch.object(backport, "github", side_effect=[list(range(100)), [100]]) as api:
            self.assertEqual(list(backport.pages("/pulls?base=release-5.0", "token")), list(range(101)))
        self.assertEqual(api.call_args_list, [
            call("/pulls?base=release-5.0&per_page=100&page=1", "token"),
            call("/pulls?base=release-5.0&per_page=100&page=2", "token")])

    def test_source_merge_order_boundaries_and_old_edited_prs(self):
        old = source_pr(90, merged="2026-12-03T12:00:00Z")
        first = source_pr(9, merged="2026-12-04T00:00:00Z")
        second = source_pr(4, merged="2026-12-05T12:00:00Z")
        same_second = source_pr(7, merged="2026-12-05T12:00:00Z")
        unmerged = source_pr(91, merged=None)
        future = source_pr(92, merged="2026-12-12T00:00:00Z")
        wrong_branch = source_pr(93)
        wrong_branch["base"]["ref"] = "other"
        wrong_repo = source_pr(94)
        wrong_repo["base"]["repo"]["full_name"] = "other/repo"
        stop = source_pr(95, merged=None, updated="2026-12-03T00:00:00Z")
        with patch.object(backport, "pages", return_value=iter([
                old, same_second, second, first, unmerged, future, wrong_branch, wrong_repo, stop])):
            result = backport.merged_prs(REPOSITORY, SOURCE, "token", CUTOFF, NOW)
        self.assertEqual([pr["number"] for pr in result], [9, 4, 7])

    def test_latest_request_ignores_humans_quotes_other_branches_and_old_merges(self):
        comments = [request_comment(author="human"), request_comment(body=">/cherry-pick release-4.23"),
                    request_comment(body="/cherry-pick release-4.22"), request_comment(number=99),
                    request_comment(body="Text /cherry-pick release-4.23"), request_comment(),
                    request_comment(number=2, created="2026-12-05T12:00:00Z")]
        with patch.object(backport, "pages", return_value=iter(comments)):
            result = backport.latest_request(REPOSITORY, TARGET, "token", [source_pr(1), source_pr(2)], CUTOFF)
        self.assertEqual(result, (1, comments[5]))

    def test_old_edited_comment_does_not_become_reference(self):
        with patch.object(backport, "pages", return_value=iter([
                request_comment(created="2026-12-03T00:00:00Z")])):
            self.assertIsNone(backport.latest_request(REPOSITORY, TARGET, "token", [source_pr(1)], CUTOFF))

    def test_latest_attempt_accepts_any_author_but_only_exact_target_commands(self):
        human = request_comment(author="human", created="2026-12-10T22:00:00Z", comment_id=200)
        comments = [request_comment(), human,
                    request_comment(created="2026-12-10T23:00:00Z", body=">/cherry-pick release-4.23"),
                    request_comment(created="2026-12-10T23:00:00Z", body="/cherry-pick release-4.22"),
                    request_comment(created="2026-12-10T23:00:00Z", body="Please /cherry-pick release-4.23")]
        with patch.object(backport, "pages", return_value=iter(comments)):
            self.assertEqual(backport.latest_attempt(REPOSITORY, 1, TARGET, "token", request_comment()), human)

    def test_all_repository_filters_and_rename_paths(self):
        configs = list(SCRIPT.parents[3].glob("config/*/*/*release-5.0__periodics.yaml"))
        configs = [path for path in configs if "ref: telco5g-backport" in path.read_text(encoding="utf-8")]
        self.assertEqual(len(configs), 5)
        for config in configs:
            content = config.read_text(encoding="utf-8")
            patterns = content.split("EXCLUDED_PATHS: |-\n", 1)[1].split("    test:", 1)[0]
            excluded = [backport.re.compile(line.strip()) for line in patterns.splitlines() if line.strip()]
            with self.subTest(config=config.name):
                for paths, expected in [
                        ([{"filename": "vendor/module/file.go"}], False),
                        ([{"filename": ".tekton/push.yaml"}, {"filename": "renovate.json"}], False),
                        ([{"filename": "vendor/a", "previous_filename": "src/a"}], True),
                        ([{"filename": "src/a", "previous_filename": "vendor/a"}], True),
                        ([{"filename": ".github/workflows/check.yaml"}], True),
                        ([{"filename": "vendor/a"}, {"filename": "main.go"}], True)]:
                    with patch.object(backport, "pages", return_value=iter(paths)):
                        self.assertEqual(backport.eligible(REPOSITORY, 1, "token", excluded), expected)
                special = (["Cargo.toml", "hack/assets/go.sum", "telco5g-konflux"] if "recert" in config.name
                           else ["go.mod", "build/noderesourcetopology-plugin/konflux.Dockerfile"]
                           if "scheduler-plugins" in config.name else ["go.sum", "bundle/a", "telco5g-konflux"])
                with patch.object(backport, "pages", return_value=iter([{"filename": path} for path in special])):
                    self.assertFalse(backport.eligible(REPOSITORY, 1, "token", excluded))

    def test_file_limit_fails_instead_of_excluding_partial_result(self):
        with patch.object(backport, "pages", return_value=iter([{"filename": "vendor/a"}] * 3000)):
            with self.assertRaisesRegex(ValueError, "3,000-file limit"):
                backport.eligible(REPOSITORY, 1, "token", [backport.re.compile("^vendor/")])


class BackportStateFixture(unittest.TestCase):
    def state(self, comments, pulls=()):
        with patch.object(backport, "pages", return_value=iter(comments)), \
                patch.object(backport, "github", side_effect=pulls):
            return backport.backport_state(REPOSITORY, 1, TARGET, "token", request_comment())


class BackportStateTests(BackportStateFixture):
    def test_waits_for_reply_or_open_backport(self):
        self.assertEqual(self.state([]), "unanswered")
        self.assertEqual(self.state([robot_reply("new pull request created: #2")], [target_pr()]), "waiting")

    def test_acknowledgment_prevents_timeout_retry(self):
        self.assertEqual(self.state([robot_reply("The request is being processed.")]), "waiting")

    def test_replies_to_manual_requests_are_recognized(self):
        manual = request_comment(author="human", comment_id=200)
        for response, expected in (("The request is being processed.", "waiting"),
                                   ('#1 failed to apply on top of branch "release-4.23": CONFLICT', "needs-manual")):
            with self.subTest(response=response):
                self.assertEqual(self.state([manual, robot_reply(response, manual)]), expected)

    def test_manual_request_backport_is_monitored_until_merged(self):
        manual = request_comment(author="human", comment_id=200)
        comments = [manual, robot_reply("new pull request created: #2", manual)]
        for merged, expected in ((False, "waiting"), (True, "merged")):
            with self.subTest(merged=merged):
                self.assertEqual(self.state(comments, [target_pr(merged=merged)]), expected)

    def test_delayed_reply_to_earlier_attempt_is_not_lost(self):
        original = request_comment(created="2026-12-05T00:00:00Z", comment_id=90)
        latest = request_comment()
        for response, expected in (("The request is being processed.", "waiting"),
                                   ('#1 failed to apply on top of branch "release-4.23": CONFLICT', "needs-manual")):
            with self.subTest(response=response), \
                    patch.object(backport, "pages", return_value=iter([original, latest, robot_reply(response, original)])):
                self.assertEqual(backport.backport_state(REPOSITORY, 1, TARGET, "token", latest), expected)

    def test_late_creation_reply_to_earlier_attempt_tracks_existing_pr(self):
        original = request_comment(created="2026-12-05T00:00:00Z", comment_id=90)
        comments = [original, robot_reply("new pull request created: #2", original)]
        self.assertEqual(self.state(comments, [target_pr()]), "waiting")
        self.assertEqual(self.state(comments, [target_pr(merged=True, state="closed")]), "merged")

    def test_merged_backport_allows_progress(self):
        self.assertEqual(self.state([robot_reply("new pull request created: #2")],
                                    [target_pr(merged=True, state="closed")]), "merged")

    def test_existing_backport_reply(self):
        reply = robot_reply(f"Looks like #1 has already been cherry picked in https://github.com/{REPOSITORY}/pull/2")
        self.assertEqual(self.state([reply], [target_pr(merged=True, state="closed")]), "merged")

    def test_closed_without_merge_fails(self):
        with self.assertRaisesRegex(ValueError, "closed without merging"):
            self.state([robot_reply("new pull request created: #2")], [target_pr(state="closed")])

    def test_unrelated_or_old_failure_does_not_block(self):
        other = robot_reply('failed to apply on top of branch "release-4.22"',
                            request_comment(comment_id=99))
        old = robot_reply('#1 failed to apply on top of branch "release-4.23": CONFLICT')
        old["created_at"] = "2026-12-05T00:00:00Z"
        human = robot_reply("new pull request created: #2")
        human["user"]["login"] = "human"
        self.assertEqual(self.state([other, old, human]), "unanswered")

    def test_success_or_open_retry_supersedes_old_failure(self):
        comments = [robot_reply('#1 failed to apply on top of branch "release-4.23": CONFLICT'),
                    robot_reply("new pull request created: #2")]
        self.assertEqual(self.state(comments, [target_pr(merged=True, state="closed")]), "merged")
        self.assertEqual(self.state(comments, [target_pr()]), "waiting")

    def test_later_manual_retry_can_resolve_failure(self):
        retry = robot_reply("new pull request created: #2", request_comment(comment_id=200, author="human"))
        comments = [robot_reply('#1 failed to apply on top of branch "release-4.23": CONFLICT'), retry]
        self.assertEqual(self.state(comments, [target_pr(merged=True, state="closed")]), "merged")
        self.assertEqual(self.state(comments, [target_pr(merged=True, state="closed", target="release-4.22")]),
                         "needs-manual")

    def test_conflict_without_reference_needs_manual_backport(self):
        self.assertEqual(self.state([robot_reply('#1 failed to apply on top of branch "release-4.23": CONFLICT')]),
                         "needs-manual")

    def test_manual_reference_waits_rechecks_closed_and_advances_only_after_merge(self):
        comments = [robot_reply('#1 failed to apply on top of branch "release-4.23": CONFLICT'),
                    request_comment(author="maintainer", body="/backport-pr #456")]
        for state, merged in (("open", False), ("closed", False), ("open", False), ("closed", True)):
            pr = target_pr(merged=merged, state=state)
            pr["user"]["login"] = "human"
            pr["body"] = "Manual conflict resolution"
            with self.subTest(state=state, merged=merged):
                if state == "closed" and not merged:
                    with self.assertRaisesRegex(ValueError, "closed without merge"):
                        self.state(comments, [{"permission": "write"}, pr])
                else:
                    self.assertEqual(self.state(comments, [{"permission": "write"}, pr]),
                                     "merged" if merged else "waiting")

    def test_automatic_closed_backport_still_fails_despite_manual_reference(self):
        comments = [robot_reply("new pull request created: #2"),
                    request_comment(author="maintainer", body="/backport-pr #456")]
        with self.assertRaisesRegex(ValueError, "closed without merging"):
            self.state(comments, [target_pr(state="closed")])

    def test_backport_identity_is_validated(self):
        for pr in (target_pr(target="other"), target_pr(original=10)):
            with self.subTest(pr=pr), self.assertRaisesRegex(ValueError, "Unexpected backport"):
                self.state([robot_reply("new pull request created: #2")], [pr])


class BackportFailureTests(BackportStateFixture):
    def test_failure_responses_fail(self):
        for message in ('#1 failed to apply on top of branch "release-4.23": disk full',
                        'cannot checkout `release-4.23`', 'new pull request could not be created',
                        'only org members may request cherry picks', 'failed to push cherry-picked changes',
                        'cannot decide how to push into example/operator: unavailable',
                        'cannot cherry-pick an unmerged PR',
                        'I cannot cherry-pick the present PR on top of its base branch (`release-4.23`).',
                        'base branch (release-4.23) needs to differ from target branch (release-4.23)',
                        'Failed to get PR patch from GitHub. This PR will need to be manually cherrypicked.'
                        '\n<details><summary>Error message</summary>unavailable</details>',
                        'new issue could not be created for failed cherrypick: unavailable'):
            with self.subTest(message=message), self.assertRaises(ValueError):
                self.state([robot_reply(message)])

    def test_patch_failure_only_counts_from_robot_for_matching_request(self):
        message = 'Failed to get PR patch from GitHub. This PR will need to be manually cherrypicked.'
        other = request_comment(comment_id=200, body='/cherry-pick release-4.22')
        human = robot_reply(message)
        human['user']['login'] = 'human'
        self.assertEqual(self.state([other, robot_reply(message, other), human]), 'unanswered')

    def test_valid_backport_supersedes_patch_failure(self):
        comments = [robot_reply('Failed to get PR patch from GitHub.'),
                    robot_reply('new pull request created: #2')]
        self.assertEqual(self.state(comments, [target_pr()]), 'waiting')
        self.assertEqual(self.state(comments, [target_pr(merged=True, state='closed')]), 'merged')

    def test_issue_notice_without_conflict_details_fails_instead_of_waiting(self):
        with self.assertRaisesRegex(ValueError, 'failed or was closed'):
            self.state([robot_reply('new issue created for failed cherrypick: #2')])

    def test_issue_notice_preserves_confirmed_conflict_recovery(self):
        comments = [robot_reply('new issue created for failed cherrypick: #2'),
                    robot_reply('#1 failed to apply on top of branch "release-4.23": CONFLICT')]
        self.assertEqual(self.state(comments), 'needs-manual')
        self.assertEqual(self.state(list(reversed(comments))), 'needs-manual')


class ManualReferenceTests(unittest.TestCase):
    def state(self, comments, responses):
        with patch.object(backport, "github", side_effect=responses) as api:
            result = backport.manual_backport_state(REPOSITORY, 1, TARGET, "token", comments)
        return result, api

    def test_only_exact_comment_is_accepted(self):
        comments = [request_comment(body=body) for body in (
            "> /backport-pr #456", "Example: /backport-pr #456", "```\n/backport-pr #456\n```",
            "/backport-pr #0", "/backport-pr #456\n/backport-pr #789", "/backport-pr https://example.com/456",
            backport.manual_notice(REPOSITORY, TARGET))]
        result, api = self.state(comments, [])
        self.assertIsNone(result)
        api.assert_not_called()

    def test_unauthorized_reference_is_ignored(self):
        for permission in ("read", "none"):
            with self.subTest(permission=permission):
                result, api = self.state([request_comment(author="reader", body="/backport-pr #456")],
                                         [{"permission": permission}])
                self.assertIsNone(result)
                api.assert_called_once_with(f"/repos/{REPOSITORY}/collaborators/reader/permission", "token")

    def test_latest_authorized_reference_wins(self):
        comments = [request_comment(author="maintainer", body="/backport-pr #2", comment_id=101),
                    request_comment(author="maintainer", body="/backport-pr #456", comment_id=102),
                    request_comment(author="reader", body="/backport-pr #999", comment_id=103)]
        result, api = self.state(comments, [{"permission": "read"}, {"permission": "admin"}, target_pr()])
        self.assertEqual(result, "waiting")
        self.assertEqual(api.call_args_list[-1], call(f"/repos/{REPOSITORY}/pulls/456", "token"))

    def test_wrong_target_repository_or_self_reference_fails(self):
        wrong_repo = target_pr()
        wrong_repo["base"]["repo"]["full_name"] = "other/repo"
        for number, pr in ((456, target_pr(target=SOURCE)), (456, wrong_repo), (1, target_pr())):
            with self.subTest(number=number, pr=pr), self.assertRaisesRegex(ValueError, "must be a different PR"):
                self.state([request_comment(author="maintainer", body=f"/backport-pr #{number}")],
                           [{"permission": "write"}, pr])

    def test_permission_lookup_error_does_not_bypass_authorization(self):
        error = http_error(403)
        self.addCleanup(error.close)
        with self.assertRaises(HTTPError):
            self.state([request_comment(author="maintainer", body="/backport-pr #456")], [error])

    def test_notice_is_posted_once_and_contains_the_format(self):
        comments = []
        with patch.object(backport, "pages", side_effect=lambda *_args: iter(comments)), \
                patch.object(backport, "github") as api:
            backport.request_manual_backport(REPOSITORY, 1, TARGET, "token")
            body = api.call_args.args[2]["body"]
            self.assertIn("```text\n/backport-pr #456\n```", body)
            self.assertIn("this original PR", body)
            self.assertIn(TARGET, body)
            comments.append(request_comment(body=body))
            backport.request_manual_backport(REPOSITORY, 1, TARGET, "token")
        api.assert_called_once()


class ScanTests(unittest.TestCase):
    def setUp(self):
        contexts = contextlib.ExitStack()
        self.addCleanup(contexts.close)
        self.prs = contexts.enter_context(patch.object(backport, "merged_prs", return_value=[source_pr(1), source_pr(2)]))
        self.previous = contexts.enter_context(patch.object(backport, "latest_request", return_value=None))
        self.state = contexts.enter_context(patch.object(backport, "backport_state", return_value="merged"))
        self.eligible = contexts.enter_context(patch.object(backport, "eligible", return_value=True))
        self.post = contexts.enter_context(patch.object(backport, "request_backport"))
        self.actions = {
            "notice": contexts.enter_context(patch.object(backport, "request_manual_backport")),
            "retry": contexts.enter_context(patch.object(backport, "retry_backport")),
            "latest": contexts.enter_context(patch.object(backport, "latest_attempt", side_effect=lambda *args: args[-1])),
        }
        self.output = contexts.enter_context(contextlib.redirect_stdout(io.StringIO()))

    @staticmethod
    def run_scan(dry_run=False):
        backport.scan(backport.ScanConfig(REPOSITORY, SOURCE, TARGET, [], dry_run), "token", CUTOFF, NOW)

    def test_no_merges_no_comment_search(self):
        self.prs.return_value = []
        self.run_scan()
        self.previous.assert_not_called()
        self.post.assert_not_called()

    def test_no_reference_starts_oldest_and_posts_only_once(self):
        self.run_scan()
        self.post.assert_called_once_with(REPOSITORY, 1, TARGET, "token")
        self.eligible.assert_called_once()

    def test_excluded_prs_are_skipped(self):
        self.eligible.side_effect = [False, True]
        self.run_scan()
        self.post.assert_called_once_with(REPOSITORY, 2, TARGET, "token")

    def test_all_excluded_no_comment(self):
        self.eligible.return_value = False
        self.run_scan()
        self.assertEqual(self.eligible.call_count, 2)
        self.post.assert_not_called()

    def test_merged_reference_resumes_after_original_merge(self):
        self.previous.return_value = (1, request_comment())
        self.run_scan()
        self.eligible.assert_called_once_with(REPOSITORY, 2, "token", [])
        self.post.assert_called_once_with(REPOSITORY, 2, TARGET, "token")

    def test_waiting_reference_does_not_scan_or_post(self):
        self.previous.return_value = (1, request_comment())
        self.state.return_value = "waiting"
        self.run_scan()
        self.eligible.assert_not_called()
        self.post.assert_not_called()

    def test_unanswered_request_waits_until_three_hours(self):
        for created in ("2026-12-10T22:00:00Z", "2026-12-10T21:00:01Z"):
            with self.subTest(created=created):
                self.previous.return_value = (1, request_comment(created=created))
                self.state.return_value = "unanswered"
                self.run_scan()
        self.actions["retry"].assert_not_called()
        self.post.assert_not_called()
        self.eligible.assert_not_called()

    def test_unanswered_request_retries_at_three_hours_and_stops(self):
        request = request_comment(created="2026-12-10T21:00:00Z")
        self.previous.return_value = (1, request)
        self.state.return_value = "unanswered"
        self.run_scan()
        self.actions["retry"].assert_called_once_with(
            backport.ScanConfig(REPOSITORY, SOURCE, TARGET, []), 1, "token", request, NOW)
        self.post.assert_not_called()
        self.actions["notice"].assert_not_called()
        self.eligible.assert_not_called()

    def test_latest_retry_restarts_the_three_hour_timer(self):
        self.previous.return_value = (1, request_comment(created="2026-12-10T23:00:00Z", comment_id=200))
        self.state.return_value = "unanswered"
        self.run_scan()
        self.actions["retry"].assert_not_called()

    def test_manual_request_restarts_timer_including_dry_run(self):
        self.previous.return_value = (1, request_comment())
        self.state.return_value = "unanswered"
        self.actions["latest"].side_effect = None
        self.actions["latest"].return_value = request_comment(author="human", created="2026-12-10T23:00:00Z")
        self.run_scan()
        self.run_scan(dry_run=True)
        self.actions["retry"].assert_not_called()
        self.post.assert_not_called()
        self.assertNotIn("Would repeat", self.output.getvalue())

    def test_unanswered_retry_dry_run_does_not_post(self):
        self.previous.return_value = (1, request_comment())
        self.state.return_value = "unanswered"
        self.run_scan(dry_run=True)
        self.actions["retry"].assert_not_called()
        self.post.assert_not_called()
        self.assertIn("Would repeat /cherry-pick", self.output.getvalue())

    def test_conflict_posts_notice_and_does_not_advance(self):
        self.previous.return_value = (1, request_comment())
        self.state.return_value = "needs-manual"
        self.run_scan()
        self.actions["notice"].assert_called_once_with(REPOSITORY, 1, TARGET, "token")
        self.eligible.assert_not_called()
        self.post.assert_not_called()

    def test_conflict_dry_run_does_not_post_notice(self):
        self.previous.return_value = (1, request_comment())
        self.state.return_value = "needs-manual"
        self.run_scan(dry_run=True)
        self.actions["notice"].assert_not_called()
        self.post.assert_not_called()
        self.assertIn("/backport-pr #456", self.output.getvalue())

    def test_failed_reference_stops_job(self):
        self.previous.return_value = (1, request_comment())
        self.state.side_effect = ValueError("failed")
        with self.assertRaises(ValueError):
            self.run_scan()
        self.eligible.assert_not_called()
        self.post.assert_not_called()

    def test_reference_is_last_pr(self):
        self.previous.return_value = (2, request_comment(2))
        self.run_scan()
        self.eligible.assert_not_called()
        self.post.assert_not_called()

    def test_dry_run_stops_at_first_eligible(self):
        self.run_scan(dry_run=True)
        self.post.assert_not_called()
        self.eligible.assert_called_once()
        self.assertIn("Would comment", self.output.getvalue())

    def test_api_failure_is_not_treated_as_empty_results(self):
        error = http_error(403)
        self.addCleanup(error.close)
        self.previous.side_effect = error
        with self.assertRaises(HTTPError):
            self.run_scan()
        self.post.assert_not_called()


class CommandRetryTests(unittest.TestCase):
    def setUp(self):
        contexts = contextlib.ExitStack()
        self.addCleanup(contexts.close)
        self.state = contexts.enter_context(patch.object(backport, "backport_state", return_value="unanswered"))
        self.comments = [request_comment()]
        contexts.enter_context(patch.object(backport, "pages", side_effect=lambda *_args: iter(self.comments)))
        self.api = contexts.enter_context(patch.object(backport, "github"))
        contexts.enter_context(contextlib.redirect_stdout(io.StringIO()))

    def retry(self):
        backport.retry_backport(backport.ScanConfig(REPOSITORY, SOURCE, TARGET, []),
                               1, "token", request_comment(), NOW)

    def test_old_request_does_not_suppress_deliberate_retry(self):
        self.retry()
        self.api.assert_called_once()
        self.assertEqual(self.api.call_args.args[:3],
                         (f"/repos/{REPOSITORY}/issues/1/comments", "token", {"body": "/cherry-pick release-4.23"}))

    def test_newer_request_prevents_duplicate_and_recovers_lost_response(self):
        self.retry()
        recover = self.api.call_args.kwargs["recover"]
        self.assertIsNone(recover())
        newer = request_comment(comment_id=200, created="2026-12-10T23:00:00Z")
        self.comments.append(newer)
        self.assertEqual(recover(), newer)
        self.retry()
        self.api.assert_called_once()

    def test_recent_manual_request_prevents_resend(self):
        self.comments.append(request_comment(author="human", comment_id=200, created="2026-12-10T23:00:00Z"))
        self.retry()
        self.api.assert_not_called()

    def test_unanswered_manual_request_can_expire(self):
        self.comments.append(request_comment(author="human", comment_id=200, created="2026-12-10T21:00:00Z"))
        self.retry()
        self.api.assert_called_once()

    def test_manual_request_during_post_recheck_prevents_duplicate(self):
        newer = request_comment(author="human", comment_id=200, created="2026-12-10T23:00:00Z")
        with patch.object(backport, "pages", side_effect=[iter(self.comments), iter(self.comments + [newer])]):
            self.retry()
        self.api.assert_not_called()

    def test_late_response_cancels_retry(self):
        for state in ("waiting", "merged", "needs-manual"):
            with self.subTest(state=state):
                self.state.return_value = state
                self.retry()
        self.api.assert_not_called()

    def test_recheck_error_does_not_post(self):
        self.state.side_effect = ValueError("cannot determine state")
        with self.assertRaises(ValueError):
            self.retry()
        self.api.assert_not_called()


class MainTests(unittest.TestCase):
    def test_guards_and_fixed_start_rolling_window(self):
        spec = {"type": "periodic", "extra_refs": [{"org": "example", "repo": "operator", "base_ref": SOURCE}]}
        env = {"JOB_SPEC": json.dumps(spec), "BACKPORT_REPOSITORY": REPOSITORY,
               "SOURCE_BRANCH": SOURCE, "TARGET_BRANCH": TARGET, "GITHUB_TOKEN_PATH": "/unused",
               "BACKPORT_START_TIME": "2026-12-04T00:00:00Z", "EXCLUDED_PATHS": "^vendor/",
               "BACKPORT_DRY_RUN": "true"}
        with patch.dict(backport.os.environ, env), patch.object(backport.Path, "read_text", return_value="token"), \
                patch.object(backport, "scan") as scan, patch.object(backport, "datetime") as clock, \
                contextlib.redirect_stdout(io.StringIO()):
            clock.fromisoformat.side_effect = datetime.fromisoformat
            for current, cutoff in (("2026-12-05T00:00:00Z", "2026-12-04T00:00:00Z"),
                                    ("2026-12-20T00:00:00Z", "2026-12-13T00:00:00Z")):
                clock.now.return_value = backport.timestamp(current)
                backport.main()
                self.assertEqual(scan.call_args.args[2], backport.timestamp(cutoff))
            clock.now.assert_called_with(timezone.utc)
            for kind, branch in (("postsubmit", SOURCE), ("presubmit", SOURCE), ("periodic", "other")):
                scan.reset_mock()
                spec["type"] = kind
                spec["extra_refs"][0]["base_ref"] = branch
                backport.os.environ["JOB_SPEC"] = json.dumps(spec)
                backport.main()
                scan.assert_not_called()

    def test_comment_recheck_avoids_duplicate(self):
        with patch.object(backport, "pages", return_value=iter([request_comment()])), \
                patch.object(backport, "github") as api, contextlib.redirect_stdout(io.StringIO()):
            backport.request_backport(REPOSITORY, 1, TARGET, "token")
        api.assert_not_called()


if __name__ == "__main__":
    unittest.main()
