#!/usr/bin/env python3
"""Tests hack/catalog-index-pin.py against a local registry that answers like quay.io.

Run it from the repository root: python hack/test-catalog-index-pin.py
"""
import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "hack/catalog-index-pin.py"
CHART = ROOT / "charts/rhdh"
REPOSITORY = "veecode/plugin-catalog-index"
CURRENT, OLDER = "a" * 64, "b" * 64
ANCHOR = "bs_1.54.9_20261015T134717"


class Registry:
    """The two quay.io endpoints the script reads: the tag listing and the manifest HEAD."""

    def __init__(self, tags, served=None, page_size=2):
        served = set(tags.values()) if served is None else served

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                url = urllib.parse.urlparse(self.path)
                if url.path != f"/api/v1/repository/{REPOSITORY}/tag/":
                    return self.send_error(404)
                page = int(urllib.parse.parse_qs(url.query)["page"][0])
                names = list(tags)[(page - 1) * page_size:page * page_size]
                body = json.dumps({
                    "page": page,
                    "has_additional": page * page_size < len(tags),
                    "tags": [{"name": n, "manifest_digest": f"sha256:{tags[n]}"} for n in names],
                }).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_HEAD(self):
                prefix = f"/v2/{REPOSITORY}/manifests/sha256:"
                digest = self.path.removeprefix(prefix)
                if not self.path.startswith(prefix) or digest not in served:
                    return self.send_error(404)
                self.send_response(200)
                self.send_header("Docker-Content-Digest", f"sha256:{digest}")
                self.end_headers()

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def values(tag, digest=""):
    return f"""image:
  registry: docker.io
  tag: "4.0.0-rc.1"
  digest: "sha256:{OLDER}"
catalogIndex:
  image:
    registry: "quay.io"
    # A comment above the repository stays.
    repository: "{REPOSITORY}"
    tag: "{tag}"
    # A comment between the keys stays.
    digest: "{digest and 'sha256:' + digest}"
  extraImages: []
"""


class CatalogIndexPinTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.chart_dir = directory.name
        self.values = Path(directory.name) / "values.yaml"
        (Path(directory.name) / "Chart.yaml").write_text("version: 4.0.0-rc.1\n")

    def run_script(self, registry_tags, command, *args, served=None, page_size=2, content=None):
        registry = Registry(registry_tags, served, page_size)
        self.addCleanup(registry.close)
        if content is not None:
            self.values.write_text(content)
        return subprocess.run(
            [sys.executable, str(SCRIPT), command, *args, "--chart-dir", self.chart_dir],
            env={**os.environ, "CATALOG_INDEX_REGISTRY_URL": registry.url},
            capture_output=True, text=True)

    def test_pin_takes_the_chart_version_and_rewrites_only_tag_and_digest(self):
        result = self.run_script(
            {"bs_1.54.9": OLDER, "bs_1.54.9-4.0.0-rc.1": CURRENT, "4.0.0-rc.1": CURRENT}, "pin",
            content=values("old"))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.values.read_text(), values("4.0.0-rc.1", CURRENT))
        self.assertIn("kept by 4.0.0-rc.1", result.stdout)

    def test_pin_twice_changes_nothing(self):
        self.run_script({"4.0.0-rc.1": CURRENT}, "pin", content=values("old"))
        pinned = self.values.read_text()
        result = self.run_script({"4.0.0-rc.1": CURRENT}, "pin")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.values.read_text(), pinned)
        self.assertIn("already pins", result.stdout)

    def test_pin_refuses_a_digest_that_only_a_moving_tag_holds(self):
        before = values("old")
        result = self.run_script(
            {"bs_1.54.9": CURRENT, "latest": CURRENT}, "pin", "bs_1.54.9", content=before)
        self.assertEqual(result.returncode, 1)
        self.assertIn("no fixed tag points at it", result.stdout)
        self.assertEqual(self.values.read_text(), before)

    def test_pin_finds_a_timestamped_tag_on_a_later_page(self):
        result = self.run_script(
            {"bs_1.54.9": CURRENT, "latest": OLDER, "4.0.0-rc.1": OLDER, ANCHOR: CURRENT},
            "pin", "bs_1.54.9", content=values("old"))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.values.read_text(), values("bs_1.54.9", CURRENT))

    def test_the_shipped_values_are_what_pin_writes(self):
        shipped = (CHART / "values.yaml").read_text()
        image = yaml.safe_load(shipped)["catalogIndex"]["image"]
        result = self.run_script(
            {image["tag"]: image["digest"].removeprefix("sha256:")}, "pin", image["tag"], content=shipped)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.values.read_text(), shipped)

    def test_check_passes_for_a_served_digest_that_a_fixed_tag_holds(self):
        for name in ["4.0.0-rc.1", "4.0.0", ANCHOR]:
            with self.subTest(name=name):
                result = self.run_script({"bs_1.54.9": OLDER, name: CURRENT}, "check", content=values(name, CURRENT))
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertIn(f"kept by {name}", result.stdout)

    def test_check_fails_when_the_index_is_not_pinned_by_digest(self):
        result = self.run_script({"4.0.0-rc.1": CURRENT}, "check", content=values("4.0.0-rc.1"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("is not pinned by digest", result.stdout)

    def test_check_fails_when_the_registry_does_not_serve_the_digest(self):
        result = self.run_script(
            {"4.0.0-rc.1": CURRENT}, "check", served=set(), content=values("4.0.0-rc.1", CURRENT))
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"quay.io does not serve {REPOSITORY}@sha256:{CURRENT}", result.stdout)

    def test_check_fails_when_no_fixed_tag_points_at_the_digest(self):
        result = self.run_script(
            {"bs_1.54.9": CURRENT, "latest": CURRENT, ANCHOR: OLDER}, "check",
            content=values("bs_1.54.9", CURRENT))
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"no fixed tag points at sha256:{CURRENT}", result.stdout)


if __name__ == "__main__":
    unittest.main()
