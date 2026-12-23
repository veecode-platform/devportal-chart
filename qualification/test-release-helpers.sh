#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB=${LIB:-$HERE/lib.sh}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

INDEX_REF=$(yq '.catalogIndex.image | .registry + "/" + .repository + "@" + .digest' "$HERE/../charts/rhdh/values.yaml")
INDEX_DIGEST=${INDEX_REF##*@}
[[ $INDEX_DIGEST =~ ^sha256:[a-f0-9]{64}$ ]] || {
  printf 'the chart does not pin the catalog index by digest: %s\n' "$INDEX_REF" >&2
  exit 1
}

mkdir -p "$TMP/bin"
cat > "$TMP/bin/skopeo" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
image_ref=${@: -1}
if [ "$image_ref" != "docker://$INDEX_REF" ]; then
  printf 'unexpected catalog index reference: %s\n' "$image_ref" >&2
  exit 2
fi
if [ "${CATALOG_INDEX_FAIL:-false}" = true ]; then
  printf 'registry lookup unavailable\n' >&2
  exit 1
fi
printf '%s\n' "${INDEX_REF##*@}"
MOCK
chmod +x "$TMP/bin/skopeo"
PATH="$TMP/bin:$PATH"
export PATH TMP INDEX_REF INDEX_DIGEST
ZERO_SHA=$(printf '0%.0s' {1..64})
ONES_SHA=$(printf '1%.0s' {1..64})
export ZERO_SHA ONES_SHA

mkdir -p "$TMP/chart" "$TMP/releases/chart-v1.2.3-rc.4"
cat > "$TMP/chart/Chart.yaml" <<'EOF'
apiVersion: v2
name: devportal
version: 1.2.3-rc.4
EOF
helm package "$TMP/chart" --destination "$TMP/releases/chart-v1.2.3-rc.4" > /dev/null
PACKAGE=devportal-1.2.3-rc.4.tgz
(cd "$TMP/releases/chart-v1.2.3-rc.4" && sha256sum "$PACKAGE" > "$PACKAGE.sha256")

git init -q --bare "$TMP/chart.git"
tree=$(git -C "$TMP/chart.git" hash-object -t tree -w /dev/null)
commit=$(git -C "$TMP/chart.git" -c user.name=test -c user.email=test@example.test commit-tree -m base "$tree")
for v in 0.9.9 1.2.2-rc.1 1.2.2 1.2.3-rc.3 1.2.3-rc.4 1.2.3-rc.10 1.2.3 1.2.4 2.0.0-rc.1; do
  git -C "$TMP/chart.git" update-ref "refs/tags/chart-v$v" "$commit"
done

RELEASES="file://$TMP/releases"
CHART_REPOSITORY="file://$TMP/chart.git"
export RELEASES_INPUT=$RELEASES
export CHART_REPOSITORY_INPUT=$CHART_REPOSITORY
FAILURES=0

run_case() {
  local name=$1 expected_status=$2 output status=0
  CATALOG_INDEX_FAIL=false
  [ "$name" != manifest-unresolvable ] || CATALOG_INDEX_FAIL=true
  export CATALOG_INDEX_FAIL
  if output=$(CASE="$name" LIB="$LIB" RELEASES="$RELEASES" CHART_REPOSITORY="$CHART_REPOSITORY" OUT="$TMP/out-$name" bash -c '
    set -euo pipefail
    source "$LIB"
    if [ "$CASE" = env-overrides ]; then
      [ "$RELEASES" = "$RELEASES_INPUT" ] && [ "$CHART_REPOSITORY" = "$CHART_REPOSITORY_INPUT" ]
      exit
    fi
    RELEASES=$RELEASES_INPUT
    CHART_REPOSITORY=$CHART_REPOSITORY_INPUT
    case "$CASE" in
      fetch-rc) fetch_release 1.2.3-rc.4 "$OUT/rc" ;;
      fetch-malformed) fetch_release 1.2.3-rc.bad "$OUT/malformed" ;;
      fetch-tampered) fetch_release 1.2.3-rc.4 "$OUT/tampered" ;;
      previous-rc) previous_release 1.2.3-rc.4 ;;
      previous-first-rc) previous_release 1.2.3-rc.1 ;;
      previous-final) previous_release 1.2.3 ;;
      previous-none) previous_release 2.0.0-rc.1 ;;
      image-candidate-rc | image-candidate-final)
        helm() { :; }
        HERE=$TMP/checkout/qualification
        dir=$(image_candidate_chart 9.9.9 "sha256:$ONES_SHA" "$OUT/candidate")
        yq ".version" "$dir/Chart.yaml"
        yq ".image.tag + \"@\" + .image.digest" "$dir/values.yaml"
        ;;
      manifest-pinned-index)
        mkdir -p "$OUT"
        write_qualification_manifest \
          "quay.io/veecode/devportal@sha256:$ZERO_SHA" \
          1.2.3-rc.4 \
          "$ONES_SHA" \
          "$INDEX_REF"
        jq -e --arg ref "$INDEX_REF" \
          --arg digest "$INDEX_DIGEST" \
          ".catalog_index_ref == \$ref and .catalog_index_digest == \$digest" \
          "$OUT/qualification-manifest.json" > /dev/null
        ;;
      manifest-unresolvable)
        mkdir -p "$OUT"
        write_qualification_manifest \
          "quay.io/veecode/devportal@sha256:$ZERO_SHA" \
          1.2.3-rc.4 \
          "$ONES_SHA" \
          "$INDEX_REF"
        ;;
    esac
  ' 2>&1); then
    status=0
  else
    status=$?
  fi

  if [ "$status" != "$expected_status" ]; then
    printf 'FAIL %s: exit=%s, expected=%s\n%s\n' "$name" "$status" "$expected_status" "$output" >&2
    FAILURES=$((FAILURES + 1))
    return
  fi

  case "$name" in
    fetch-rc)
      [[ $output == *"$TMP/out-fetch-rc/rc/$PACKAGE" ]] || {
        printf 'FAIL %s: release package path missing from output\n%s\n' "$name" "$output" >&2
        FAILURES=$((FAILURES + 1))
        return
      }
      ;;
    fetch-malformed)
      [[ $output == *"chart version must be"* ]] || {
        printf 'FAIL %s: malformed version was not rejected at input validation\n%s\n' "$name" "$output" >&2
        FAILURES=$((FAILURES + 1))
        return
      }
      ;;
    fetch-tampered)
      [[ $output == *"does not match"* ]] || {
        printf 'FAIL %s: checksum mismatch did not reject the package\n%s\n' "$name" "$output" >&2
        FAILURES=$((FAILURES + 1))
        return
      }
      ;;
    previous-*)
      case $name in
        previous-rc) want=1.2.3-rc.3 ;;
        previous-first-rc) want=1.2.2 ;;
        previous-final) want=1.2.3-rc.10 ;;
        previous-none) want= ;;
      esac
      [[ $output == "$want" ]] || {
        printf 'FAIL %s: got [%s], expected [%s]\n' "$name" "$output" "$want" >&2
        FAILURES=$((FAILURES + 1))
        return
      }
      ;;
    image-candidate-*)
      want=1.2.3-rc.5
      [ "$name" = image-candidate-rc ] || want=1.2.4-rc.0
      [[ $output == "$want"$'\n'"9.9.9@sha256:$ONES_SHA" ]] || {
        printf 'FAIL %s: got [%s], expected version %s with the image under test\n' "$name" "$output" "$want" >&2
        FAILURES=$((FAILURES + 1))
        return
      }
      ;;
    manifest-unresolvable)
      [[ $output == *"could not resolve catalog index tag"* ]] || {
        printf 'FAIL %s: missing catalog-index lookup failure\n%s\n' "$name" "$output" >&2
        FAILURES=$((FAILURES + 1))
        return
      }
      ;;
  esac

  printf 'PASS %s\n' "$name"
}

run_case env-overrides 0
run_case fetch-rc 0
run_case fetch-malformed 1

printf '%s  %s\n' "$(printf '0%.0s' {1..64})" "$PACKAGE" > "$TMP/releases/chart-v1.2.3-rc.4/$PACKAGE.sha256"
run_case fetch-tampered 1

run_case previous-rc 0
run_case previous-first-rc 0
run_case previous-final 0
run_case previous-none 0

mkdir -p "$TMP/checkout/qualification" "$TMP/checkout/charts/rhdh"
printf 'image:\n  tag: 1.2.3\n  digest: sha256:%s\n' "$ZERO_SHA" > "$TMP/checkout/charts/rhdh/values.yaml"
cp "$TMP/chart/Chart.yaml" "$TMP/checkout/charts/rhdh/"
run_case image-candidate-rc 0
yq -i '.version = "1.2.3"' "$TMP/checkout/charts/rhdh/Chart.yaml"
run_case image-candidate-final 0
run_case manifest-pinned-index 0
run_case manifest-unresolvable 1

[ "$FAILURES" -eq 0 ]
