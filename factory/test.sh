#!/usr/bin/env bash
# `make test`: the gate that fits the change (ADR-0008). Exit 0 only if what ran passed.
#
#   test.sh          decide from the changed paths, say what was decided, run it
#   test.sh --plan   say it and run nothing
#
#   slug <name>   every changed path lies in workshop/<name>/ or is workshop/INDEX.md:
#                 run workshop/<name>/test.sh
#   store         every changed path lies in .adlc/tickets/ or is .adlc/manifest.jsonl: run the store's
#                 own tests (the CI job `desk` checks the rest of a desk pull request)
#   full <why>    anything else, and whenever this script cannot tell: every tests/*.sh, offline, no keys
#
# Where the changed paths come from:
#   1. /run/factory/changed-paths, when it is there. fleet's room for tests shows no git (its .git names a
#      folder outside the room), so the bwrap shim writes this list on the host, from the node's clone, and
#      mounts it read-only. A list that is not well-formed is a doubt: full.
#   2. else git: the merge base of HEAD with $GATE_BASE (CI names it), with origin/main, or in fleet's mirror
#      with its branch `base`, against what lies on the disk, files that git does not track included.
# Never from a file that a build could have written: none in the worktree is believed.
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."

LIST="${FACTORY_CHANGED_LIST:-/run/factory/changed-paths}"   # the variable is for tests
STORE_TESTS=(tests/test_ticket_check.sh tests/test_desk_gates.sh tests/test_layout.sh)
PATHS=()   # "<mode> <path>"; mode 000000 = the path is gone

from_list() {  # the file's shape: factory/bin/lib/bwrap-shim, changed_list
  local head last line n=0
  [ -f "$LIST" ] && [ -r "$LIST" ] || return 1
  mapfile -t PATHS <"$LIST"
  n=${#PATHS[@]}
  [ "$n" -ge 2 ] || return 1
  head="${PATHS[0]}" last="${PATHS[$((n - 1))]}"
  [[ "$head" =~ ^factory-changed-paths\ 1\ [0-9a-f]{40}\ [0-9a-f]{40}$ ]] && [ "$last" = "end $((n - 2))" ] || return 1
  PATHS=("${PATHS[@]:1:$((n - 2))}")
  for line in ${PATHS[@]+"${PATHS[@]}"}; do [[ "$line" =~ ^[0-7]{6}\ .+$ ]] || return 1; done
}

from_git() {
  local top ref base mb meta p raw
  command -v git >/dev/null || return 1
  top="$(git rev-parse --show-toplevel 2>&1)" && [ "$top" = "$(pwd -P)" ] || return 1
  ref="${GATE_BASE:-refs/remotes/origin/main}"
  # fleet's mirror, where a model builds: no remote at all, and the commit it started from is the branch `base`.
  if [ -z "${GATE_BASE:-}" ] && [ -z "$(git remote)" ] && ! git rev-parse -q --verify "$ref" >/dev/null; then ref=refs/heads/base; fi
  base="$(git rev-parse -q --verify "$ref^{commit}" 2>&1)" || return 1
  mb="$(git merge-base "$base" HEAD 2>&1)" || return 1
  raw="$(mktemp)" || return 1
  if ! git diff --raw -z --no-renames --no-ext-diff --no-textconv --abbrev=40 "$mb" >"$raw"; then rm -f "$raw"; return 1; fi
  while IFS= read -r -d '' meta && IFS= read -r -d '' p; do
    meta="${meta#* }"                # ":<old mode> <new mode> <old sha> <new sha> <status>"
    PATHS+=("${meta%% *} $p")
  done <"$raw"
  if ! git ls-files -z --others --exclude-standard >"$raw"; then rm -f "$raw"; return 1; fi
  while IFS= read -r -d '' p; do
    [ -z "${GATE_BASE:-}" ] || [ "$p" != .base/ ] || continue   # gates.yml's second checkout, the base's
    if [ -L "$p" ]; then PATHS+=("120000 $p"); elif [ -f "$p" ]; then PATHS+=("100644 $p"); else PATHS+=("040000 $p"); fi
  done <"$raw"
  rm -f "$raw"
}

plan() {
  local entry mode p slug="" store=0 index=0 s
  if [ -e "$LIST" ] || [ -L "$LIST" ]; then from_list || { echo "full the list of changed paths is not well-formed"; return; }
  else from_git || { echo "full no base to compare with"; return; }; fi
  [ "${#PATHS[@]}" -gt 0 ] || { echo "full no path changed"; return; }
  for entry in "${PATHS[@]}"; do
    mode="${entry%% *}" p="${entry#* }"
    case "$mode" in 100644|100755|000000) ;; *) echo "full not an ordinary file (mode $mode)"; return ;; esac
    if [[ ! "$p" =~ ^[\ -~]+$ ]] || [[ "/$p/" == *//* || "/$p/" == */./* || "/$p/" == */../* ]]; then
      echo "full a path that cannot be read safely"; return
    fi
    if [ "$p" = workshop/INDEX.md ]; then
      [ "$mode" = 100644 ] || { echo "full workshop/INDEX.md is gone or has another mode"; return; }
      index=1
    elif [[ "$p" =~ ^workshop/([a-z0-9-]{3,30})/.+$ ]]; then
      s="${BASH_REMATCH[1]}"
      [ -z "$slug" ] || [ "$slug" = "$s" ] || { echo "full two folders of workshop/"; return; }
      slug="$s"
    elif [[ "$p" == .adlc/tickets/?* ]] || [ "$p" = .adlc/manifest.jsonl ]; then store=1
    else echo "full $p"; return; fi
  done
  if [ "$store" = 1 ]; then
    [ -z "$slug" ] && [ "$index" = 0 ] || { echo "full the store and workshop/ in one change"; return; }
    echo store; return
  fi
  [ -n "$slug" ] || { echo "full workshop/INDEX.md alone"; return; }
  # What lies on the disk counts too, not only what changed: a link could lead the test elsewhere.
  if [ -L workshop ] || [ -L "workshop/$slug" ]; then echo "full a symlink"; return; fi
  [ -f "workshop/$slug/test.sh" ] || { echo "full workshop/$slug/test.sh is not there"; return; }
  s="$(find "workshop/$slug" ! -type f ! -type d)" && [ -z "$s" ] || { echo "full a symlink"; return; }
  echo "slug $slug"
}

PLAN="$(plan)"
echo "gate: $PLAN"
case "${1:-}" in
  "") ;;
  --plan) exit 0 ;;
  *) echo "usage: test.sh [--plan]" >&2; exit 1 ;;
esac

case "$PLAN" in
  "slug "*) t=("workshop/${PLAN#slug }/test.sh") ;;
  store) t=("${STORE_TESTS[@]}") ;;
  *) t=(tests/*.sh) ;;
esac
[ -f "${t[0]}" ] || { echo "no tests found" >&2; exit 1; }
fail=0
for f in "${t[@]}"; do
  if bash "$f"; then printf 'PASS %s\n' "$f"; else printf 'FAIL %s\n' "$f"; fail=1; fi
done
exit "$fail"
