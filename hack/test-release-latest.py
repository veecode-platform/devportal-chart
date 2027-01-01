#!/usr/bin/env python3
"""Tests which chart version the release workflow marks as the latest release.

Runs the script of the release step of publish-chart-release.yml with a `gh` that only records its arguments, so nothing
is published.

Usage: hack/test-release-latest.py [workflow file]
"""
import os
import subprocess
import sys
import tempfile

import yaml

WORKFLOW = sys.argv[1] if len(sys.argv) > 1 else ".github/workflows/publish-chart-release.yml"
STEP = "Create or complete the GitHub release"
GH = """#!/bin/sh
[ "$2" = view ] && exit 1
printf '%s\\n' "$@" > "$RECORD"
"""

with open(WORKFLOW) as file:
    workflow = yaml.safe_load(file)
script = next(s["run"] for s in workflow["jobs"]["package-and-release"]["steps"] if s.get("name") == STEP)
failures = 0


def flags(version, mark_latest):
    with tempfile.TemporaryDirectory() as tmp:
        with open(f"{tmp}/gh", "w") as gh:
            gh.write(GH)
        os.chmod(f"{tmp}/gh", 0o755)
        env = {"PATH": f"{tmp}:/usr/bin:/bin", "RECORD": f"{tmp}/args", "GITHUB_REPOSITORY": "example-org/chart",
               "TAG": f"chart-v{version}", "CHART_VERSION": version, "PACKAGE_PATH": "p.tgz", "CHECKSUM_PATH": "p.sha256",
               "MARK_LATEST": mark_latest}
        subprocess.run(["bash", "-c", script], env=env, check=True, stdout=subprocess.DEVNULL)
        with open(f"{tmp}/args") as args:
            return [a for a in args.read().splitlines() if a.startswith(("--latest", "--prerelease"))]


for version, mark_latest, want in [
    ("1.1.4", "false", []),
    ("4.0.0-rc.9", "false", ["--prerelease", "--latest=false"]),
    ("4.0.0-rc.9", "true", ["--prerelease", "--latest=false"]),
    ("4.0.0", "false", ["--latest=false"]),
    ("4.12.3", "false", ["--latest=false"]),
    ("10.0.0", "false", ["--latest=false"]),
    ("4.0.0", "true", []),
]:
    got = flags(version, mark_latest)
    failures += got != want
    print(f"{'ok  ' if got == want else 'FAIL'} {version}, latest asked: {mark_latest}: {got}")

print(f"{failures} failure(s)")
sys.exit(bool(failures))
