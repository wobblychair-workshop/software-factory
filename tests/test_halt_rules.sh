#!/usr/bin/env bash
# T2 acceptance 2 and T13 (step-2 ruling Q2): apply-branch-protection.sh against the fake gh,
# offline. Dry run prints every gh api call built from factory/policy/branch-protection.json and
# sends no write; --apply sends them; a second --apply sends nothing. Every rule on main is a rule
# of ruleset `main`; classic protection is empty, and one found on GitHub is deleted. Plus the
# fake's own protection/ruleset semantics.
# TB10 (ticket T29) adds: the policy requires the bare gates.yml job ids with integration_id 15368, and
# --check (I18) proves the set equals the jobs that report on both paths, failing on a missing, extra or
# needs-unrequired job; merge_queue is sent only on an organization-owned repo; --bootstrap creates the
# nodes and flaky-history orphan branches and environment `main`; every job reading FACTORY_APP_KEY runs
# in environment `main`, and every remote action is pinned by commit sha with its tag in a comment.
set -euo pipefail
# shellcheck source=tests/fakes/lib.sh
. "$(dirname "$0")/fakes/lib.sh"

# Most cases run on the simulation's policy, which has every kind of rule. Main's own file says what
# GitHub really holds (ADR-0011); the case main-says-what-github-holds reads it.
MAIN_POLICY="$REPO_ROOT/factory/policy/branch-protection.json"
NOTE="$REPO_ROOT/tests/sim/desk/factory/policy/branch-protection.json"
ANSWER="$REPO_ROOT/tests/fixtures/github-rules-answer.json"
SHARED_GH="$REPO_ROOT/tests/fakes/gh"
POLICY="$NOTE"
GATES="$REPO_ROOT/.github/workflows/gates.yml"
unset FAKE_GH_OWNER_TYPE  # the fake's default (User) unless a case says otherwise
WRITES='.[0] == "api" and (index("PUT") or index("POST") or index("PATCH") or index("DELETE"))'
abp() {  # abp <args>: sets RC, OUT, ERR; runs on $POLICY unless the args name another --policy (the last wins)
  RC=0
  OUT="$("$BIN/apply-branch-protection.sh" --policy "$POLICY" "$@" 2>"$WORLD/err")" || RC=$?
  # shellcheck disable=SC2034  # ERR is read inside the eval strings passed to check
  ERR="$(command cat "$WORLD/err")"
}

# ---------------------------------------------------------------------------------------------
case_fake_gh_settings() {
  fakegh_setup
  local rc out
  rc=0; gh api repos/test/repo/branches/main/protection >/dev/null 2>"$WORLD/err" || rc=$?
  check "unprotected branch: 404 Branch not protected" eq "$rc:$(command cat "$WORLD/err")" "1:gh: Branch not protected (HTTP 404)"
  rc=0; gh api repos/test/repo/branches/nope/protection >/dev/null 2>"$WORLD/err" || rc=$?
  check "missing branch: 404 Branch not found" eq "$rc:$(command cat "$WORLD/err")" "1:gh: Branch not found (HTTP 404)"
  rc=0; echo '{"enforce_admins":true}' | gh api -X PUT repos/test/repo/branches/main/protection --input - >/dev/null 2>&1 || rc=$?
  check "PUT protection without the four required keys is 422 and stores nothing" \
    eq "$rc:$(jq -c .protection "$FAKE_GH_SETTINGS")" "1:{}"
  echo '{"required_status_checks":{"strict":true,"contexts":["a"]},"enforce_admins":true,"required_pull_request_reviews":null,"restrictions":null,"allow_deletions":false}' |
    gh api -X PUT repos/test/repo/branches/main/protection --input - >/dev/null
  out="$(gh api repos/test/repo/branches/main/protection)"
  check "GET protection answers GitHub's shape: wrapped booleans, checks[], absent nulls" \
    eq "$(jq -c '[.enforce_admins.enabled, .allow_deletions.enabled, .lock_branch.enabled, .required_status_checks.checks[0].context,
                  has("required_pull_request_reviews"), has("restrictions")]' <<<"$out")" '[true,false,false,"a",false,false]'
  rc=0; out="$(gh api -X DELETE repos/test/repo/branches/main/protection 2>&1)" || rc=$?
  check "DELETE protection: 204, no output, gone from the store" eq "$rc:$out:$(jq -c .protection "$FAKE_GH_SETTINGS")" "0::{}"
  rc=0; gh api -X DELETE repos/test/repo/branches/main/protection >/dev/null 2>"$WORLD/err" || rc=$?
  check "DELETE protection of an unprotected branch: 404 Branch not protected" \
    eq "$rc:$(command cat "$WORLD/err")" "1:gh: Branch not protected (HTTP 404)"

  check "no rulesets yet" eq "$(gh api 'repos/test/repo/rulesets?includes_parents=false')" "[]"
  out="$(echo '{"name":"r1","target":"branch","enforcement":"active","rules":[{"type":"pull_request","parameters":{"required_approving_review_count":1}}]}' |
         gh api -X POST repos/test/repo/rulesets --input -)"
  check "POST ruleset returns an id and server defaults" \
    eq "$(jq -c '[.id, .source_type, .bypass_actors, .rules[0].parameters.allowed_merge_methods]' <<<"$out")" \
       '[1,"Repository",[],["merge","squash","rebase"]]'
  rc=0; echo '{"name":"r1","rules":[]}' | gh api -X POST repos/test/repo/rulesets --input - >/dev/null 2>"$WORLD/err" || rc=$?
  check "POST of a duplicate name is 422" eq "$rc:$(command cat "$WORLD/err")" "1:gh: Validation Failed: Name must be unique (HTTP 422)"
  rc=0; echo '{"name":"r2","rules":[{"type":"halt_on_deletion"}]}' | gh api -X POST repos/test/repo/rulesets --input - >/dev/null 2>&1 || rc=$?
  check "POST of an unknown rule type is 422" eq "$rc:$(jq '.rulesets | length' "$FAKE_GH_SETTINGS")" "1:1"
  check "the list has summaries without rules (callers GET by id)" \
    eq "$(gh api repos/test/repo/rulesets | jq -c '[.[0].id, .[0].name, (.[0] | has("rules"))]')" '[1,"r1",false]'
  echo '{"enforcement":"disabled"}' | gh api -X PUT repos/test/repo/rulesets/1 --input - >/dev/null
  check "PUT ruleset updates the named fields only" \
    eq "$(gh api repos/test/repo/rulesets/1 | jq -c '[.enforcement, .name, (.rules | length)]')" '["disabled","r1",1]'
  rc=0; gh api repos/test/repo/rulesets/9 >/dev/null 2>&1 || rc=$?
  check "GET of a missing ruleset is 404" eq "$rc" 1

  jq '.pulls = [{number: 1, headRefName: "a", headRefOid: "s1", state: "MERGED", createdAt: "2026-12-01T00:00:00Z", mergedAt: "2026-12-04T00:00:00Z", updatedAt: "2026-12-04T00:00:00Z",
                 checkRuns: [{name: "x", app: {id: 15368}}]},
                {number: 2, headRefName: "b", headRefOid: "s2", state: "CLOSED", createdAt: "2026-12-02T00:00:00Z"},
                {number: 3, headRefName: "c", headRefOid: "s3", baseRefName: "other", state: "CLOSED", createdAt: "2026-12-03T00:00:00Z"},
                {number: 4, headRefName: "d", headRefOid: "s4", state: "OPEN", createdAt: "2026-12-05T00:00:00Z"}]' "$FAKE_GH_ISSUES" >"$WORLD/p.json"
  command mv "$WORLD/p.json" "$FAKE_GH_ISSUES"
  check "GET pulls lists the open ones" eq "$(gh api repos/test/repo/pulls --jq '[.[].number] | tostring')" "[4]"
  check "GET pulls?state=closed&base=main&sort=updated: the last change first, merged_at null for one that was only closed" \
    eq "$(gh api 'repos/test/repo/pulls?state=closed&base=main&sort=updated&direction=desc&per_page=30' --jq '[.[] | [.number, .merged_at, .head.sha]] | tostring')" \
       '[[1,"2026-12-04T00:00:00Z","s1"],[2,null,"s2"]]'
  check "GET commits/<sha>/check-runs answers the runs of that head" \
    eq "$(gh api 'repos/test/repo/commits/s1/check-runs?per_page=100' --jq '[.total_count, .check_runs[0].name] | tostring')" '[1,"x"]'
  rc=0; gh api repos/test/repo/commits/nope/check-runs >/dev/null 2>"$WORLD/err" || rc=$?
  check "check runs of an unknown commit: 422" eq "$rc:$(command cat "$WORLD/err")" "1:gh: No commit found for SHA: nope (HTTP 422)"
}

# Classic protection as the step-1 policy held it (before ruling Q2): what a repo that applied it has.
OLD_CLASSIC='{"required_status_checks":{"strict":true,"contexts":["gates / build-test","gates / scope"]},"enforce_admins":true,
  "required_pull_request_reviews":{"dismiss_stale_reviews":true,"require_code_owner_reviews":true,"required_approving_review_count":1},
  "restrictions":null,"allow_force_pushes":false,"allow_deletions":false}'
seed_classic() { jq -c . <<<"$OLD_CLASSIC" | gh api -X PUT repos/test/repo/branches/main/protection --input - >/dev/null; }
body_of() {  # body_of <METHOD path-prefix>: the JSON body of the printed command
  grep "^gh api -X $1" <<<"$OUT" | sed "s/.*<<< '//; s/'\$//"
}

case_dry_run_prints_calls() {
  fakegh_setup
  abp
  check "dry run: exit 0" eq "$RC" 0
  check "dry run sends no write" eq "$(fakegh_calls "$WRITES")" 0
  check "dry run: settings untouched" eq "$(jq -c '[.protection, .rulesets]' "$FAKE_GH_SETTINGS")" '[{},[]]'
  check "no classic protection on GitHub and none in the policy: no protection call printed" \
    eq "$(grep -c '^gh api -X [A-Z]* repos/test/repo/branches/main/protection' <<<"$OUT" || true)" 0
  check "... but the check is reported as a noop" \
    eval 'grep -qx "# noop: no classic branch protection on main (already matches; not sent)" <<<"$OUT"'
  check "prints one POST per policy ruleset" \
    eq "$(grep -c '^gh api -X POST repos/test/repo/rulesets --input - <<< ' <<<"$OUT")" "$(jq '.rulesets | length' "$POLICY")"
  local rs; rs="$(body_of 'POST repos/test/repo/rulesets')"
  check "the POST is ruleset main, on refs/heads/main, active" \
    eq "$(jq -c '[.name, .target, .enforcement, .conditions.ref_name.include]' <<<"$rs")" '["main","branch","active",["refs/heads/main"]]'
  check "it carries the moved rules: deletion, non_fast_forward, pull_request, required_status_checks (no merge queue on a user-owned repo)" \
    eq "$(jq -c '[.rules[].type]' <<<"$rs")" '["deletion","non_fast_forward","pull_request","required_status_checks"]'
  check "pull_request: no approval count, code-owner review, stale reviews dismissed, last push approved, merge commits only" \
    eq "$(jq -c '.rules[] | select(.type == "pull_request") | .parameters
                 | [.required_approving_review_count, .require_code_owner_review, .dismiss_stale_reviews_on_push,
                    .require_last_push_approval, .allowed_merge_methods]' <<<"$rs")" '[0,true,true,true,["merge"]]'
  # I18: the required set is --check's idea of the gates.yml jobs that report on both paths, and --check
  # holds on this policy, so the list cannot drift from gates.yml unnoticed.
  local i18; i18="$("$BIN/apply-branch-protection.sh" --check --policy "$POLICY" 2>/dev/null)"
  check "--check holds on the policy under test" eq "$(jq -r .result <<<"$i18")" pass
  check "required_status_checks: the bare gates.yml job ids that report on both paths, strict" \
    eq "$(jq -c '.rules[] | select(.type == "required_status_checks") | .parameters
                 | [.strict_required_status_checks_policy, ([.required_status_checks[].context] | sort)]' <<<"$rs")" \
       "$(jq -c '[true, (.both_paths | sort)]' <<<"$i18")"
  check "... each from GitHub Actions (integration_id 15368)" \
    eq "$(jq -c '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].integration_id] | unique' <<<"$rs")" '[15368]'
  check "no bypass actor (admins included)" eq "$(jq -c .bypass_actors <<<"$rs")" '[]'
  check "no _comment or _halt key is sent" eq "$(jq '[.. | objects | keys[] | select(startswith("_"))] | length' <<<"$rs")" 0
  check "names the rule GitHub cannot express, and its ADR" \
    eval 'grep -q "^# NOT EXPRESSIBLE.*factory/HALT.*docs/adr/0004-halt-two-person-rule.md" <<<"$OUT"'
  # The printed lines are the real commands: run them through a shell and the fake ends up equal to
  # what --apply makes.
  grep '^gh api ' <<<"$OUT" | bash >/dev/null
  check "the printed commands, run by hand, leave classic protection empty" eq "$(jq -c '.protection' "$FAKE_GH_SETTINGS")" '{}'
  check "... and create the rulesets (without _ keys, without the merge queue)" \
    eq "$(jq -c '[.rulesets[] | del(.id)]' "$FAKE_GH_SETTINGS")" \
       "$(jq -c '[.rulesets[] | walk(if type == "object" then with_entries(select(.key | startswith("_") | not)) else . end)
                 | .rules |= map(select(.type != "merge_queue"))]' "$POLICY")"
  abp
  check "after the printed commands ran, the plan is all noop" eq "$(grep -c '^gh api ' <<<"$OUT" || true)" 0

  fakegh_setup
  abp --json
  check "--json lists every call with action, method, path and body" \
    eq "$(jq -c '[.mode, [.calls[] | [.action, .method, .path]]]' <<<"$OUT")" \
       '["dry-run",[["noop","DELETE","repos/test/repo/branches/main/protection"],["create","POST","repos/test/repo/rulesets"]]]'
  abp --apply --json
  check "--apply: exit 0, every write ok" eq "$RC:$(jq -c '[.results[].result]' <<<"$OUT")" '0:["ok"]'
  check "--apply sent exactly the planned writes" eq "$(fakegh_calls "$WRITES")" 1
  check "GitHub holds no classic protection" eq "$(jq -c '.protection' "$FAKE_GH_SETTINGS")" '{}'
  : >"$FAKE_GH_LOG"
  abp --apply --json
  check "idempotent: a second --apply sends no write" eq "$RC:$(fakegh_calls "$WRITES")" "0:0"
  check "idempotent: every call is a noop" eq "$(jq -c '[.calls[].action] | unique' <<<"$OUT")" '["noop"]'
  abp --apply
  check "plain output says 0 writes on the noop run" eval 'grep -q "^# applied 0 of 0 write(s)" <<<"$OUT"'
}

# Ruling Q2 on a repo that already has classic protection: it is deleted, its rules land in the ruleset.
case_classic_protection_removed() {
  fakegh_setup
  seed_classic
  : >"$FAKE_GH_LOG"
  abp
  check "dry run: prints the DELETE of the classic protection (no body)" \
    eq "$(grep -c '^gh api -X DELETE repos/test/repo/branches/main/protection$' <<<"$OUT")" 1
  check "dry run: and sends nothing" eq "$(fakegh_calls "$WRITES"):$(jq -c '.protection | keys' "$FAKE_GH_SETTINGS")" '0:["main"]'
  abp --apply --json
  check "--apply: DELETE then POST, both ok" \
    eq "$RC:$(jq -c '[.results[] | [.method, .result]]' <<<"$OUT")" '0:[["DELETE","ok"],["POST","ok"]]'
  local rc=0; gh api repos/test/repo/branches/main/protection >/dev/null 2>&1 || rc=$?
  check "GET protection is now 404 Branch not protected" eq "$rc" 1
  : >"$FAKE_GH_LOG"
  abp --apply --json
  check "a second --apply sends nothing" eq "$RC:$(fakegh_calls "$WRITES")" "0:0"
}

case_drift_is_corrected() {
  fakegh_setup
  abp --apply
  # Someone puts classic protection back by hand and disables the ruleset.
  seed_classic
  echo '{"enforcement":"disabled"}' | gh api -X PUT repos/test/repo/rulesets/1 --input - >/dev/null
  : >"$FAKE_GH_LOG"
  abp --json
  check "drift is planned: classic protection deleted, the ruleset updated by id" \
    eq "$(jq -c '[.calls[] | [.action, .method, .path]]' <<<"$OUT")" \
       '[["delete","DELETE","repos/test/repo/branches/main/protection"],["update","PUT","repos/test/repo/rulesets/1"]]'
  abp --apply --json
  check "--apply restores the policy" \
    eq "$(jq -c '[.protection, .rulesets[0].enforcement]' "$FAKE_GH_SETTINGS")" '[{},"active"]'
  check "no ruleset was created twice" eq "$(jq '.rulesets | length' "$FAKE_GH_SETTINGS")" 1
  # Someone drops the code-owner review inside the ruleset.
  local tmp; tmp="$(mktemp)"
  jq '(.rulesets[0].rules[] | select(.type == "pull_request") | .parameters.require_code_owner_review) = false' "$FAKE_GH_SETTINGS" >"$tmp"
  mv "$tmp" "$FAKE_GH_SETTINGS"
  abp --json
  check "a loosened rule parameter is drift" eq "$(jq -c '[.calls[].action]' <<<"$OUT")" '["noop","update"]'
  abp --apply
  # A field GitHub adds, that the policy does not name, is not drift; neither is the order GitHub
  # lists rules and status checks in.
  jq '(.rulesets[0].rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks)
        |= (reverse | map(. + {integration_id: 15368}))
      | (.rulesets[0].rules[] | select(.type == "pull_request") | .parameters.required_reviewers) = []
      | .rulesets[0].rules |= reverse' "$FAKE_GH_SETTINGS" >"$tmp"
  mv "$tmp" "$FAKE_GH_SETTINGS"
  abp --json
  check "fields the policy does not name, and list order, are not owned: noop" eq "$(jq -c '[.calls[].action] | unique' <<<"$OUT")" '["noop"]'
}

case_unmanaged_left_alone() {
  fakegh_setup
  echo '{"name":"main-merge-queue","target":"branch","enforcement":"active","rules":[{"type":"deletion"}]}' |
    gh api -X POST repos/test/repo/rulesets --input - >/dev/null
  : >"$FAKE_GH_LOG"
  abp --apply --json
  check "a ruleset the policy does not name (the old main-merge-queue) is reported, not touched" \
    eq "$(jq -c '.unmanaged_rulesets' <<<"$OUT"):$(fakegh_calls "$WRITES and index(\"repos/test/repo/rulesets/1\")")" '["main-merge-queue"]:0'
  check "and never deleted" eq "$(jq -c '[.rulesets[].name]' "$FAKE_GH_SETTINGS")" '["main-merge-queue","main"]'
}

case_refuses_made_up_fields() {
  fakegh_setup
  local bad="$WORLD/bad.json"
  refused() {  # refused <name> <jq edit> <message fragment>: the edited policy is exit 2, named, before any call
    # shellcheck disable=SC2034  # want is read inside the eval string passed to check
    local want="$3"
    jq "$2" "$POLICY" >"$bad"
    : >"$FAKE_GH_LOG"
    abp --policy "$bad" --apply
    check "$1: exit 2, before any call" eq "$RC:$(wc -l <"$FAKE_GH_LOG" | tr -d ' ')" "2:0"
    check "$1: names it" eval '[[ "$ERR" == *"$want"* ]]'
  }
  # The scaffold's original halt ruleset carried `path_filter`, which GitHub does not have.
  refused "a made-up ruleset field" '.rulesets[0].path_filter = {paths: ["factory/HALT"], on: "deletion"}' "ruleset main: key path_filter"
  refused "an unknown rule type" '.rulesets[0].rules[0].type = "halt_on_deletion"' "rule type halt_on_deletion"
  refused "a classic field name inside the ruleset's pull_request rule" \
    '(.rulesets[0].rules[] | select(.type == "pull_request") | .parameters.require_code_owner_reviews) = true' \
    "rule pull_request: parameter require_code_owner_reviews"
  refused "a parameter GitHub requires is missing" \
    '(.rulesets[0].rules[] | select(.type == "pull_request") | .parameters) |= del(.require_last_push_approval)' \
    "parameter require_last_push_approval is required"
  refused "parameters on a rule that takes none" '.rulesets[0].rules[0].parameters = {paths: ["factory/HALT"]}' "rule deletion: parameter paths"
  refused "a status check written the classic way" \
    '(.rulesets[0].rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks) = [{contexts: "gates / scope"}]' \
    "required status check key contexts"
  refused "an unknown key beside type in a rule" '.rulesets[0].rules[1].on = "deletion"' "rule non_fast_forward: key on"
  refused "an unknown condition" '.rulesets[0].conditions.path = ["factory/HALT"]' "conditions.path"
  refused "a bypass actor written into the policy" \
    '.rulesets[0].bypass_actors = [{actor_id: 5, actor_type: "RepositoryRole", bypass_mode: "always"}]' "bypass_actors may hold only"
  refused "an App that passes always, written into the policy" \
    '.rulesets[0].bypass_actors = [{actor_id: 5, actor_type: "Integration", bypass_mode: "always"}]' "bypass_actors may hold only"
  refused "a deploy key with an id" \
    '.rulesets[0].bypass_actors = [{actor_id: 5, actor_type: "DeployKey", bypass_mode: "always"}]' "bypass_actors may hold only"
  refused "no protection key" 'del(.protection)' "protection is missing"
  refused "merge_queue under protection (not a protection field)" '.protection = {merge_queue: {required: true}}' "protection.merge_queue"
  refused "classic protection beside the ruleset that covers it (the old policy)" ".protection = $OLD_CLASSIC" \
    "protection duplicates ruleset rule pull_request"
  refused "classic protection missing a key PUT requires" '.protection = {enforce_admins: true, allow_force_pushes: true, allow_deletions: true}' \
    "protection.restrictions is required"
  # Classic protection that covers nothing the ruleset covers is allowed and planned as a PUT...
  fakegh_setup; bad="$WORLD/bad.json"
  jq '.protection = {required_status_checks: null, enforce_admins: true, required_pull_request_reviews: null, restrictions: null,
                     required_linear_history: true, allow_force_pushes: true, allow_deletions: true}' "$POLICY" >"$bad"
  abp --policy "$bad" --json
  check "classic protection that duplicates no ruleset rule: accepted, planned as a PUT" \
    eq "$RC:$(jq -c '[.calls[0] | .action, .method]' <<<"$OUT")" '0:["create","PUT"]'
  # ... but not with the App: a ruleset bypass does not lift it, so the App's push would be refused.
  FACTORY_APP_ID=987654 abp --policy "$bad"
  check "... and refused with FACTORY_APP_ID set (exit 2)" eq "$RC" 2
  check "... naming why" eval '[[ "$ERR" == *"keeps classic protection, which a ruleset bypass does not lift"* ]]'
  check "the policy under test is accepted" eval '"$BIN/apply-branch-protection.sh" --policy "$POLICY" >/dev/null 2>&1'
  check "main's policy is accepted too" eval '"$BIN/apply-branch-protection.sh" --policy "$MAIN_POLICY" >/dev/null 2>&1'
}

case_read_errors_fail() {
  fakegh_setup
  FAKE_GH_FAIL='branches/main/protection' abp --apply
  check "a 500 on reading the protection is exit 1, not 'unprotected'" eq "$RC" 1
  check "and nothing was written" eq "$(fakegh_calls "$WRITES")" 0
  seed_classic
  FAKE_GH_FAIL='-X POST repos/test/repo/rulesets' abp --apply --json
  check "a failed write: exit 1, the other write still sent and reported" \
    eq "$RC:$(jq -c '[.results[].result]' <<<"$OUT")" '1:["ok","failed"]'
}

# T10 acceptance 2 (step-1 ruling Q6) and T13 acceptance 4 (step-2 ruling Q2): FACTORY_APP_ID makes the
# App the only bypass actor on every policy ruleset, and every rule on main is in one.
case_app_bypass_actor() {
  fakegh_setup
  local plain json app='[{"actor_id":987654,"actor_type":"Integration","bypass_mode":"always"}]'
  abp; plain="$OUT"
  abp --json; json="$OUT"
  FACTORY_APP_ID='' abp
  check "FACTORY_APP_ID empty: the plain output is byte-identical to unset" eq "$OUT" "$plain"
  FACTORY_APP_ID='' abp --json
  check "... and the --json output" eq "$OUT" "$json"
  check "unset: no bypass actor in any planned body" eq "$(jq -c '[.calls[].body.bypass_actors // empty | length] | add' <<<"$json")" 0

  FACTORY_APP_ID=987654 abp
  check "dry run with the App: exit 0, no write sent" eq "$RC:$(fakegh_calls "$WRITES")" "0:0"
  check "prints the App as the only bypass actor" \
    eval 'grep -qx "# bypass actor: GitHub App 987654 (Integration, always), on ruleset(s) main (FACTORY_APP_ID)" <<<"$OUT"'
  check "the printed POST body carries it, and no other actor" eq "$(body_of 'POST repos/test/repo/rulesets' | jq -c .bypass_actors)" "$app"
  check "no NOTE line: no classic protection is left for the bypass to miss" eq "$(grep -c '^# NOTE' <<<"$OUT" || true)" 0
  check "no classic protection call with the App either" eq "$(grep '^gh api' <<<"$OUT" | grep -c 'branches/main/protection' || true)" 0
  check "every rule of the old classic protection is in the bypassed ruleset" \
    eq "$(body_of 'POST repos/test/repo/rulesets' | jq -c '[.rules[].type | select(IN("pull_request", "required_status_checks", "non_fast_forward", "deletion"))] | length')" 4
  FACTORY_APP_ID=987654 abp --json
  check "--json: app_bypass names the actor and the rulesets, and has no not_covered" \
    eq "$(jq -c '.app_bypass | [.actor_id, .actor_type, .bypass_mode, .rulesets, has("not_covered")]' <<<"$OUT")" '[987654,"Integration","always",["main"],false]'

  FACTORY_APP_ID=987654 abp --apply --json
  check "--apply sends it: GitHub's ruleset holds the App, alone" eq "$RC:$(jq -c '.rulesets[0].bypass_actors' "$FAKE_GH_SETTINGS")" "0:$app"
  : >"$FAKE_GH_LOG"
  FACTORY_APP_ID=987654 abp --apply --json
  check "idempotent with the App: a second --apply sends nothing" eq "$RC:$(fakegh_calls "$WRITES")" "0:0"
  abp --json
  check "the App on GitHub but FACTORY_APP_ID unset: drift, planned as an update to no actor" \
    eq "$(jq -c '[.calls[] | select(.what == "ruleset main") | [.action, .body.bypass_actors]]' <<<"$OUT")" '[["update",[]]]'
  FACTORY_APP_ID=111 abp --json
  check "another App ID: the body is that App only (the old App would be dropped)" \
    eq "$(jq -c '[.calls[] | select(.what == "ruleset main") | [.action, (.body.bypass_actors | map(.actor_id))]]' <<<"$OUT")" '[["update",[111]]]'
  # Someone adds an admin bypass on GitHub by hand: the App stays the only actor.
  local tmp; tmp="$(mktemp)"
  jq '.rulesets[0].bypass_actors += [{actor_id: 5, actor_type: "RepositoryRole", bypass_mode: "always"}]' "$FAKE_GH_SETTINGS" >"$tmp"
  mv "$tmp" "$FAKE_GH_SETTINGS"
  FACTORY_APP_ID=987654 abp --apply --json
  check "a hand-added admin bypass is drift: --apply leaves the App alone on the list" \
    eq "$(jq -c '[.calls[] | select(.what == "ruleset main") | .action]' <<<"$OUT"):$(jq -c '.rulesets[0].bypass_actors' "$FAKE_GH_SETTINGS")" "[\"update\"]:$app"

  : >"$FAKE_GH_LOG"
  FACTORY_APP_ID=12x abp
  check "a non-numeric FACTORY_APP_ID: exit 2 before any call" eq "$RC:$(fakegh_calls "$WRITES")" "2:0"
  FACTORY_APP_ID=0 abp
  check "App ID 0: exit 2" eq "$RC" 2
}

# TB10 (ticket T29): the policy names the I18 set. Main's file is either the pre-note file (the desk
# has not landed the note yet) or one --check passes on, so this stays right after the desk copies it.
need_yq() {  # --check and the workflow checks parse YAML with yq: missing, the case fails (never skips)
  command -v yq >/dev/null 2>&1 && return 0
  check "yq is on PATH" false
  return 1
}
check_i18() {  # check_i18 <policy> [gates]: --check, sets RC, OUT (its JSON), ERR
  RC=0
  OUT="$("$BIN/apply-branch-protection.sh" --check --policy "$1" --gates "${2:-$GATES}" 2>"$WORLD/err")" || RC=$?
  # shellcheck disable=SC2034  # ERR is read inside the eval strings passed to check
  ERR="$(command cat "$WORLD/err")"
}

case_check_i18() {
  fakegh_setup
  need_yq || return 0
  : >"$FAKE_GH_LOG"
  check_i18 "$NOTE"
  check "--check on the desk note: exit 0, pass, nothing missing or extra" \
    eq "$RC:$(jq -c '[.result, .missing, .extra, .no_integration, .needs_unrequired]' <<<"$OUT")" '0:["pass",[],[],[],[]]'
  check "... the required set is the both-paths set" eq "$(jq -c '(.required | sort) == (.both_paths | sort)' <<<"$OUT")" true
  check "... and says so on stderr" eval '[[ "$ERR" == *"I18 holds"* ]]'
  check "--check is offline: no gh call" eq "$(wc -l <"$FAKE_GH_LOG" | tr -d ' ')" 0
  check_i18 "$MAIN_POLICY"
  check "--check on main's policy: exit 0, pass, though no ruleset asks for a check" \
    eq "$RC:$(jq -r .result <<<"$OUT"):$(jq '[.rulesets[].rules[] | select(.type == "required_status_checks")] | length' "$MAIN_POLICY")" 0:pass:0
}

# Main's file against a stored answer of GitHub (what \`--check --github\` printed on 2026-12-26), offline.
case_main_says_what_github_holds() {
  fakegh_setup
  need_yq || return 0
  local pol="$WORLD/pol.json" ans="$WORLD/ans.json"
  held() {  # held <policy> <answer>: sets RC, OUT, ERR
    RC=0
    OUT="$("$BIN/apply-branch-protection.sh" --check --policy "$1" --answer "$2" 2>"$WORLD/err")" || RC=$?
    # shellcheck disable=SC2034  # ERR is read inside the eval strings passed to check
    ERR="$(command cat "$WORLD/err")"
  }
  red() {  # red <name> <jq edit of the policy> <jq edit of the answer> <message fragment>
    # shellcheck disable=SC2034  # want is read inside the eval string passed to check
    local want="$4"
    jq "$2" "$MAIN_POLICY" >"$pol"; jq "$3" "$ANSWER" >"$ans"
    held "$pol" "$ans"
    check "$1: exit 2" eq "$RC:$(jq -r .result <<<"$OUT")" 2:fail
    check "... named" eval '[[ "$ERR" == *"$want"* ]]'
  }
  : >"$FAKE_GH_LOG"
  held "$MAIN_POLICY" "$ANSWER"
  check "main's policy says what GitHub holds: exit 0" eq "$RC:$(jq -r .result <<<"$OUT")" 0:pass
  check "... and stderr says so" eval '[[ "$ERR" == *"the policy says what GitHub holds"*"2 ruleset(s)"* ]]'
  check "... without a call" eq "$(wc -l <"$FAKE_GH_LOG" | tr -d ' ')" 0
  red "one check's name changed in the policy" '.merge_checks[0] = "gates / context"' . "GitHub reported no check run named gates / context"
  red "a bypass that is wider on GitHub" . '(.rulesets[] | select(.name == "main") | .bypass_actors[] | select(.actor_type == "Integration") | .bypass_mode) = "always"' \
    "GitHub holds ruleset main with other fields"
  red "one more actor on GitHub" . '(.rulesets[] | select(.name == "tags") | .bypass_actors) += [{actor_id: 5, actor_type: "RepositoryRole", bypass_mode: "always"}]' \
    "GitHub holds ruleset tags with other fields"
  red "a ruleset switched off on GitHub" . '(.rulesets[] | select(.name == "main") | .enforcement) = "disabled"' "GitHub holds ruleset main with other fields"
  red "a ruleset gone from GitHub" . '.rulesets |= map(select(.name != "main"))' "GitHub has no ruleset main"
  red "a ruleset that the policy does not name" . '.rulesets += [.rulesets[0] | .name = "other"]' "does not name: other"
  red "classic protection put back" . '.protection = {enforce_admins: true}' "the classic protection of main is not the policy"

  # --github gives the same answer from GitHub's own calls, and only reads.
  mkdir "$WORLD/shim"
  command cat >"$WORLD/shim/gh" <<'GH'
#!/usr/bin/env bash
set -o pipefail
echo "$*" >>"$WORLD/gh-calls"
jqx=. path=""
while [ $# -gt 0 ]; do
  case "$1" in api|--paginate) ;; --jq) jqx="$2"; shift ;; repos/*) path="$1" ;; *) echo "shim gh: $1" >&2; exit 9 ;; esac; shift
done
case "$path" in
  */branches/main/protection) echo "gh: Branch not protected (HTTP 404)" >&2; exit 1 ;;
  */rulesets\?*) jq -c '[.rulesets | to_entries[] | {id: .key, name: .value.name}]' "$ANSWER" ;;
  */rulesets/*) jq -c --argjson i "${path##*/}" --argjson hide "${HIDE:-false}" '.rulesets[$i] + {id: $i} | if $hide then del(.bypass_actors) else . end' "$ANSWER" ;;
  */pulls\?*|*/commits/*) "$SHARED_GH" api "$path" ;;
  *) echo "shim gh: $path" >&2; exit 9 ;;
esac | jq -rc "$jqx"
GH
  chmod +x "$WORLD/shim/gh"
  live() {
    RC=0
    OUT="$(export WORLD ANSWER SHARED_GH; PATH="$WORLD/shim:$PATH" "$BIN/apply-branch-protection.sh" --check --github --repo test/repo --policy "$MAIN_POLICY" 2>"$WORLD/err")" || RC=$?
  }
  # The merged pull requests and their check runs come from the shared fake: a closed one and another app's run do not count.
  jq '.pulls = [{number: 1, headRefName: "a", headRefOid: "abc", state: "MERGED", createdAt: "2026-12-26T00:00:00Z",
                 checkRuns: ([$a[0].checks[] | {name: ., app: {id: 15368}}] + [{name: "foreign", app: {id: 1}}])},
                {number: 2, headRefName: "b", headRefOid: "closed", state: "CLOSED", createdAt: "2026-12-26T01:00:00Z",
                 checkRuns: [{name: "never-merged", app: {id: 15368}}]}]' --slurpfile a "$ANSWER" "$FAKE_GH_ISSUES" >"$WORLD/pulls.json"
  command mv "$WORLD/pulls.json" "$FAKE_GH_ISSUES"
  live
  check "--github builds the same answer from GitHub's calls: exit 0" \
    eq "$RC:$(jq -cS '.answer | del(.repo)' <<<"$OUT")" "0:$(jq -cS 'del(.repo)' "$ANSWER")"
  check "... and only reads" eq "$(grep -cE -- '-X|--method|--input|-f ' "$WORLD/gh-calls" || true)" 0
  HIDE=true live
  check "a token that may not see who passes a ruleset: exit 1, not a pass" eval '[ "$RC" = 1 ] && grep -q "does not show this token who may pass" "$WORLD/err"'
}

# --check fails when gates.yml and the policy part: a new both-paths job, a required job made
# conditional, a required job needing an unrequired one.
case_check_i18_drift() {
  fakegh_setup
  need_yq || return 0
  local g="$WORLD/gates.yml" j
  cp "$GATES" "$g"
  check_i18 "$POLICY" "$g"
  check "an unedited copy of gates.yml passes" eq "$RC:$(jq -r .result <<<"$OUT")" 0:pass
  j="$(jq -r '.required[0]' <<<"$OUT")"

  yq -i '.jobs.new-gate = {"runs-on": "ubuntu-latest", "steps": [{"run": "true"}]}' "$g"
  check_i18 "$POLICY" "$g"
  check "a new job with no if: that the policy does not require: exit 2, missing" \
    eq "$RC:$(jq -c '[.result, .missing, .extra]' <<<"$OUT")" '2:["fail",["new-gate"],[]]'
  check "... named on stderr" eval '[[ "$ERR" == *"gates.yml job new-gate reports on both paths but is not required"* ]]'

  cp "$GATES" "$g"
  J="$j" yq -i '.jobs[strenv(J)].if = "github.event_name == '"'"'pull_request'"'"'"' "$g"
  check_i18 "$POLICY" "$g"
  check "a required job with a job-level if: exit 2, extra" \
    eq "$RC:$(jq -c --arg j "$j" '[.result, .missing, .extra == [$j]]' <<<"$OUT")" '2:["fail",[],true]'

  cp "$GATES" "$g"
  J="$j" yq -i '.jobs.helper = {"runs-on": "ubuntu-latest", "if": "always()", "steps": [{"run": "true"}]}
                | .jobs[strenv(J)].needs = ([.jobs[strenv(J)].needs // []] | flatten) + ["helper"]' "$g"
  check_i18 "$POLICY" "$g"
  check "a required job needing a job that is not required: exit 2, needs_unrequired" \
    eq "$RC:$(jq -c --arg j "$j" '[.result, .missing, .extra, .needs_unrequired == ["\($j) needs helper"]]' <<<"$OUT")" '2:["fail",[],[],true]'
  check "... named on stderr" eval '[[ "$ERR" == *"$j needs helper, which is not required"* ]]'
}

# Merge-queue settings are written only when native-queue: yes (an organization-owned repo).
case_merge_queue_gated() {
  fakegh_setup
  check "the policy under test has a merge_queue rule" eq "$(jq '[.rulesets[].rules[] | select(.type == "merge_queue")] | length' "$POLICY")" 1
  FAKE_GH_OWNER_TYPE=User abp
  check "user-owned: the planned ruleset has no merge_queue rule" \
    eq "$(body_of 'POST repos/test/repo/rulesets' | jq '[.rules[] | select(.type == "merge_queue")] | length')" 0
  check "... and it is printed as skipped" \
    eval 'grep -q "^# skipped: rule merge_queue of ruleset main, not sent: native-queue: no (the repo owner is a User" <<<"$OUT"'
  FAKE_GH_OWNER_TYPE=User abp --json
  check "... and listed in skipped_rules" eq "$(jq -c '[.skipped_rules[] | [.ruleset, .rule]]' <<<"$OUT")" '[["main","merge_queue"]]'
  FAKE_GH_OWNER_TYPE=User abp --apply
  check "... and --apply stores none" eq "$(jq '[.rulesets[].rules[] | select(.type == "merge_queue")] | length' "$FAKE_GH_SETTINGS")" 0

  fakegh_setup
  FAKE_GH_OWNER_TYPE=Organization abp --json
  check "organization-owned: the merge_queue rule is planned, with the policy's parameters, none skipped" \
    eq "$(jq -c '[.calls[] | select(.what == "ruleset main") | .body.rules[] | select(.type == "merge_queue") | .parameters] + [.skipped_rules]' <<<"$OUT")" \
       "$(jq -c '[.rulesets[].rules[] | select(.type == "merge_queue") | .parameters] + [[]]' "$POLICY")"
  FAKE_GH_OWNER_TYPE=Organization abp
  check "... no skipped line" eq "$(grep -c '^# skipped:' <<<"$OUT" || true)" 0
  FAKE_GH_OWNER_TYPE=Organization abp --apply
  check "... and --apply sends it" eq "$RC:$(jq '[.rulesets[].rules[] | select(.type == "merge_queue")] | length' "$FAKE_GH_SETTINGS")" 0:1
  : >"$FAKE_GH_LOG"
  FAKE_GH_OWNER_TYPE=Organization abp --apply --json
  check "... idempotent: a second --apply sends nothing" eq "$RC:$(fakegh_calls "$WRITES")" 0:0
}

# --bootstrap: a fresh repo's nodes and flaky-history branches and the App key's environment `main`.
case_bootstrap() {
  fakegh_setup
  git -C "$FAKE_GH_GIT" update-ref -d refs/heads/nodes  # fakegh_setup seeds nodes; a fresh repo lacks it
  : >"$FAKE_GH_LOG"
  abp --bootstrap --json
  check "dry run: exit 0, plans both branches, the environment and its branch policy" \
    eq "$RC:$(jq -c '[.mode, [.bootstrap[] | [.action, .what]]]' <<<"$OUT")" \
       '0:["dry-run",[["create","branch nodes"],["create","branch flaky-history"],["create","environment main"],["create","environment main: branch policy main"]]]'
  check "dry run sends nothing" eq "$(fakegh_calls "$WRITES"):$(fakegh_ref refs/heads/nodes):$(jq -c '.environments // {}' "$FAKE_GH_SETTINGS")" '0::{}'
  abp --bootstrap
  check "plain dry run says 4 steps, none sent" eval 'grep -q "^# dry run: 4 step(s) planned, none sent" <<<"$OUT"'

  abp --bootstrap --apply --json
  check "--apply: exit 0, every write ok" eq "$RC:$(jq -c '[.results[].result] | unique' <<<"$OUT")" '0:["ok"]'
  local b sha
  for b in nodes flaky-history; do
    sha="$(fakegh_ref "refs/heads/$b")"
    check "branch $b exists" eval '[ -n "$sha" ]'
    check "... a parentless commit" eq "$(git -C "$FAKE_GH_GIT" rev-list --parents -n1 "$sha" | wc -w | tr -d ' ')" 1
    check "... holding README.md only" eq "$(git -C "$FAKE_GH_GIT" ls-tree --name-only "$sha" | paste -sd,)" README.md
    check "... which names the branch" eval 'git -C "$FAKE_GH_GIT" show "$sha:README.md" | head -n1 | grep -qx "# $b"'
  done
  check "environment main: custom branch policies only" \
    eq "$(jq -c '.environments.main.deployment_branch_policy' "$FAKE_GH_SETTINGS")" '{"protected_branches":false,"custom_branch_policies":true}'
  check "... and the one branch policy main" \
    eq "$(jq -c '[.environments.main.branch_policies[] | {name, type}]' "$FAKE_GH_SETTINGS")" '[{"name":"main","type":"branch"}]'

  : >"$FAKE_GH_LOG"
  abp --bootstrap --apply --json
  check "a second --bootstrap: exit 0, all noop, nothing sent" \
    eq "$RC:$(jq -c '[.bootstrap[].action] | unique' <<<"$OUT"):$(fakegh_calls "$WRITES")" '0:["noop"]:0'

  fakegh_setup
  FAKE_GH_FAIL='-X PUT repos/test/repo/environments/main' abp --bootstrap --apply --json
  check "a failed write: exit 1, reported failed" \
    eq "$RC:$(jq -c '[.results[] | select(.what == "environment main") | .result]' <<<"$OUT")" '1:["failed"]'
}

# The App key lives in environment `main`, and every remote action is pinned by commit sha.
case_workflows_static() {
  need_yq || return 0
  local f wf jobs_env outside inherit uses_vals v lines n=0 bad=""
  for f in "$REPO_ROOT"/.github/workflows/*.yml; do
    wf="$(yq -o=json '.' "$f")"
    jobs_env="$(jq -c '[.jobs | to_entries[] | select(.value | tojson | test("secrets\\.FACTORY_APP_KEY"))
                        | select((.value.environment | if type == "object" then .name else . end) != "main") | .key]' <<<"$wf")"
    [ "$jobs_env" = '[]' ] || bad+=" ${f##*/}:jobs-without-environment-main:$jobs_env"
    n=$((n + $(jq '[.jobs[] | select(tojson | test("secrets\\.FACTORY_APP_KEY"))] | length' <<<"$wf")))
    outside="$(jq 'del(.jobs) | tojson | test("secrets\\.FACTORY_APP_KEY")' <<<"$wf")"
    [ "$outside" = false ] || bad+=" ${f##*/}:read-outside-a-job"
    inherit="$(jq -c '[.jobs | to_entries[] | select(.value.secrets == "inherit") | .key]' <<<"$wf")"
    [ "$inherit" = '[]' ] || bad+=" ${f##*/}:secrets-inherit:$inherit"
  done
  check "some job reads FACTORY_APP_KEY (the check is not vacuous)" eval '[ "$n" -gt 0 ]'
  check "every job reading FACTORY_APP_KEY runs in environment main; no workflow-level read, no secrets: inherit" eq "$bad" ""

  bad="" n=0
  for f in "$REPO_ROOT"/.github/workflows/*.yml; do
    uses_vals="$(yq -o=json '.' "$f" | jq -r '[.jobs[] | .uses // empty, (.steps // [] | .[].uses // empty)] | unique[]')"
    while IFS= read -r v; do
      [ -n "$v" ] || continue
      case "$v" in ./*) continue ;; esac  # a local reusable workflow: exempt
      n=$((n + 1))
      [[ "$v" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$ ]] || { bad+=" ${f##*/}:$v"; continue; }
      # YAML drops comments: every raw line using it must carry the tag (and there must be one).
      lines="$(/usr/bin/grep -E "^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]+${v//./\\.}([[:space:]]|$)" "$f" || true)"
      if [ -z "$lines" ]; then bad+=" ${f##*/}:$v(no plain uses: line)"
      elif /usr/bin/grep -Evq "uses:[[:space:]]+[^[:space:]]+[[:space:]]+#[[:space:]]*v[0-9][0-9A-Za-z.+-]*[[:space:]]*$" <<<"$lines"; then
        bad+=" ${f##*/}:$v(no # v<tag>)"
      fi
    done <<<"$uses_vals"
  done
  check "some remote action is used (the check is not vacuous)" eval '[ "$n" -gt 0 ]'
  check "every remote action is owner/repo@<40-hex> with a # v<tag> comment on its line" eq "$bad" ""
}

echo "test_halt_rules"
for c in fake-gh-settings dry-run-prints-calls classic-protection-removed drift-is-corrected unmanaged-left-alone \
         refuses-made-up-fields read-errors-fail app-bypass-actor check-i18 check-i18-drift main-says-what-github-holds merge-queue-gated bootstrap \
         workflows-static; do
  run_case "$c"
done
exit "$FAILED"
