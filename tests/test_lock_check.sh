#!/usr/bin/env bash
# lock-check.sh against a bare origin whose update hook refuses as GitHub's ruleset does, offline. Two
# clones push; the hook knows them apart by a variable, as GitHub knows a token from a deploy key.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tests/fakes/lib.sh
. tests/fakes/lib.sh

lc_setup() {
  fakegh_setup
  local c
  for c in own key; do
    git clone -q "$FAKE_GH_GIT" "$WORLD/$c"
    git -C "$WORLD/$c" config core.sshCommand false
  done
  # What each clone may do: pass, rule (a ruleset refuses) or other (some other failure).
  printf '%s\n' '#!/usr/bin/env bash' 'who="$(git log -1 --format=%s "$3")"' \
    'case "$who" in *"own token") w="$LC_OWN" ;; *) w="$LC_KEY" ;; esac' \
    'case "$w" in pass) exit 0 ;; rule) echo "error: GH013: Repository rule violations found for $1." >&2; exit 1 ;; *) echo "out of order" >&2; exit 1 ;; esac' \
    >"$FAKE_GH_GIT/hooks/update"
  chmod +x "$FAKE_GH_GIT/hooks/update"
}
lc() {  # lc <own: pass|rule|other> <key>: sets RC, OUT
  RC=0
  OUT="$(LC_OWN="$1" LC_KEY="$2" "$BIN/lock-check.sh" --own "$WORLD/own" --key "$WORLD/key" 2>"$WORLD/err")" || RC=$?
}
results() { jq -sc 'map([.result, .main_moved])' <<<"$OUT"; }

case_locked() {
  lc_setup
  local before; before="$(fakegh_ref refs/heads/main)"
  lc rule pass
  check "token refused, key through: exit 0" eq "$RC:$(results)" '0:[["refused",false],["passed",true]]'
  check "main is one empty commit further" \
    eq "$(git -C "$FAKE_GH_GIT" rev-parse 'main^'):$(git -C "$FAKE_GH_GIT" diff --stat main^ main)" "$before:"
  check "GitHub's words are in the line" eval 'jq -se ".[0].detail | test(\"GH013\")" <<<"$OUT" >/dev/null'
}
case_not_locked() {
  lc_setup; lc pass pass
  check "the workflow's own token goes through: exit 2" eq "$RC:$(jq -sr '.[0].result' <<<"$OUT")" 2:passed
  check "... and stderr says that main is not locked" grep -q "main is NOT locked" "$WORLD/err"
}
case_key_refused() {
  lc_setup; lc rule rule
  check "the deploy key is refused too: exit 2, main did not move" eq "$RC:$(results)" '2:[["refused",false],["refused",false]]'
}
case_other_failure() {
  lc_setup; lc other pass
  check "a refusal that is no rule is no proof of a lock: exit 1" eq "$RC:$(jq -sr '.[0].result' <<<"$OUT")" 1:unknown
  lc rule other
  check "a key that fails for another reason: exit 1" eq "$RC:$(jq -sr '.[1].result' <<<"$OUT")" 1:unknown
}
case_workflow() {
  local wf=.github/workflows/lock-check.yml
  check "it starts by hand only" eq "$(yq -o=json -I0 '.on | keys' "$wf")" '["workflow_dispatch"]'
  check "its job runs in environment main, and one clone has the deploy key" \
    eq "$(yq -r '.jobs.lock-check | .environment + " " + ([.steps[].with.ssh-key | select(. != null)] | join(","))' "$wf")" 'main ${{ secrets.MAIN_DEPLOY_KEY }}'
  check "no other workflow but post-merge reads the key" \
    eq "$(grep -l MAIN_DEPLOY_KEY .github/workflows/*.yml | xargs -n1 basename | sort | paste -sd ' ')" "lock-check.yml post-merge.yml"
  check "post-merge pushes with it" \
    eq "$(yq -r '.jobs.complete | .environment + " " + ([.steps[].with.ssh-key | select(. != null)] | join(","))' .github/workflows/post-merge.yml)" 'main ${{ secrets.MAIN_DEPLOY_KEY }}'
}

echo "test_lock_check"
for c in locked not-locked key-refused other-failure workflow; do run_case "$c"; done
exit "$FAILED"
