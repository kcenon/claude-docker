#!/usr/bin/env python3
"""Compare the Dockerfile's installer checksums with the published scripts.

Every `ARG <NAME>_INSTALLER_SHA256` is paired with the install.sh URL of the RUN
instruction that verifies against it, and each pair is compared on its own.

Exit status: 0 when all match, 1 when any differs, 2 when a comparison could not
be made (bad arguments, unreadable pin, failed download) and none differs.
"""

import argparse
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys

MATCH, DRIFT, UNCHECKED = 0, 1, 2
PROCEDURE = "docs/MAINTENANCE.md"

# Every declaration is collected, whatever its value looks like, so a malformed
# or second pin is reported instead of being skipped over.
PIN = re.compile(r"^[ \t]*ARG[ \t]+(\w+_INSTALLER_SHA256)\b(.*)$", re.M | re.I)
USE = re.compile(r"\$\{?(\w+_INSTALLER_SHA256)\b")
URL = re.compile(r"https://[^\s\"']+/install\.sh\b")


def read_inputs(dockerfile):
    """Return (pin name, checksum, URL) for every installer in the Dockerfile.

    Everything comes from the file, names included: a list kept here could drift
    from it, and the workflow also reads branches that carry fewer installers.
    What cannot be paired is an error, so an installer never goes unchecked
    silently.
    """
    text = dockerfile.read_text(encoding="utf-8")
    pins = {}
    for name, rest in PIN.findall(text):
        if name in pins:
            raise ValueError(f"expected one ARG {name} line, found more")
        value = re.fullmatch(r"=([0-9a-fA-F]{64})\s*", rest)
        if not value:
            raise ValueError(f"{name} is not a 64-digit hexadecimal value")
        pins[name] = value[1].lower()
    if not pins:
        raise ValueError("expected at least one ARG <NAME>_INSTALLER_SHA256 line, found 0")
    # Comments go first: Docker drops them inside a continued instruction too.
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    urls = {}
    for instruction in re.sub(r"\\[ \t]*\n", " ", code).splitlines():
        found, used = set(URL.findall(instruction)), set(USE.findall(instruction))
        if not found and not used:
            continue
        if len(found) != 1 or len(used) != 1:
            raise ValueError("expected one https install.sh URL and one installer checksum per "
                             f"instruction, found {len(found)} and {len(used)}")
        name = used.pop()
        if name in urls:
            raise ValueError(f"{name} is used by more than one instruction")
        urls[name] = found.pop()
    if set(urls) != set(pins):
        raise ValueError("installer checksums declared and used differ: "
                         + ", ".join(sorted(set(urls) ^ set(pins))))
    return [(name, pins[name], urls[name]) for name in pins]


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


def check(dockerfile, name, pinned, url):
    try:
        actual = hashlib.sha256(download(url)).hexdigest()
    # Python exits 1 on an uncaught exception, which here would claim drift.
    except Exception as error:
        report(f"{name} not checked for {dockerfile}: {error}")
        return UNCHECKED
    if actual != pinned:
        report(f"{name} drift in {dockerfile}: pinned {pinned}, "
               f"but {url} is now {actual}. Image builds fail until the pin is "
               f"updated; follow {PROCEDURE}.")
        return DRIFT
    print(f"{name} in {dockerfile} matches {url}: {pinned}")
    return MATCH


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dockerfile", type=Path,
                        default=Path(__file__).resolve().parents[1] / "Dockerfile")
    args = parser.parse_args()
    try:
        installers = read_inputs(args.dockerfile)
    # As above: an uncaught exception would exit 1 and claim drift.
    except Exception as error:
        report(f"Installer checksums not checked for {args.dockerfile}: {error}")
        return UNCHECKED
    # Check all of them before deciding, so one failure does not hide another.
    # Drift outranks a failed download: it is a finding, not a missing answer.
    results = [check(args.dockerfile, *installer) for installer in installers]
    return DRIFT if DRIFT in results else max(results)


if __name__ == "__main__":
    sys.exit(main())
