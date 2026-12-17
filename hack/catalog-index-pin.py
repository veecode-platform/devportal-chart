#!/usr/bin/env python3
"""Pin the plugin catalog index by digest, and check that the pin holds.

The chart (charts/rhdh) installs the index from catalogIndex.image. The digest key holds
sha256:<64 hex digits> and wins over the tag, which only names the release for a reader.

  catalog-index-pin.py pin [--chart-dir DIR] [TAG]
      Resolves TAG (default: the chart version) on quay.io and rewrites tag and digest of
      catalogIndex.image in DIR/values.yaml, and nothing else. Refuses a digest that no fixed
      tag points at.
  catalog-index-pin.py check [--chart-dir DIR]
      Fails unless values.yaml pins the index by digest, quay.io serves that digest, and
      a fixed tag points at it.

A fixed tag is never re-pointed, so a digest that carries one stays available: the product
version of a 4.x index (4.0.0-rc.1, 4.0.0), which the publication refuses to write twice, or
the timestamped tag of the earlier lines, bs_<version>_<timestamp>. CATALOG_INDEX_REGISTRY_URL
replaces https://<registry>, so the test can use a local registry.
"""
import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

import yaml

FIXED = re.compile(r"[4-9]\d*\.\d+\.\d+(-rc\.\d+)?|bs_\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?_\d{8}T\d{6}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
IMAGE_KEYS = re.compile(
    r"(?P<head>^catalogIndex:\n(?:  #.*\n)*  image:\n(?:    .*\n)*?    tag: ).*\n"
    r"(?P<middle>(?:    .*\n)*?    digest: ).*\n",
    re.M)
MANIFEST_TYPES = ",".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])


def fail(*errors):
    for error in errors:
        print(f"::error::{error}")
    sys.exit(1)


def fetch(url, method="GET", accept="application/json", attempts=3):
    """Returns the response, or None when the registry answers 404."""
    request = urllib.request.Request(url, method=method, headers={"Accept": accept})
    for attempt in range(1, attempts + 1):
        try:
            return urllib.request.urlopen(request, timeout=30)
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            if e.code != 429 and e.code < 500:
                fail(f"{url} answered HTTP {e.code}")
            error = e
        except (urllib.error.URLError, TimeoutError) as e:
            error = e
        if attempt < attempts:
            time.sleep(5 * attempt)
    fail(f"registry unreachable after {attempts} attempts: {error}")


def read_image(chart_dir):
    with open(f"{chart_dir}/values.yaml") as f:
        return yaml.safe_load(f)["catalogIndex"]["image"]


def registry_url(registry):
    if registry != "quay.io":
        fail(f"unsupported registry {registry}: this script only resolves quay.io")
    return os.environ.get("CATALOG_INDEX_REGISTRY_URL", f"https://{registry}")


def tags(base, repository):
    """Yields (name, digest) of each active tag of the repository, newest first."""
    page, more = 1, True
    while more:
        response = fetch(f"{base}/api/v1/repository/{repository}/tag/"
                         f"?onlyActiveTags=true&limit=100&page={page}")
        if response is None:
            fail(f"{base} has no repository {repository}")
        body = json.load(response)
        for tag in body["tags"]:
            yield tag["name"], tag["manifest_digest"]
        page, more = page + 1, body["has_additional"]


def anchor(base, repository, digest):
    """Returns a fixed tag that points at the digest, or None."""
    return next((name for name, published in tags(base, repository)
                 if published == digest and FIXED.fullmatch(name)), None)


def serves(base, repository, digest):
    response = fetch(f"{base}/v2/{repository}/manifests/{digest}",
                     method="HEAD", accept=MANIFEST_TYPES)
    return response is not None and response.headers["Docker-Content-Digest"] == digest


def pin(chart_dir, tag):
    if tag is None:
        with open(f"{chart_dir}/Chart.yaml") as f:
            tag = str(yaml.safe_load(f)["version"])
    path = f"{chart_dir}/values.yaml"
    with open(path) as f:
        text = f.read()
    expected = yaml.safe_load(text)
    image = expected["catalogIndex"]["image"]
    registry, repository = image["registry"], image["repository"]
    base = registry_url(registry)

    digest = next((published for name, published in tags(base, repository) if name == tag), None)
    if digest is None:
        fail(f"{tag} is not an active tag of {registry}/{repository}")
    named = anchor(base, repository, digest)
    if named is None:
        fail(f"{tag} serves {digest}, but no fixed tag points at it, "
             "so the registry may garbage-collect it once the tag moves on")

    updated, count = IMAGE_KEYS.subn(
        lambda m: f'{m["head"]}"{tag}"\n{m["middle"]}"{digest}"\n', text)
    image.update(tag=tag, digest=digest)
    if count != 1 or yaml.safe_load(updated) != expected:
        fail(f"could not rewrite only catalogIndex.image tag and digest in {path}")
    if updated != text:
        with open(path, "w") as f:
            f.write(updated)
    print(f"{path} {'pins' if updated != text else 'already pins'} "
          f"{repository}@{digest} ({tag}, kept by {named})")


def check(chart_dir):
    image = read_image(chart_dir)
    registry, repository = image["registry"], image["repository"]
    digest = str(image.get("digest") or "")
    if not DIGEST.fullmatch(digest):
        fail(f"the catalog index is not pinned by digest: {registry}/{repository}:{image.get('tag')}",
             "set catalogIndex.image.digest to sha256:<64 hex digits>, or run "
             "hack/catalog-index-pin.py pin")
    base = registry_url(registry)

    errors = []
    if not serves(base, repository, digest):
        errors.append(f"{registry} does not serve {repository}@{digest}")
    named = anchor(base, repository, digest)
    if named is None:
        errors.append(f"no fixed tag points at {digest}, so the registry may garbage-collect it")
    if errors:
        fail(*errors)
    print(f"chart pins {registry}/{repository}@{digest}, kept by {named}")


def main():
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--chart-dir", default="charts/rhdh")
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    pin_parser = commands.add_parser("pin", parents=[common])
    pin_parser.add_argument("tag", nargs="?")
    commands.add_parser("check", parents=[common])
    args = parser.parse_args()
    if args.command == "pin":
        pin(args.chart_dir, args.tag)
    else:
        check(args.chart_dir)


if __name__ == "__main__":
    main()
