#!/usr/bin/env bash
# lock-check — is main locked, and does the one key that must pass still pass? Started by hand
# (.github/workflows/lock-check.yml). It tries two pushes of an empty commit to main:
#
#   lock-check.sh --own <clone> --key <clone>
#
#   --own   a clone whose origin uses the workflow's own token. GitHub must refuse the push, by a rule.
#   --key   a clone whose origin uses the deploy key of environment `main`, the key that post-merge.yml
#           pushes completed tickets with. The push must work.
#
# stdout: one JSON line for each: {"who", "result": refused|passed|unknown, "main_moved", "detail"}.
# Exit 0: the first was refused and the second passed. 2: the lock is not as it should be. 1: a push
# failed for another reason than a rule (no network, a wrong key), so nothing is known about the lock.
set -euo pipefail
PROG=lock-check
# shellcheck source=factory/bin/lib/common.sh
. "$(dirname "$0")/lib/common.sh"

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }

own="" key=""
while [ $# -gt 0 ]; do
  case "$1" in
    --own) own="${2:-}"; shift ;;
    --key) key="${2:-}"; shift ;;
    -h|--help) usage ;;
    *) warn "unknown argument: $1"; usage ;;
  esac
  shift
done
need git jq
[ -d "$own" ] && [ -d "$key" ] || die "--own and --key each need a clone"
export GIT_AUTHOR_NAME='github-actions[bot]' GIT_AUTHOR_EMAIL='41898282+github-actions[bot]@users.noreply.github.com'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
ERR="$(mktemp)"
trap 'rm -f "$ERR"' EXIT

RESULT=""
try() {  # try <clone> <who>: push one empty commit onto main, set RESULT, print the line
  local clone="$1" who="$2" base new now moved=false detail=""
  git -C "$clone" fetch --quiet --no-tags origin "+refs/heads/main:refs/remotes/origin/main" || die "$who: cannot fetch main"
  base="$(git -C "$clone" rev-parse refs/remotes/origin/main)"
  new="$(git -C "$clone" commit-tree "$base^{tree}" -p "$base" -m "lock-check: an empty commit, pushed with $who")"
  if git -C "$clone" push --quiet origin "$new:refs/heads/main" 2>"$ERR"; then RESULT=passed
  # GitHub's words for a push that a ruleset refuses.
  elif grep -qE 'GH013|rule violations' "$ERR"; then RESULT=refused; detail="$(grep -m1 -E 'GH013|rule violations' "$ERR")"
  else RESULT=unknown; detail="$(tail -n1 "$ERR")"; fi
  now="$(git -C "$clone" ls-remote origin refs/heads/main | cut -f1)" || die "$who: cannot read main after the push"
  [ "$now" = "$base" ] || moved=true
  jq -cn --arg w "$who" --arg r "$RESULT" --argjson m "$moved" --arg d "$detail" '{who: $w, result: $r, main_moved: $m, detail: $d}'
}

try "$own" "the workflow's own token"; first="$RESULT"
try "$key" "the deploy key"; second="$RESULT"
case "$first:$second" in
  refused:passed) echo "lock-check: main is locked, and the deploy key passes" >&2 ;;
  passed:*) refuse "main is NOT locked: the workflow's own token pushed to it" ;;
  *:refused) refuse "the deploy key does not pass the lock: post-merge cannot complete a ticket" ;;
  *) die "a push failed for another reason than a rule (own token: $first, deploy key: $second)" ;;
esac
