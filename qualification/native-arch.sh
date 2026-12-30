#!/usr/bin/env bash
# Proves that an arm64 run is native: the runner, the node and the containers are arm64, and the
# kernel has no emulation of x86 registered.
#
#   native-arch.sh start NAMESPACE OUT
#   native-arch.sh verify OUT CONTAINER...
#
# start checks the runner and the node, then watches NAMESPACE in the background, because the
# plugin installer is an init container and is gone when the tests end. The watcher runs `uname -m`
# inside each running container, once per container instance.
# verify stops the watcher, writes OUT/native-architecture.md, and fails when something is not
# arm64 or when a CONTAINER, by name, was never measured. A container that ended before the watcher
# reached it is listed, and only the architecture of its image vouches for it.
set -euo pipefail

NODE=${KIND_NODE:-qualification-control-plane}
BINFMT=${BINFMT:-/proc/sys/fs/binfmt_misc}
INTERVAL=${INTERVAL:-2}

x86_emulation() {
  local entry
  for entry in "$BINFMT"/*; do
    case ${entry##*/} in register | status | '*') continue ;; esac
    # e_machine, 18 bytes into the ELF header, is 0x3e for x86-64 and 0x03 for i386.
    if [[ ${entry##*/} =~ (x86|i[3-6]86|amd64) ]] || grep -qiE '^magic 7f454c46.{28}(3e|03)00' "$entry"; then
      echo "${entry##*/}"
    fi
  done
}

mount_binfmt() {
  [ -e "$BINFMT/status" ] || sudo mount -t binfmt_misc binfmt_misc "$BINFMT" 2> /dev/null || true
}

binfmt_state() {
  if [ -e "$BINFMT/status" ]; then echo "binfmt_misc $(cat "$BINFMT/status")"; else echo "binfmt_misc not available"; fi
}

node_architecture() { kubectl get nodes -o jsonpath='{range .items[*]}{.status.nodeInfo.architecture}{"\n"}{end}' | sort -u | paste -sd ' ' -; }

containers() {
  kubectl -n "$1" get pods -o json | jq -r '.items[] | .metadata.name as $pod |
    ((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[] |
    select((.containerID // "") != "") |
    [.containerID, $pod, .name, (if .state.running then "running" else "ended" end)] | @tsv'
}

watch_containers() {
  local ns=$1 out=$2 id pod name state arch
  while true; do
    while IFS=$'\t' read -r id pod name state; do
      grep -qF "$id" "$out/native-seen.tsv" || printf '%s\t%s\t%s\n' "$id" "$pod" "$name" >> "$out/native-seen.tsv"
      [ "$state" = running ] || continue
      ! grep -qF "$id" "$out/native-measured.tsv" || continue
      arch=$(timeout 10 kubectl -n "$ns" exec "$pod" -c "$name" -- uname -m < /dev/null 2>> "$out/native-watch.log") || continue
      printf '%s\t%s\t%s\t%s\n' "$id" "$pod" "$name" "$arch" >> "$out/native-measured.tsv"
    done < <(containers "$ns" 2>> "$out/native-watch.log")
    sleep "$INTERVAL"
  done
}

node_images() {
  local id
  for id in $(docker exec "$NODE" crictl images -q | sort -u); do
    docker exec "$NODE" crictl inspecti "$id" |
      jq -r '[(.info.imageSpec.architecture // "unknown"), (.status.repoTags[0] // .status.repoDigests[0] // .status.id)] | @tsv'
  done
}

STATUS=0
row() {
  local result=PASS
  [ "$4" = 0 ] || { result=FAIL; STATUS=1; }
  printf '| %s | %s | %s | %s |\n' "$1" "$2" "$3" "$result"
}
is() { if [ "$1" = "$2" ]; then echo 0; else echo 1; fi; }

host_rows() {
  local runner node emulation
  runner=$(uname -m)
  node=$(node_architecture)
  emulation=$(x86_emulation | paste -sd ' ' -)
  row "runner" "uname -m" "$runner" "$(is "$runner" aarch64)"
  row "node" "nodeInfo.architecture" "$node" "$(is "$node" arm64)"
  row "kernel" "no x86 emulation registered" "${emulation:-none}; $(binfmt_state)" "$(is "$emulation" "")"
}

start() {
  local ns=$1 out=$2
  mkdir -p "$out"
  : > "$out/native-seen.tsv"
  : > "$out/native-measured.tsv"
  mount_binfmt
  host_rows
  [ "$STATUS" = 0 ] || { echo "::error::This is not a native arm64 machine."; exit 1; }
  watch_containers "$ns" "$out" > /dev/null 2>&1 &
  echo $! > "$out/native-watch.pid"
}

container_rows() {
  local out=$1 name rows other images
  shift
  while read -r name; do
    rows=$(awk -F'\t' -v n="$name" '$3 == n' "$out/native-measured.tsv")
    other=$(awk -F'\t' '$4 != "aarch64"' <<< "$rows" | grep -c . || true)
    row "container $name" "uname -m inside it" "$(cut -f4 <<< "$rows" | sort | uniq -c | awk '{print $2 " in " $1 " instance(s)"}' | paste -sd ';' -)" "$(is "$other" 0)"
  done < <(cut -f3 "$out/native-measured.tsv" | sort -u)
  for name in "$@"; do
    cut -f3 "$out/native-measured.tsv" | grep -qxF "$name" || row "container $name" "uname -m inside it" "never measured" 1
  done
  images=$(node_images) || images=
  printf '%s\n' "$images" > "$out/native-images.tsv"
  other=$(awk -F'\t' '$1 != "arm64"' <<< "$images" | cut -f2 | paste -sd ' ' -)
  row "images of the node" "architecture of each image" "$(grep -c '^arm64' <<< "$images" || true) arm64${other:+; other: $other}" \
    "$([ -n "$images" ] && [ -z "$other" ] && echo 0 || echo 1)"
}

verify() {
  local out=$1 ended
  shift
  kill "$(cat "$out/native-watch.pid")" 2> /dev/null || echo "::warning::The watcher had already stopped."
  {
    printf '## Native arm64\n\n| Where | Check | Seen | Result |\n|---|---|---|---|\n'
    host_rows
    container_rows "$out" "$@"
    ended=$(awk -F'\t' 'NR == FNR { m[$1] = 1; next } !($1 in m) { print $3 }' "$out/native-measured.tsv" "$out/native-seen.tsv" | sort | uniq -c | awk '{print $1 " " $2}' | paste -sd ',' -)
    printf '\nEnded before they could be measured, covered by the images only: %s.\n' "${ended:-none}"
  } > "$out/native-architecture.md"
  cat "$out/native-architecture.md"
  return "$STATUS"
}

command=$1
shift
case $command in
  start | verify) "$command" "$@" ;;
  *) echo "usage: native-arch.sh start NAMESPACE OUT | verify OUT CONTAINER..." >&2; exit 2 ;;
esac
