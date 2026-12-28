# Agent Guidelines

This repository is the VeeCode DevPortal Helm chart, a fork of
[redhat-developer/rhdh-chart](https://github.com/redhat-developer/rhdh-chart).
The product chart lives in `charts/rhdh` and is published as `devportal`.
It installs `docker.io/veecode/devportal` and the plugin catalog index
`quay.io/veecode/plugin-catalog-index`, each pinned by digest.

Read [CONTRIBUTING.md](CONTRIBUTING.md) for the change checklist and the release
rules. Read [docs/upstream-drift.md](docs/upstream-drift.md) before editing any
upstream-shaped file, and update its table in the same change. Platform
vocabulary (image, chart, product face, catalog index) lives in
`devportal-planning/CONTEXT.md`.

## Verify a change

```bash
helm dependency build charts/rhdh
for f in charts/rhdh/ci/*-values.yaml; do helm template t charts/rhdh -f "$f" > /dev/null; done
python3 hack/check-image-pin.py charts/rhdh
python3 hack/catalog-index-pin.py check
python3 hack/test-catalog-index-pin.py
python3 hack/test-chart-values.py
pre-commit run --all-files   # needs helm-docs; regenerates README.md and values.schema.json
ct lint --config ct-lint.yaml --target-branch main
```

The qualification of this branch installs `charts/rhdh`; `bash qualification/test-scope.sh` and
`bash qualification/test-release-helpers.sh` test its scripts without a cluster. `test.yaml` and the
sync sections of CONTRIBUTING.md still describe the 3.x chart (`charts/backstage`), which left the
branch.

## Invariants

- `appVersion` equals `image.tag`, and `image.digest` is the
  digest the registry serves for that tag. The digest wins over the tag at
  install time. `hack/check-image-pin.py` enforces both.
- `catalogIndex.image.digest` pins the plugin catalog index. The registry must serve
  that digest, and a tag that nothing re-points must hold it: the product version
  (`4.0.0-rc.1`, `4.0.0`) or `bs_<version>_<timestamp>`. `hack/catalog-index-pin.py
  check` enforces both.
- Templates stay equal to Red Hat's `charts/rhdh`, except for the edits listed at the top of
  `docs/upstream-drift.md`. Besides those, only `values.yaml`, `Chart.yaml`, `files/veecode`,
  `templates/_veecode.tpl` and the notice in the README are ours.
- `dynamicPlugins.includes` keeps `dynamic-plugins.default.yaml`, the pointer the
  installer swaps for the catalog index, which enables the factory plugins.
- Every chart change bumps `version`, and a merged version is released right
  away with its `chart-v<version>` tag.

## Release path

Every chart release re-pins the catalog index first:
`python3 hack/catalog-index-pin.py pin` rewrites `catalogIndex.image` to the
digest of the index tag with the chart version.

A `chart-v<version>` tag runs `publish-chart-release.yml`, which creates the
GitHub Release. `veecode-platform/next-charts` then imports it with
`ingest-devportal-chart`, and `veecode-platform/devportal-local` opens its pin
pull request from the newest tag once a day.
