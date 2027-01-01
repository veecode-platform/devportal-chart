#!/usr/bin/env python3
"""Tests what the chart does with the values of an install.

Installer: the init container that installs the plugins must connect to the same database as the portal, whatever the
name of the Secret in extraEnvFrom or envFromOverride, and must not read anything else from that Secret. The rendered
command runs here in /bin/sh with the environment Kubernetes would build and a `node` that records it.

Menu: the catalog graph page must exist, because the graph cards link to it, and must stay out of the sidebar.

Keys of the 1.x chart: Helm ignores keys it does not know, so the chart must refuse `upstream` and `global.dynamic`.

Usage: hack/test-chart-values.py [chart directory]
"""
import os
import re
import subprocess
import sys
import tempfile

import yaml

CHART = sys.argv[1] if len(sys.argv) > 1 else "charts/rhdh"
PG = {
    "PG_HOST": "db.example.svc",
    "PG_PORT": "5432",
    "PG_USER": "portal",
    "PG_PASSWORD": "a$(PG_HOST)$b \"c'\\ `d`",
    "PG_DATABASE": "portal",
}
OTHER = {name: f"other-{value}" for name, value in PG.items()}
FAILURES = 0


def check(name, ok, detail=""):
    global FAILURES
    FAILURES += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}{'' if ok else f': {detail}'}")


def render(values):
    with tempfile.NamedTemporaryFile("w", suffix=".yaml") as file:
        yaml.safe_dump(values, file)
        file.flush()
        return subprocess.run(["helm", "template", "dp", CHART, "-f", file.name], capture_output=True, text=True)


def installer(values):
    result = render(values)
    if result.returncode:
        sys.exit(f"helm template failed: {result.stderr}")
    for doc in yaml.safe_load_all(result.stdout):
        if doc and doc["kind"] == "Deployment":
            for container in doc["spec"]["template"]["spec"]["initContainers"]:
                if container["name"] == "install-dynamic-plugins":
                    return container
    sys.exit("no install-dynamic-plugins init container")


def pod_environment(container, objects):
    """The order and the rules of the kubelet: envFrom, then env, each in its order; the last one wins."""
    env = {}
    for source in container.get("envFrom", []):
        name = (source.get("secretRef") or source.get("configMapRef"))["name"]
        env.update({source.get("prefix", "") + key: value for key, value in objects[name].items()})
    for entry in container["env"]:
        if "valueFrom" in entry:
            ref = entry["valueFrom"]["secretKeyRef"]
            if ref["name"] not in objects:
                raise LookupError(f"CreateContainerConfigError: secret \"{ref['name']}\" not found")
            env[entry["name"]] = objects[ref["name"]][ref["key"]]
        else:
            env[entry["name"]] = re.sub(r"\$\((\w+)\)", lambda m: env.get(m[1], m[0]), entry.get("value", ""))
    return env


def seen_by_installer(values, objects):
    container = installer(values)
    names = [entry["name"] for entry in container["env"]]
    if len(names) != len(set(names)):
        raise LookupError("a variable appears twice in env")
    with tempfile.TemporaryDirectory() as tmp:
        with open(f"{tmp}/node", "w") as node:
            node.write(f"#!/bin/sh\n/usr/bin/env -0 > {tmp}/seen\nexit 1\n")
        os.chmod(f"{tmp}/node", 0o755)
        env = pod_environment(container, objects) | {"PATH": f"{tmp}:/usr/bin:/bin"}
        subprocess.run(container["command"], env=env, cwd=tmp, check=False)
        with open(f"{tmp}/seen") as seen:
            return dict(line.split("=", 1) for line in seen.read().split("\0") if line)


def check_installer(name, values, objects, want):
    try:
        seen = seen_by_installer(values, objects)
    except LookupError as error:
        check(name, False, error)
        return {}
    got = {key: seen[key] for key in PG if key in seen}
    check(name, got == want, f"got {got}")
    return seen


def secret(name):
    return {"secretRef": {"name": name}}


def old_list(name):
    return {"dynamicPlugins": {"initContainer": {"extraEnv": [
        {"name": key, "valueFrom": {"secretKeyRef": {"name": name, "key": key}}} for key in PG]}}}


check_installer("default Secret", {}, {"veecode-runtime-secrets": PG}, PG)
check_installer("another Secret in extraEnvFrom", {"extraEnvFrom": [secret("mine")]}, {"mine": PG}, PG)
check_installer("two Secrets, the database in the first", {"extraEnvFrom": [secret("mine"), secret("tokens")]},
                {"mine": PG, "tokens": {"GITHUB_TOKEN": "x"}}, PG)
check_installer("two Secrets with the database, the last one wins, as in the portal",
                {"extraEnvFrom": [secret("mine"), secret("last")]}, {"mine": OTHER, "last": PG}, PG)
check_installer("envFromOverride replaces extraEnvFrom",
                {"extraEnvFrom": [secret("mine")], "envFromOverride": [secret("override")]},
                {"mine": OTHER, "override": PG}, PG)
check_installer("a ConfigMap, with a prefix", {"extraEnvFrom": [{"prefix": "PG_", "configMapRef": {"name": "db"}}]},
                {"db": {key[3:]: value for key, value in PG.items()}}, PG)
check_installer("a templated name", {"host": "mine", "extraEnvFrom": [secret("{{ .Values.host }}")]}, {"mine": PG}, PG)
check_installer("the list repeated in initContainer.extraEnv wins", {"extraEnvFrom": [secret("mine")]} | old_list("listed"),
                {"mine": OTHER, "listed": PG}, PG)
check_installer("no source", {"extraEnvFrom": []}, {}, {})
no_port = {key: value for key, value in PG.items() if key != "PG_PORT"}
check_installer("a key the Secret does not have stays unset", {"extraEnvFrom": [secret("mine")]}, {"mine": no_port}, no_port)

extra = {"HTTPS_PROXY": "http://proxy:3128", "NODE_OPTIONS": "--max-old-space-size=9000", "SKIP_INTEGRITY_CHECK": "true"}
seen = check_installer("a Secret with other variables", {"extraEnvFrom": [secret("mine")]}, {"mine": PG | extra}, PG)
check("the installer does not read the other variables", not set(extra) & set(seen), sorted(set(extra) & set(seen)))


def frontend_extensions():
    for doc in yaml.safe_load_all(render({}).stdout):
        if doc and doc["kind"] == "ConfigMap":
            for text in doc.get("data", {}).values():
                config = yaml.safe_load(text) if "extensions:" in text else None
                if isinstance(config, dict) and "extensions" in config.get("app", {}):
                    entries = config["app"]["extensions"]
                    return {k: v for e in entries for k, v in (e.items() if isinstance(e, dict) else [(e, True)])}
    sys.exit("no app.extensions in the rendered chart")


extensions = frontend_extensions()
check("the catalog graph page is on", extensions.get("page:catalog-graph") is True, extensions.get("page:catalog-graph"))
hidden = [(v.get("config") or {}).get("to") for k, v in extensions.items() if k.startswith("sidebar-item:") and isinstance(v, dict)]
check("the catalog graph page is out of the menu", "/catalog-graph" in hidden, hidden)


def check_refused(name, values, key):
    result = render(values)
    message = f'The values have {key}, from'
    check(name, result.returncode != 0 and message in result.stderr, result.stderr.strip()[-300:] or "the chart accepted it")


check_refused("upstream is refused", {"upstream": {"backstage": {"replicas": 1}}}, '"upstream"')
check_refused("an empty upstream is refused", {"upstream": {}}, '"upstream"')
check_refused("global.dynamic is refused", {"global": {"dynamic": {"plugins": []}}}, '"global.dynamic"')
check_refused("both are named", {"upstream": {}, "global": {"dynamic": {}}}, '"upstream" and "global.dynamic"')
check_refused("a StatefulSet refuses them too", {"upstream": {}, "workload": {"kind": "StatefulSet"}}, '"upstream"')
for name, values in {"null keys are accepted": {"upstream": None, "global": {"dynamic": None}},
                     "other keys of global are accepted": {"global": {"host": "example.com"}}}.items():
    result = render(values)
    check(name, result.returncode == 0, result.stderr.strip()[-300:])

print(f"{FAILURES} failure(s)")
sys.exit(bool(FAILURES))
