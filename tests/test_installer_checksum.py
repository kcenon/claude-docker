#!/usr/bin/env python3
"""The installer check separates match, drift and "could not check"."""

import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/check-installer-checksum.py"
ADDRESS = "https://installer.invalid/install.sh"
OTHER_PIN = "a" * 64


class InstallerChecksumTests(unittest.TestCase):
    """Run the real script with a stand-in curl, so exit codes are the real ones."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.tmp = Path(temporary.name)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.executed = self.tmp / "executed"
        self.body = f"#!/bin/sh\ntouch '{self.executed}'\n".encode()
        self.pin = hashlib.sha256(self.body).hexdigest()
        self.serve(self.body)

    def serve(self, body, status=0):
        (self.tmp / "body").write_bytes(body)
        curl = self.bin / "curl"
        curl.write_text(f"#!/bin/sh\nprintf '%s\\n' \"$@\" > '{self.tmp}/argv'\n"
                        f"/bin/cat '{self.tmp}/body'\nexit {status}\n")
        curl.chmod(0o755)

    def dockerfile(self, *pins, address=ADDRESS):
        path = self.tmp / "Dockerfile"
        path.write_text("# ARG CLAUDE_INSTALLER_SHA256=comment\n"
                        + "".join(f"ARG CLAUDE_INSTALLER_SHA256{pin}\n" for pin in pins)
                        + f"RUN curl -fsSL {address} -o /tmp/claude-install.sh\n")
        return path

    def check(self, *args, actions=False):
        environment = {"PATH": str(self.bin), "GITHUB_ACTIONS": "true" if actions else ""}
        return subprocess.run([sys.executable, str(SCRIPT), *map(str, args)],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              universal_newlines=True, env=environment)

    def assert_unchecked(self, result):
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertNotIn("drift", result.stdout + result.stderr)
        self.assertNotIn("matches", result.stdout)

    def test_match_passes_without_running_the_download(self):
        result = self.check("--dockerfile", self.dockerfile("=" + self.pin), actions=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("::error::", result.stdout)
        self.assertIn(ADDRESS, (self.tmp / "argv").read_text().splitlines())
        self.assertFalse(self.executed.exists(), "The downloaded script was executed")

    def test_drift_names_both_values_and_the_procedure(self):
        path = self.dockerfile("=" + OTHER_PIN)
        result = self.check("--dockerfile", path)
        self.assertEqual(result.returncode, 1, result.stderr)
        for expected in (OTHER_PIN, self.pin, "docs/MAINTENANCE.md"):
            self.assertIn(expected, result.stderr)
        self.assertNotIn("::error::", result.stdout)

        annotation = self.check("--dockerfile", path, actions=True)
        self.assertEqual(annotation.returncode, 1)
        self.assertRegex(annotation.stdout, f"(?m)^::error::.*{OTHER_PIN}.*{self.pin}")

    def test_failed_download_is_neither_match_nor_drift(self):
        # The body is served as well, so ignoring curl's status would yield a
        # match for the first pin and drift for the second.
        self.serve(self.body, status=22)
        for pin in (self.pin, OTHER_PIN):
            with self.subTest(pin=pin):
                self.assert_unchecked(self.check("--dockerfile", self.dockerfile("=" + pin)))

    def test_missing_curl_is_unchecked(self):
        (self.bin / "curl").unlink()
        self.assert_unchecked(self.check("--dockerfile", self.dockerfile("=" + self.pin)))

    def test_successful_response_that_is_not_a_script_is_unchecked(self):
        for body in (b"", b"<!DOCTYPE html><title>Just a moment...</title>"):
            with self.subTest(body=body):
                self.serve(body)
                self.assert_unchecked(self.check("--dockerfile", self.dockerfile("=" + OTHER_PIN)))

    def test_ambiguous_or_malformed_dockerfile_is_unchecked(self):
        good = "=" + self.pin
        # Each duplicate pairs a matching pin with another line: reading only
        # the first or only the last usable pin would pass.
        for pins in ((), (good, "=" + OTHER_PIN), ("=" + OTHER_PIN, good),
                     (good, ""), ("",), ("=" + self.pin[:-1],), (good + "0",)):
            with self.subTest(pins=pins):
                self.assert_unchecked(self.check("--dockerfile", self.dockerfile(*pins)))
        for address in ("https://installer.invalid/other", ADDRESS + " https://second.invalid/install.sh"):
            with self.subTest(address=address):
                self.assert_unchecked(self.check("--dockerfile", self.dockerfile(good, address=address)))

    def test_unreadable_dockerfile_and_bad_arguments_are_unchecked(self):
        self.assert_unchecked(self.check("--dockerfile", self.tmp / "absent"))
        self.assert_unchecked(self.check("--unknown"))

    def test_repository_dockerfile_is_still_parsed(self):
        # The stand-in body cannot match the real pin, so drift is the proof
        # that the default path, the pin and the URL were all read.
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        text = (ROOT / "Dockerfile").read_text(encoding="utf-8")
        pinned = re.search(r"pinned ([0-9a-f]{64}),", result.stderr)
        self.assertIsNotNone(pinned, result.stderr)
        self.assertIn(pinned[1], text)
        self.assertIn(f"curl -fsSL {(self.tmp / 'argv').read_text().splitlines()[-1]} ", text)


if __name__ == "__main__":
    unittest.main()
