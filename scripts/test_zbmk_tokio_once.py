#!/usr/bin/env python3
"""Tests for scripts/zbmk_tokio_once.py (argument and environment checks only)."""

from __future__ import annotations

# Allow `python3 -m unittest discover -s scripts -p 'test_zbmk*.py'` from the repo root.
import sys
from pathlib import Path as _Path
sys.path.insert(0, str(_Path(__file__).resolve().parent))


import os
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
RUNNER = HERE / "zbmk_tokio_once.py"


class TokioOnceTests(unittest.TestCase):
    def test_usage(self) -> None:
        env = dict(os.environ)
        env.pop("ZBMK_TOKIO", None)
        result = subprocess.run(
            [sys.executable, str(RUNNER)], capture_output=True, text=True, env=env
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("usage:", result.stderr)

    def test_requires_tokio_dir(self) -> None:
        env = dict(os.environ)
        env.pop("ZBMK_TOKIO", None)
        result = subprocess.run(
            [sys.executable, str(RUNNER), "stock"],
            capture_output=True,
            text=True,
            env=env,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("ZBMK_TOKIO", result.stderr)

    def test_rejects_unknown_variant(self) -> None:
        env = dict(os.environ, ZBMK_TOKIO="/tmp")
        result = subprocess.run(
            [sys.executable, str(RUNNER), "not-a-variant"],
            capture_output=True,
            text=True,
            env=env,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("unknown variant", result.stderr)


if __name__ == "__main__":
    unittest.main()
