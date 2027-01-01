#!/usr/bin/env python3
"""Compare the Dockerfile's Claude installer checksum with the published script.

Exit status: 0 when they match, 1 when they differ, 2 when the comparison could
not be made (bad arguments, unreadable pin, failed download).
"""

import argparse
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys

MATCH, DRIFT, UNCHECKED = 0, 1, 2
PROCEDURE = "docs/MAINTENANCE.md (Claude Installer Checksum)"

# Every declaration is collected, whatever its value looks like, so a malformed
# or second pin is reported instead of being skipped over.
PIN = re.compile(r"^[ \t]*ARG[ \t]+CLAUDE_INSTALLER_SHA256\b(.*)$", re.M | re.I)
URL = re.compile(r"https://[^\s\"']+/install\.sh\b")


def read_inputs(dockerfile):
    """Take both values from the Dockerfile: a copy here could drift from it."""
    text = dockerfile.read_text(encoding="utf-8")
    pins = PIN.findall(text)
    if len(pins) != 1:
        raise ValueError(f"expected one ARG CLAUDE_INSTALLER_SHA256 line, found {len(pins)}")
    value = re.fullmatch(r"=([0-9a-fA-F]{64})\s*", pins[0])
    if not value:
        raise ValueError("CLAUDE_INSTALLER_SHA256 is not a 64-digit hexadecimal value")
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    urls = set(URL.findall(code))
    if len(urls) != 1:
        raise ValueError(f"expected one https install.sh URL, found {len(urls)}")
    return value[1].lower(), urls.pop()


def download(url):
    # curl rather than urllib: claude.ai answers urllib's default client with
    # 403, and the image build fetches with curl, so this sees what it sees.
    result = subprocess.run(
        ["curl", "-fsSL", "--proto", "=https", "--retry", "2", "--max-time", "60", url],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        detail = " ".join(result.stderr.decode("utf-8", "replace").split())
        raise ValueError(f"download of {url} failed (curl exit {result.returncode}): {detail}")
    # An interstitial or empty page served with status 200 is not a new
    # installer release, so it must not be reported as one.
    if not result.stdout.startswith(b"#!"):
        raise ValueError(f"{url} did not return a script")
    return result.stdout


def report(message):
    print(message, file=sys.stderr)
    if os.environ.get("GITHUB_ACTIONS") == "true":
        print(f"::error::{message}")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dockerfile", type=Path,
                        default=Path(__file__).resolve().parents[1] / "Dockerfile")
    args = parser.parse_args()
    try:
        pinned, url = read_inputs(args.dockerfile)
        actual = hashlib.sha256(download(url)).hexdigest()
    # Python exits 1 on an uncaught exception, which here would claim drift.
    except Exception as error:
        report(f"Installer checksum not checked for {args.dockerfile}: {error}")
        return UNCHECKED
    if actual != pinned:
        report(f"Installer checksum drift in {args.dockerfile}: pinned {pinned}, "
               f"but {url} is now {actual}. Image builds fail until the pin is "
               f"updated; follow {PROCEDURE}.")
        return DRIFT
    print(f"Installer checksum in {args.dockerfile} matches {url}: {pinned}")
    return MATCH


if __name__ == "__main__":
    sys.exit(main())
