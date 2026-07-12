#!/usr/bin/env python3
"""Isolated behavioral tests for the fd-relative installer helper."""

import os
import pathlib
import subprocess
import sys
import tempfile
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
INSTALLER = REPO_ROOT / "install.sh"


def embedded_helper_source():
    source = INSTALLER.read_text(encoding="utf-8")
    begin = "# BEGIN EMBEDDED SECURE LINK HELPER\n"
    end = "# END EMBEDDED SECURE LINK HELPER"
    return source.split(begin, 1)[1].split(end, 1)[0]


class SecureLinkTests(unittest.TestCase):
    def run_helper(self, home, target, extra_env=None):
        env = os.environ.copy()
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [sys.executable, "-c", embedded_helper_source(), str(home), str(target)],
            capture_output=True,
            check=False,
            env=env,
            text=True,
        )

    def test_creates_final_link(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            home = root / "home"
            home.mkdir()
            result = self.run_helper(home, "/trusted/source/.")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(os.readlink(home / ".claude/skills/rc-launcher"), "/trusted/source/.")

    def test_refuses_existing_destination(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = pathlib.Path(temporary) / "home"
            destination = home / ".claude/skills/rc-launcher"
            destination.parent.mkdir(parents=True)
            destination.write_text("foreign", encoding="utf-8")
            result = self.run_helper(home, "/trusted/source/.")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Refusing to replace conflicting path", result.stderr)
            self.assertEqual(destination.read_text(encoding="utf-8"), "foreign")

    def test_refuses_symlinked_skills_parent(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            home = root / "home"
            foreign = root / "foreign"
            (home / ".claude").mkdir(parents=True)
            foreign.mkdir()
            os.symlink(foreign, home / ".claude/skills")
            result = self.run_helper(home, "/trusted/source/.")
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((foreign / "rc-launcher").exists())

    def test_refuses_symlinked_home(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            foreign = root / "foreign"
            foreign.mkdir()
            home_link = root / "home"
            os.symlink(foreign, home_link)
            result = self.run_helper(home_link, "/trusted/source/.")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Could not open HOME", result.stderr)
            self.assertFalse((foreign / ".claude").exists())

    def test_forced_failure_creates_no_artifact(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = pathlib.Path(temporary) / "home"
            home.mkdir()
            result = self.run_helper(home, "/trusted/source/.", {"RC_LAUNCHER_TEST_FORCE_POSTCONDITION_FAILURE": "1"})
            self.assertNotEqual(result.returncode, 0)
            skills = home / ".claude/skills"
            self.assertFalse((skills / "rc-launcher").exists())
            self.assertEqual(list(skills.glob(".rc-launcher-install-*")), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
