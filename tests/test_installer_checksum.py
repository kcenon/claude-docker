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
OTHER_ADDRESS = "https://second.invalid/cli/install.sh"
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

    def serve(self, body, status=0, other=None, other_status=0):
        """Answer with body, or with `other` for OTHER_ADDRESS when it is given."""
        (self.tmp / "body").write_bytes(body)
        (self.tmp / "other").write_bytes(body if other is None else other)
        curl = self.bin / "curl"
        curl.write_text(f"#!/bin/sh\nprintf '%s\\n' \"$@\" >> '{self.tmp}/argv'\n"
                        f"for url; do :; done\n"
                        f"if [ \"$url\" = '{OTHER_ADDRESS}' ]; then\n"
                        f"/bin/cat '{self.tmp}/other'; exit {other_status}\nfi\n"
                        f"/bin/cat '{self.tmp}/body'\nexit {status}\n")
        curl.chmod(0o755)

    def dockerfile(self, *pins, address=ADDRESS):
        path = self.tmp / "Dockerfile"
        path.write_text("# ARG CLAUDE_INSTALLER_SHA256=comment\n"
                        + "".join(f"ARG CLAUDE_INSTALLER_SHA256{pin}\n" for pin in pins)
                        + self.install("CLAUDE", address))
        return path

    def install(self, name, address):
        # Continued over lines with a comment between, as Docker allows.
        return (f"RUN curl -fsSL {address} -o /tmp/install.sh \\\n"
                "    # not part of the instruction: https://comment.invalid/install.sh\n"
                f'    && echo "${{{name}_INSTALLER_SHA256}}  /tmp/install.sh" | sha256sum -c -\n')

    def two_installers(self, first, second, swap=False):
        """Two pins ahead of both RUNs, so only the RUN can tell them apart."""
        path = self.tmp / "Dockerfile"
        addresses = (OTHER_ADDRESS, ADDRESS) if swap else (ADDRESS, OTHER_ADDRESS)
        path.write_text(f"ARG CLAUDE_INSTALLER_SHA256={first}\nARG AGY_INSTALLER_SHA256={second}\n"
                        + self.install("CLAUDE", addresses[0]) + self.install("AGY", addresses[1]))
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

    def test_each_pin_is_compared_with_the_script_its_own_run_downloads(self):
        other = b"#!/bin/sh\n# second installer\n"
        other_pin = hashlib.sha256(other).hexdigest()
        self.serve(self.body, other=other)
        result = self.check("--dockerfile", self.two_installers(self.pin, other_pin))
        self.assertEqual(result.returncode, 0, result.stderr)
        for name, pin in (("CLAUDE", self.pin), ("AGY", other_pin)):
            self.assertRegex(result.stdout, f"{name}_INSTALLER_SHA256 .* matches .*{pin}")
        # Both values are still present and both scripts still download, but
        # each RUN now verifies against the other installer's pin.
        crossed = self.check("--dockerfile", self.two_installers(self.pin, other_pin, swap=True))
        self.assertEqual(crossed.returncode, 1, crossed.stdout)
        self.assertEqual(crossed.stderr.count("drift"), 2, crossed.stderr)

    def test_drift_in_either_installer_is_reported_by_name(self):
        for pins, drifted, fine in (((OTHER_PIN, self.pin), "CLAUDE", "AGY"),
                                    ((self.pin, OTHER_PIN), "AGY", "CLAUDE")):
            with self.subTest(drifted=drifted):
                result = self.check("--dockerfile", self.two_installers(*pins))
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(f"{drifted}_INSTALLER_SHA256 drift", result.stderr)
                self.assertIn(f"{fine}_INSTALLER_SHA256 in", result.stdout)

    def test_failed_download_of_one_installer_hides_neither_match_nor_drift(self):
        for pin, expected in ((self.pin, 2), (OTHER_PIN, 1)):
            for broken in ("first", "second"):
                with self.subTest(pin=pin, broken=broken):
                    self.serve(self.body, status=22 if broken == "first" else 0,
                               other_status=22 if broken == "second" else 0)
                    result = self.check("--dockerfile", self.two_installers(pin, pin))
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertEqual(result.stderr.count("not checked"), 1, result.stderr)

    def test_installer_that_cannot_be_paired_is_unchecked(self):
        pin = f"ARG CLAUDE_INSTALLER_SHA256={self.pin}\n"
        run = self.install("CLAUDE", ADDRESS)
        # Each file also holds one complete matching pair, which must not pass
        # on behalf of the installer that nothing verifies.
        for label, extra in (
                ("url without a pin", f"RUN curl -fsSL {OTHER_ADDRESS} | bash\n"),
                ("pin never used", f"ARG AGY_INSTALLER_SHA256={self.pin}\n"),
                ("pin never declared", self.install("AGY", OTHER_ADDRESS)),
                ("pin shared by two installers", self.install("CLAUDE", OTHER_ADDRESS))):
            with self.subTest(label):
                path = self.tmp / "Dockerfile"
                path.write_text(pin + run + extra)
                self.assert_unchecked(self.check("--dockerfile", path))

    def test_unreadable_dockerfile_and_bad_arguments_are_unchecked(self):
        self.assert_unchecked(self.check("--dockerfile", self.tmp / "absent"))
        self.assert_unchecked(self.check("--unknown"))

    def test_repository_dockerfile_is_still_parsed(self):
        # The stand-in body cannot match a real pin, so drift is the proof that
        # the default path, each pin and each URL were all read.
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        text = (ROOT / "Dockerfile").read_text(encoding="utf-8")
        for name, host in (("CLAUDE", "claude.ai"), ("AGY", "antigravity.google")):
            with self.subTest(name):
                drift = re.search(rf"{name}_INSTALLER_SHA256 drift .* pinned ([0-9a-f]{{64}}), "
                                  rf"but (https://{re.escape(host)}/\S+) is now", result.stderr)
                self.assertIsNotNone(drift, result.stderr)
                self.assertIn(f"ARG {name}_INSTALLER_SHA256={drift[1]}\n", text)
                self.assertIn(f"curl -fsSL {drift[2]} ", text)


if __name__ == "__main__":
    unittest.main()
