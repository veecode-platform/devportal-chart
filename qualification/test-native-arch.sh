#!/usr/bin/env bash
# Runs native-arch.sh against a cluster made of canned answers: a native arm64 one must pass, and
# one with an amd64 runner, node, container or image, a registered x86 emulation, or a container
# that was never measured must fail.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

mkdir -p "$TMP/bin"
cat > "$TMP/bin/uname" <<'MOCK'
#!/usr/bin/env bash
echo "$MOCK_RUNNER"
MOCK
cat > "$TMP/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  *"get nodes"*) echo "$MOCK_NODE" ;;
  *"get pods"*) cat <<JSON
{"items":[{"metadata":{"name":"portal"},"status":{
  "initContainerStatuses":[
    {"name":"short","containerID":"containerd://1","state":{"terminated":{}}},
    {"name":"installer","containerID":"containerd://2","state":{"running":{}}}],
  "containerStatuses":[{"name":"backend","state":{"waiting":{}}}]}},
 {"metadata":{"name":"db"},"status":{"containerStatuses":[{"name":"db","containerID":"containerd://3","state":{"running":{}}}]}}]}
JSON
    ;;
  *"exec db"*) echo "$MOCK_DB" ;;
  *exec*) echo aarch64 ;;
esac
MOCK
cat > "$TMP/bin/docker" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  *"images -q") echo one ;;
  *) echo "{\"status\":{\"id\":\"one\"},\"info\":{\"imageSpec\":{\"architecture\":\"$MOCK_IMAGE\"}}}" ;;
esac
MOCK
chmod +x "$TMP/bin/"*

# $1 name, $2 the step that must fail (none, start or verify), $3 text of the failing row,
# $4 the containers verify asks for, then the environment that differs from a native cluster.
check() {
  local name=$1 want=$2 text=$3 required=$4 out=$TMP/$1 failed=none output
  shift 4
  mkdir -p "$out/binfmt"
  echo enabled > "$out/binfmt/status"
  : > "$out/binfmt/register"
  [ "$name" != emulated-by-name ] || echo enabled > "$out/binfmt/qemu-x86_64"
  [ "$name" != emulated-by-magic ] || printf 'enabled\nmagic 7f454c4602010100000000000000000002003e00\n' > "$out/binfmt/box64"
  [ "$name" != other-emulation ] || printf 'enabled\nmagic 7f454c460201010000000000000000000200f300\n' > "$out/binfmt/qemu-riscv64"
  run() {
    env PATH="$TMP/bin:$PATH" BINFMT="$out/binfmt" INTERVAL=0.1 MOCK_RUNNER=aarch64 MOCK_NODE=arm64 MOCK_DB=aarch64 MOCK_IMAGE=arm64 \
      "${overrides[@]}" bash "$HERE/native-arch.sh" "$@" 2>&1
  }
  local overrides=("$@")
  if ! output=$(run start ns "$out"); then
    failed=start
  else
    for _ in $(seq 1 50); do
      [ "$(wc -l < "$out/native-measured.tsv")" -ge 2 ] && break
      sleep 0.1
    done
    # shellcheck disable=SC2086 # $required is a list of names.
    output=$(run verify "$out" $required) || failed=verify
  fi
  if [ "$failed" = "$want" ] && grep -qF "$text" <<< "$output"; then
    echo "PASS $name"
  else
    printf 'FAIL %s: failed at %s, expected %s with "%s"\n%s\n' "$name" "$failed" "$want" "$text" "$output" >&2
    FAILURES=$((FAILURES + 1))
  fi
}

check native none 'could be measured, covered by the images only: 1 short.' "installer db" X=
check other-emulation none 'PASS' "installer db" X=
check amd64-runner start '| x86_64 | FAIL |' "installer db" MOCK_RUNNER=x86_64
check amd64-node start '| amd64 | FAIL |' "installer db" MOCK_NODE=amd64
check emulated-by-name start 'qemu-x86_64; binfmt_misc enabled | FAIL |' "installer db" X=
check emulated-by-magic start 'box64; binfmt_misc enabled | FAIL |' "installer db" X=
check amd64-container verify '| container db | uname -m inside it | x86_64 in 1 instance(s) | FAIL |' "installer db" MOCK_DB=x86_64
check amd64-image verify '0 arm64; other: one | FAIL |' "installer db" MOCK_IMAGE=amd64
check never-measured verify '| container backend | uname -m inside it | never measured | FAIL |' "installer backend" X=

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES case(s) failed." >&2; exit 1; }
