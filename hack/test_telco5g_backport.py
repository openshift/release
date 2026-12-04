#!/usr/bin/env python3
"""Offline retry tests: python3 -B hack/test_telco5g_backport.py."""

import contextlib
from email.message import Message
from http.client import IncompleteRead
import importlib.util
import io
import json
from pathlib import Path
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


def http_error(code, **headers):
    message = Message()
    for name, value in headers.items():
        message[name] = value
    return HTTPError("https://api.github.com/test", code, "failure", message, io.BytesIO())


class RetryTests(unittest.TestCase):
    def setUp(self):
        self.urlopen = self.enterContext(patch.object(backport.urllib.request, "urlopen"))
        self.sleep = self.enterContext(patch.object(backport.time, "sleep"))
        self.enterContext(patch.object(backport.time, "time", return_value=1000))
        self.output = self.enterContext(contextlib.redirect_stdout(io.StringIO()))

    # unittest.TestCase.enterContext is unavailable in the step's Python 3.9.
    def enterContext(self, manager):
        value = manager.__enter__()
        self.addCleanup(manager.__exit__, None, None, None)
        return value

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


if __name__ == "__main__":
    unittest.main()
