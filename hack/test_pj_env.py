#!/usr/bin/env python3
import os
import subprocess
import sys
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'pj_env.py')


class PjEnvUsageTest(unittest.TestCase):
    def test_missing_author_prints_usage(self):
        result = subprocess.run(
            [sys.executable, SCRIPT, 'openshift/release', 'master', '31415'],
            capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn('Usage:', result.stderr)
        self.assertNotIn('Traceback', result.stderr)


if __name__ == '__main__':
    unittest.main()
