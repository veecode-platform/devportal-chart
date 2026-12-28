#!/usr/bin/env bash
# Usage: os-packages.sh IMAGE_REF, where IMAGE_REF ends in @sha256:<digest>.
# Scans the RPM packages of the image with Grype. It complements run.sh: the Trivy database has no
# Red Hat advisories for RHEL 10, so Trivy reports 0 findings on those packages.
# Writes OUT/grype.json (the full report) and OUT/os-packages-summary.md.
#
#   MODE           report (default) exits 0 whatever the scan finds. block exits 1 on a critical
#                  finding with a fix that no live exception covers, on a finding of any severity
#                  whose exception has expired, and on an exception file that fails
#                  check-ignorefile.sh. High findings go to the summary and do not block.
#   OUT            output directory, default ./scan-out
#   IGNOREFILE     exception file, the one of run.sh by default
#   GRYPE_BIN_DIR  where the pinned Grype download is kept
#   GRYPE_REPORT   evaluate this Grype JSON report of IMAGE_REF instead of scanning
#
# Exit 2 is a usage error. Exit 3 means the image was not assessed, in both modes. That includes a
# Red Hat image on which Grype finds no RPM at all, fixed or not: a database without advisories for
# that release looks the same as a clean image.
set -euo pipefail

GRYPE_VERSION=0.124.0
# From grype_0.124.0_checksums.txt of the v0.124.0 release.
GRYPE_SHA256_LINUX_AMD64=eac3d7bfde660dcf286c32da3e470e1dd957fe5fe31bf4b32967587b35fb28fe
GRYPE_SHA256_LINUX_ARM64=aa47fcf12b17facbb55c7d620ce2eb819e2bc4a2fd3f1b5a67c416532cb5f145

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
mode=${MODE:-report}
out=${OUT:-scan-out}
ignorefile=${IGNOREFILE:-$root/.trivyignore.yaml}

usage_error() {
  echo "os-packages.sh: $*" >&2
  exit 2
}

[[ $# -eq 1 ]] || usage_error "usage: os-packages.sh IMAGE_REF"
image=$1
[[ $image =~ @sha256:[0-9a-f]{64}$ ]] || usage_error "IMAGE_REF must end in @sha256:<64 hex digits>: $image"
[[ $mode == report || $mode == block ]] || usage_error "MODE must be report or block, got: $mode"
[[ -f $ignorefile ]] || usage_error "exception file not found: $ignorefile"
[[ -z ${GRYPE_REPORT:-} || -f ${GRYPE_REPORT:-} ]] || usage_error "GRYPE_REPORT not found: ${GRYPE_REPORT:-}"
command -v jq >/dev/null || usage_error "jq is required"
if [[ -n ${GRYPE_REPORT:-} ]]; then
  jq -e --arg digest "${image##*@}" '[.source.target | .manifestDigest, .repoDigests[]?, .userInput] | any(. != null and endswith($digest))' "$GRYPE_REPORT" >/dev/null 2>&1 ||
    usage_error "GRYPE_REPORT is not a Grype report of $image"
fi

mkdir -p "$out"
report=$out/grype.json
summary=$out/os-packages-summary.md
rm -f "$report" "$summary"

not_assessed() {
  echo "os-packages.sh: not assessed: $*" >&2
  printf '## Operating-system packages\n\n**Not assessed**: %s\n\nImage: `%s`\n' "$*" "$image" >"$summary"
  exit 3
}

find_grype() {
  local dir=${GRYPE_BIN_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/devportal-scan/grype-$GRYPE_VERSION} arch sha tmp
  if [[ ! -x $dir/grype ]]; then
    case "$(uname -s)-$(uname -m)" in
      Linux-x86_64) arch=amd64 sha=$GRYPE_SHA256_LINUX_AMD64 ;;
      Linux-aarch64 | Linux-arm64) arch=arm64 sha=$GRYPE_SHA256_LINUX_ARM64 ;;
      *) return 1 ;;
    esac
    tmp=$(mktemp -d) || return 1
    if ! curl -fsSL --retry 3 -o "$tmp/grype.tar.gz" \
      "https://github.com/anchore/grype/releases/download/v$GRYPE_VERSION/grype_${GRYPE_VERSION}_linux_$arch.tar.gz" ||
      ! echo "$sha  $tmp/grype.tar.gz" | sha256sum -c --status ||
      ! mkdir -p "$dir" ||
      ! tar -xzf "$tmp/grype.tar.gz" -C "$dir" grype; then
      rm -rf "$tmp"
      return 1
    fi
    rm -rf "$tmp"
  fi
  echo "$dir/grype"
}

seconds="not run, the report was supplied with GRYPE_REPORT"
if [[ -n ${GRYPE_REPORT:-} ]]; then
  cp "$GRYPE_REPORT" "$report"
else
  SECONDS=0
  grype=$(find_grype) || not_assessed "could not get Grype $GRYPE_VERSION"
  # Grype fails by itself when its database is more than 5 days old.
  "$grype" "registry:$image" --quiet -o json --file "$report" || not_assessed "Grype exited with an error"
  seconds="$SECONDS s"
fi

jq -e '.distro.name and (.matches | type == "array")' "$report" >/dev/null 2>&1 ||
  not_assessed "Grype wrote no valid report"
rpms=$(jq '[.matches[] | select(.artifact.type == "rpm")] | length' "$report")
[[ $(jq -r .distro.name "$report") != redhat || $rpms -gt 0 ]] ||
  not_assessed "a Red Hat image with no finding on any RPM, fixed or not; check that the Grype database covers this release"

expired_file=$out/expired-ids-os.txt
: >"$expired_file"
ignore_check=PASS
"$here/check-ignorefile.sh" "$ignorefile" "$expired_file" || ignore_check=FAIL
expired=$(jq -Rn '[inputs | select(. != "")]' <"$expired_file")
live=$(
  python3 - "$ignorefile" "$expired_file" <<'PY'
import json
import sys

import yaml

with open(sys.argv[2], encoding="utf-8") as f:
    expired = {line.strip() for line in f}
with open(sys.argv[1], encoding="utf-8") as f:
    doc = yaml.safe_load(f)
entries = (doc.get("vulnerabilities") if isinstance(doc, dict) else None) or []
ids = [e["id"].strip() for e in entries if isinstance(e, dict) and isinstance(e.get("id"), str)]
print(json.dumps([i for i in ids if i not in expired]))
PY
) || live='[]'

# An exception matches the ID of the finding or one of its aliases (RHSA and CVE).
jq_defs=$(
  cat <<'JQ'
def rpms: [.matches[] | select(.artifact.type == "rpm")
  | {id: .vulnerability.id, severity: .vulnerability.severity, fixed: (.vulnerability.fix.state == "fixed"),
     package: .artifact.name, installed: .artifact.version, fix: ((.vulnerability.fix.versions // []) | join(", ")),
     advisory: ([.vulnerability.advisories[]?.id] | join(", ")),
     ids: ([.vulnerability.id] + [.relatedVulnerabilities[]?.id] | unique)}
  | .covered = (.ids | any(. as $i | $live | index($i) != null))
  | .expired = (.ids | any(. as $i | $expired | index($i) != null))];
def blocking: map(select((.severity == "Critical" and .fixed and (.covered | not)) or .expired));
JQ
)
query() { jq -r --argjson live "$live" --argjson expired "$expired" "$jq_defs $1" "$report"; }

blocking=$(query 'rpms | blocking | length')
gate=PASS
[[ $blocking -eq 0 && $ignore_check == PASS ]] || gate=FAIL

{
  echo "## Operating-system packages"
  echo
  echo "- Image: \`$image\`"
  jq -r '"- Base: \(.distro.name) \(.distro.version)", "- Scanner: Grype \(.descriptor.version // "unknown"), database built \(.descriptor.db.status.built // "unknown")"' "$report"
  echo "- Scan time: $seconds"
  echo "- Mode: $mode. Exception file: $ignore_check"
  echo "- Gate: **$gate**, $blocking blocking finding(s)"
  echo
  echo "| Severity | Findings | With a fix | Covered by an exception |"
  echo "| --- | ---: | ---: | ---: |"
  query '["Critical", "High", "Medium", "Low"][] as $s | rpms | map(select(.severity == $s))
    | "| \($s) | \(length) | \(map(select(.fixed)) | length) | \(map(select(.covered)) | length) |"'
  if [[ $blocking -gt 0 ]]; then
    printf '\n| ID | Package | Severity | Installed | Fixed in | Advisory | Why it blocks |\n| --- | --- | --- | --- | --- | --- | --- |\n'
    query 'rpms | blocking | sort_by(.package, .id)[]
      | "| \(.id) | \(.package) | \(.severity) | \(.installed) | \(.fix) | \(.advisory) | \(if .expired then "exception expired" else "critical with a fix" end) |"'
  fi
} >"$summary"
cat "$summary"

[[ $mode == block && $gate == FAIL ]] && exit 1
exit 0
