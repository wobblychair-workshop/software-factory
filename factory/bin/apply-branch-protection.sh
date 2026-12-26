#!/usr/bin/env bash
# apply-branch-protection — make GitHub's rules for `main` equal factory/policy/branch-protection.json.
#
#   apply-branch-protection.sh [--json] [--repo owner/name] [--policy FILE]     plan (dry run)
#   apply-branch-protection.sh --apply [--json] [--repo owner/name] [--policy FILE]
#   apply-branch-protection.sh --check [--policy FILE] [--gates FILE]           I18, offline
#   apply-branch-protection.sh --check --github [--repo owner/name]             ... and against GitHub
#   apply-branch-protection.sh --check --answer FILE                            ... or a stored answer
#   apply-branch-protection.sh --bootstrap [--apply] [--repo owner/name]        a fresh repo's refs
#
# Reads the current state (GET branch protection, GET each repository ruleset), compares it with
# the policy, and prints one `gh api` call per write it would make: PUT the branch protection (or
# DELETE it when the policy's `protection` is null and GitHub still has one), POST a ruleset that
# does not exist yet, PUT one whose fields differ. A call whose target already matches is printed
# as a noop and never sent, so a second --apply sends nothing. Only the fields the policy names
# are compared and owned; rulesets on GitHub that the policy does not name are reported as
# unmanaged and left alone (never deleted). The policy's `unexpressed` rules are printed on every
# run. Needs repo admin for --apply; the plan needs read access.
#
# Step-2 ruling Q2: every rule on `main` lives in a ruleset, and classic protection keeps nothing
# a policy ruleset covers (refused otherwise). A policy ruleset may name two kinds of bypass actor and
# no other (refused otherwise): an App for pull requests only, and the deploy keys of the repo, for
# which GitHub knows no such mode. FACTORY_APP_ID (the factory GitHub App's numeric App ID; step-1 ruling Q6) makes the
# App one more, {actor_id, actor_type: "Integration", bypass_mode: "always"} on every policy
# ruleset, so post-merge can push its completion commit on the App token. The dry run prints it,
# --apply sends it, and it is compared like any other field. Unset or empty: no bypass actor and
# the output is unchanged. A ruleset bypass does not lift classic protection, so FACTORY_APP_ID
# with a policy that keeps classic protection is refused.
#
# Merge queue (specs/factory-step3-v1 TB10, ticket T29): a ruleset's `merge_queue` rule is sent only
# when the repo is organization-owned (GET repos/<repo> .owner.type), because GitHub's merge queue is
# for organization-owned repos (records/TB0.md (a), `native-queue: no` on a user-owned one). On any
# other repo the rule is left out of the plan and printed as skipped: the first-party serial queue
# (docs/adr/0007-merge-queue.md) lands with the App, the ruleset's only bypass actor.
#
# --check (I18; offline, needs yq): every required status check of the policy is a job id of
# .github/workflows/gates.yml (the bare id: a check run is named by its job id, records/TB0.md (b))
# with integration_id 15368 (GitHub Actions), and every gates.yml job that reports on both paths is
# required. A job reports on both paths when gates.yml runs on pull_request, merge_group and
# workflow_call (the serial queue) and the job has no job-level `if:`; a required job's `needs` must be
# required too, since a job skipped for a failed need reports as skipped, which a required check
# accepts. Prints {required, both_paths, missing, extra, no_integration, needs_unrequired, result}.
# The policy's `merge_checks` count as required too: the checks that a merge waits for where no ruleset
# asks for them (ADR-0011). With --github or --answer the policy must also say what GitHub really holds,
# and the output gets {github: {protection, differ, absent, unmanaged, checks_unknown}, answer}: each
# ruleset is there with the same fields, there is no other, and GitHub has reported a check run of each
# required name on one of the last merged pull requests. --github reads and never writes; it needs a
# token that may see who passes a ruleset. --answer takes a file with the `answer` that --github printed.
#
# --bootstrap (the owner's kit, run once before the first --apply; merge:G15): creates what a fresh repo
# lacks and the factory reads: the `nodes` branch (janitor.sh, join.sh) and the `flaky-history`
# branch, each a one-commit orphan holding a README (POST git/trees, git/commits, git/refs), and the
# `main` environment that holds FACTORY_APP_KEY (ci:G13): PUT environments/main with custom
# deployment branch policies and the one policy `main` (type branch), so only a job running on main
# can read the key. What exists already is a noop. Dry run unless --apply.
#
# Exit 0: planned, or applied every call; --check: the sets agree. 1: a read or a write failed. 2: the
# policy has a field that is not a real GitHub REST field, or breaks the rules above (refused before
# any call); --check: the sets disagree.
set -euo pipefail
PROG="apply-branch-protection"
# shellcheck source=factory/bin/lib/common.sh
. "$(dirname "$0")/lib/common.sh"

usage() { sed -n '2,59p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }

apply=0 json=0 repo="" policy="$FACTORY_ROOT/factory/policy/branch-protection.json" mode=plan
gates="$FACTORY_ROOT/.github/workflows/gates.yml" answer="" live=0
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1 ;;
    --check) mode=check ;;
    --bootstrap) mode=bootstrap ;;
    --gates) gates="${2:-}"; shift ;;
    --github) live=1 ;;
    --answer) answer="${2:-}"; [ -n "$answer" ] || die "--answer needs a file"; shift ;;
    --dry-run) apply=0 ;;
    --json) json=1 ;;
    --repo) repo="${2:-}"; shift ;;
    --policy) policy="${2:-}"; shift ;;
    -h|--help) usage ;;
    *) warn "unknown argument: $1"; usage ;;
  esac
  shift
done

# GitHub Actions' app id: the integration a required check run must come from (records/TB0.md (b)).
ACTIONS_APP_ID=15368

# Compare only what the policy names: project the current state onto the desired shape.
JQ_LIB='
  def strip: walk(if type == "object" then with_entries(select(.key | startswith("_") | not)) else . end);
  def canon: walk(if type == "array"
                  then sort_by(if type == "object" then [(.type // ""), (.actor_id // 0), (.name // ""), (.context // "")] else . end)
                  else . end);
  def shape($w):
    if ($w | type) == "object" then
      (if type == "object" then . else {} end) as $c
      | reduce ($w | keys[]) as $k ({}; .[$k] = ($c[$k] | shape($w[$k])))
    elif ($w | type) == "array" then
      (if type == "array" then . else [] end) as $c
      | if ($c | length) != ($w | length) then $c else [range(0; $w | length) as $i | $c[$i] | shape($w[$i])] end
    else . end;
  def same($want): (canon | shape($want | canon)) == ($want | canon);
  def actors: if . == null then null
              else {users: [(.users // [])[].login], teams: [(.teams // [])[].slug], apps: [(.apps // [])[].slug]} end;
  # GET branch protection answers {enabled: bool} objects and urls; PUT takes plain values.
  def protection_as_put:
    { required_status_checks: (.required_status_checks | if . == null then null else {strict, contexts} end),
      enforce_admins: (.enforce_admins.enabled // false),
      required_pull_request_reviews: (.required_pull_request_reviews | if . == null then null else
        (del(.url)
         | if has("dismissal_restrictions") then .dismissal_restrictions |= actors else . end
         | if has("bypass_pull_request_allowances") then .bypass_pull_request_allowances |= actors else . end) end),
      restrictions: (.restrictions | actors),
      required_linear_history: (.required_linear_history.enabled // false),
      allow_force_pushes: (.allow_force_pushes.enabled // false),
      allow_deletions: (.allow_deletions.enabled // false),
      block_creations: (.block_creations.enabled // false),
      required_conversation_resolution: (.required_conversation_resolution.enabled // false),
      lock_branch: (.lock_branch.enabled // false),
      allow_fork_syncing: (.allow_fork_syncing.enabled // false) };
'

# read_github: what GitHub holds for $REPO, as one JSON object: {repo, protection, rulesets, checks}. Reads only.
read_github() {
  local errf prot ids id one rulesets='[]' shas sha names checks='[]'
  errf="$(mktemp)"
  if prot="$(gh api "repos/$REPO/branches/main/protection" 2>"$errf")"; then prot="$(jq -c "$JQ_LIB protection_as_put" <<<"$prot")"
  elif grep -q 'Branch not protected (HTTP 404)' "$errf"; then prot=null
  else die "cannot read the protection of main: $(tail -n1 "$errf")"; fi
  rm -f "$errf"
  ids="$(gh api --paginate "repos/$REPO/rulesets?includes_parents=false" --jq '.[].id')" || die "cannot list rulesets of $REPO"
  for id in $ids; do
    one="$(gh api "repos/$REPO/rulesets/$id")" || die "cannot read ruleset $id"
    jq -e 'has("bypass_actors")' <<<"$one" >/dev/null || die "GitHub does not show this token who may pass ruleset $id: it needs write access to rulesets"
    rulesets="$(jq -c --argjson o "$one" '. + [$o | {name, target, enforcement, bypass_actors, conditions, rules}]' <<<"$rulesets")"
  done
  shas="$(gh api "repos/$REPO/pulls?state=closed&base=main&sort=updated&direction=desc&per_page=30" \
    --jq '[.[] | select(.merged_at != null)] | sort_by(.merged_at) | reverse | .[:5][].head.sha')" || die "cannot list the merged pull requests of $REPO"
  for sha in $shas; do
    names="$(gh api "repos/$REPO/commits/$sha/check-runs?per_page=100" --jq "[.check_runs[] | select(.app.id == $ACTIONS_APP_ID) | .name]")" ||
      die "cannot read the check runs of ${sha:0:12}"
    checks="$(jq -c --argjson n "$names" '. + $n | unique' <<<"$checks")"
  done
  jq -cn --arg r "$REPO" --argjson p "$prot" --argjson s "$rulesets" --argjson c "$checks" '{repo: $r, protection: $p, rulesets: $s, checks: $c}'
}

if [ "$mode" = check ]; then
  need jq yq
  [ -f "$policy" ] || die "policy not found: $policy"
  [ -f "$gates" ] || die "gates workflow not found: $gates"
  wf="$(yq -o=json '.' "$gates")" || die "cannot parse $gates"
  out="$(jq -c --argjson wf "$wf" --argjson app "$ACTIONS_APP_ID" '
    ($wf.on | if type == "string" then {(.): null} elif type == "array" then (map({(.): null}) | add) else . end) as $on
    | (($on | has("pull_request")) and ($on | has("merge_group")) and ($on | has("workflow_call"))) as $paths
    | ([(.rulesets // [])[] | (.rules // [])[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]]
       + [(.merge_checks // [])[] | {context: ., integration_id: $app}]) as $checks
    | ([$checks[].context] | unique) as $req
    | [$wf.jobs | to_entries[] | select($paths and (.value | has("if") | not)) | .key] as $both
    | {required: $req, both_paths: $both, triggers: ($on | keys),
       missing: ($both - $req), extra: ($req - $both),
       no_integration: [$checks[] | select(.integration_id != $app) | .context] | unique,
       needs_unrequired: [$wf.jobs | to_entries[] | select(.key | IN($req[])) | .key as $j
                          | (.value.needs // [] | if type == "string" then [.] else . end)[] | select(IN($req[]) | not)
                          | "\($j) needs \(.)"]}
    | .result = (if .missing == [] and .extra == [] and .no_integration == [] and .needs_unrequired == []
                 and ($req | length) > 0 then "pass" else "fail" end)' "$policy")" || die "cannot read $policy"
  if [ "$live" = 1 ] || [ -n "$answer" ]; then
    if [ "$live" = 1 ]; then need gh; REPO="$(resolve_repo "$repo")"; held="$(read_github)"
    else held="$(jq -c . "$answer")" || die "cannot read $answer"; fi
    out="$(jq -c --argjson held "$held" --slurpfile policy "$policy" "$JQ_LIB"'
      ($policy[0] | strip) as $p | . as $o
      | ($held.rulesets | map({key: .name, value: .}) | from_entries) as $on
      | {protection: (if $p.protection == null then $held.protection == null else ($held.protection | same($p.protection)) end),
         absent: [$p.rulesets[].name | select($on[.] == null)],
         differ: [$p.rulesets[] | select($on[.name] != null) | . as $w | select($on[.name] | same($w) | not) | .name],
         unmanaged: ([$held.rulesets[].name] - [$p.rulesets[].name]),
         checks_unknown: ($o.required - $held.checks)} as $g
      | $o + {github: $g, answer: $held}
      | if $g == {protection: true, absent: [], differ: [], unmanaged: [], checks_unknown: []} then . else .result = "fail" end' <<<"$out")" ||
      die "cannot compare $policy with GitHub's answer"
  fi
  printf '%s\n' "$out"
  if [ "$(jq -r .result <<<"$out")" = pass ]; then
    jq -r '"apply-branch-protection: I18 holds: the \(.required | length) required checks are exactly the gates.yml jobs that report on pull_request and the queue path",
           (if .github then "apply-branch-protection: the policy says what GitHub holds for \(.answer.repo): \(.answer.rulesets | length) ruleset(s)" else empty end)' <<<"$out" >&2
    exit 0
  fi
  jq -r '(.missing[] | "apply-branch-protection: I18: gates.yml job \(.) reports on both paths but is not required"),
         (.extra[] | "apply-branch-protection: I18: required check \(.) is no gates.yml job that reports on both paths (a check run is named by its bare job id)"),
         (.no_integration[] | "apply-branch-protection: I18: required check \(.) lacks integration_id \($app) (GitHub Actions)"),
         (.needs_unrequired[] | "apply-branch-protection: I18: \(.), which is not required: a skipped need reports green"),
         (if (.required | length) == 0 then "apply-branch-protection: I18: the policy requires no check" else empty end),
         (.github // empty
          | (if .protection then empty else "apply-branch-protection: GitHub: the classic protection of main is not the policy'"'"'s" end),
            (.absent[] | "apply-branch-protection: GitHub has no ruleset \(.)"),
            (.differ[] | "apply-branch-protection: GitHub holds ruleset \(.) with other fields than the policy"),
            (.unmanaged[] | "apply-branch-protection: GitHub has a ruleset that the policy does not name: \(.)"),
            (.checks_unknown[] | "apply-branch-protection: GitHub reported no check run named \(.) on the last merged pull requests"))' \
    --argjson app "$ACTIONS_APP_ID" <<<"$out" >&2
  exit 2
fi

need gh jq

if [ "$mode" = bootstrap ]; then
  REPO="$(resolve_repo "$repo")"
  errf="$(mktemp)" resf="$(mktemp)"; trap 'rm -f "$errf" "$resf"' EXIT
  plan='[]'
  bs_step() {  # bs_step <what> <action> <json detail>
    plan="$(jq -c --arg w "$1" --arg a "$2" --argjson d "$3" '. + [{what: $w, action: $a} + $d]' <<<"$plan")"
  }
  # bs_send <what> <cmd...>: run one write (--apply only); its result goes to a file, since a caller may
  # run it inside $(...) or a pipeline. stdout is the command's, stderr is kept apart from it.
  bs_send() {
    local what="$1" o; shift
    if o="$("$@" 2>"$errf")"; then jq -cn --arg w "$what" '{what: $w, result: "ok"}' >>"$resf"; printf '%s' "$o"
    else jq -cn --arg w "$what" --arg e "$(tail -n1 "$errf")" '{what: $w, result: "failed", error: $e}' >>"$resf"
         warn "$what failed: $(tail -n1 "$errf")"; return 1; fi
  }
  for b in nodes flaky-history; do
    if gh api "repos/$REPO/git/ref/heads/$b" >/dev/null 2>"$errf"; then bs_step "branch $b" noop '{}'; continue; fi
    grep -q '(HTTP 404)' "$errf" || die "cannot read branch $b: $(tail -n1 "$errf")"
    case "$b" in
      nodes) readme="# nodes\n\nThe factory's node registry (factory/bin/join.sh writes nodes/<handle>.json; factory/bin/janitor.sh keeps janitor/state.json and archive/). Written only by compare-and-swap pushes, never by hand.\n" ;;
      *) readme="# flaky-history\n\nJUnit history for the flaky-test classifier (specs/factory-step3-v1 TB11). Written by CI, never by hand.\n" ;;
    esac
    body="$(jq -cn --arg c "$(printf '%b' "$readme")" '{tree: [{path: "README.md", mode: "100644", type: "blob", content: $c}]}')"
    bs_step "branch $b" create "$(jq -cn --arg b "$b" --argjson t "$body" \
      '{calls: ["POST git/trees", "POST git/commits", "POST git/refs refs/heads/\($b)"], tree: $t}')"
    [ "$apply" = 1 ] || continue
    tree="$(bs_send "tree of $b" gh api -X POST "repos/$REPO/git/trees" --input - --jq .sha <<<"$body")" || continue
    commit="$(jq -cn --arg t "$tree" --arg b "$b" '{message: "\($b): start the branch (apply-branch-protection.sh --bootstrap)", tree: $t, parents: []}' |
              bs_send "commit of $b" gh api -X POST "repos/$REPO/git/commits" --input - --jq .sha)" || continue
    jq -cn --arg r "refs/heads/$b" --arg s "$commit" '{ref: $r, sha: $s}' |
      bs_send "branch $b" gh api -X POST "repos/$REPO/git/refs" --input - >/dev/null || true
  done
  # The environment of the App key: deployments (jobs) only from the branch main.
  env_want='{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}'
  if cur="$(gh api "repos/$REPO/environments/main" 2>"$errf")"; then
    if jq -e '.deployment_branch_policy == {"protected_branches": false, "custom_branch_policies": true}' <<<"$cur" >/dev/null; then
      env_action=noop; else env_action=update; fi
  else
    grep -q '(HTTP 404)' "$errf" || die "cannot read environment main: $(tail -n1 "$errf")"
    env_action=create
  fi
  bs_step "environment main" "$env_action" "$(jq -cn --argjson b "$env_want" '{calls: ["PUT environments/main"], body: $b}')"
  if [ "$apply" = 1 ] && [ "$env_action" != noop ]; then
    bs_send "environment main" gh api -X PUT "repos/$REPO/environments/main" --input - <<<"$env_want" >/dev/null || true
  fi
  if [ "$env_action" = create ] && [ "$apply" = 0 ]; then pols='[]'
  else pols="$(gh api "repos/$REPO/environments/main/deployment-branch-policies" --jq '[.branch_policies[] | {name, type: (.type // "branch")}]' 2>"$errf")" ||
         { [ "$apply" = 1 ] || die "cannot read the deployment branch policies of environment main: $(tail -n1 "$errf")"; pols='[]'; }
  fi
  if jq -e 'any(.[]; .name == "main" and .type == "branch")' <<<"$pols" >/dev/null; then bs_step "environment main: branch policy main" noop '{}'
  else
    bs_step "environment main: branch policy main" create '{"calls": ["POST environments/main/deployment-branch-policies"], "body": {"name": "main", "type": "branch"}}'
    [ "$apply" = 0 ] || jq -cn '{name: "main", type: "branch"}' |
      bs_send "environment main: branch policy main" gh api -X POST "repos/$REPO/environments/main/deployment-branch-policies" --input - >/dev/null || true
  fi
  results="$(jq -sc . "$resf")"
  extra="$(jq -cn '{unpinned: "FACTORY_APP_KEY is set by hand: Settings > Environments > main > Environment secrets (never a repo secret, ci:G13)"}')"
  out="$(jq -cn --arg m "$([ "$apply" = 1 ] && echo apply || echo dry-run)" --arg r "$REPO" --argjson p "$plan" --argjson res "$results" --argjson x "$extra" \
    '{mode: $m, repo: $r, bootstrap: $p, results: $res} + $x')"
  if [ "$json" = 1 ]; then printf '%s\n' "$out"; else
    jq -r '(.bootstrap[] | "# \(.action): \(.what)" + (if .action == "noop" then " (exists; not sent)" else " (" + (.calls | join(", ")) + ")" end)),
           (.results[] | "# \(.result): \(.what)" + (if .error then " (\(.error))" else "" end)),
           "# \(.unpinned)",
           (if .mode == "dry-run" then "# dry run: \([.bootstrap[] | select(.action != "noop")] | length) step(s) planned, none sent; --bootstrap --apply to send"
            else "# applied \([.results[] | select(.result == "ok")] | length) of \(.results | length) write(s)" end)' <<<"$out"
  fi
  if jq -e '[.results[] | select(.result != "ok")] | length > 0' <<<"$out" >/dev/null; then exit 1; fi
  exit 0
fi

[ -f "$policy" ] || die "policy not found: $policy"
jq -e 'type == "object"' "$policy" >/dev/null 2>&1 || die "policy is not a JSON object: $policy"

# --- validate: every key must be a field the REST API takes (a made-up field is a false rule) ---
# RULE_PARAMS: each ruleset rule type and its parameters, {type: [required, optional]}, from
# GitHub's REST schema (components/schemas/repository-rule-*, the oneOf of repository-rule; docs:
# https://docs.github.com/rest/repos/rules#create-a-repository-ruleset; read 2026-10-25). `update` may
# stand without its parameter: GitHub answers so for a ruleset that was sent with it (2026-12-26).
RULE_PARAMS='{
  "creation": [[], []], "deletion": [[], []], "non_fast_forward": [[], []], "required_linear_history": [[], []],
  "required_signatures": [[], []], "license_compliance_scanning": [[], []],
  "update": [[], ["update_allows_fetch_and_merge"]],
  "merge_queue": [["check_response_timeout_minutes", "grouping_strategy", "max_entries_to_build", "max_entries_to_merge",
                   "merge_method", "min_entries_to_merge", "min_entries_to_merge_wait_minutes"], []],
  "required_deployments": [["required_deployment_environments"], []],
  "pull_request": [["dismiss_stale_reviews_on_push", "require_code_owner_review", "require_last_push_approval",
                    "required_approving_review_count", "required_review_thread_resolution"],
                   ["allowed_merge_methods", "dismissal_restriction", "required_reviewers"]],
  "required_status_checks": [["required_status_checks", "strict_required_status_checks_policy"], ["do_not_enforce_on_create"]],
  "commit_message_pattern": [["operator", "pattern"], ["name", "negate"]],
  "commit_author_email_pattern": [["operator", "pattern"], ["name", "negate"]],
  "committer_email_pattern": [["operator", "pattern"], ["name", "negate"]],
  "branch_name_pattern": [["operator", "pattern"], ["name", "negate"]],
  "tag_name_pattern": [["operator", "pattern"], ["name", "negate"]],
  "workflows": [["workflows"], ["do_not_enforce_on_create"]],
  "code_scanning": [["code_scanning_tools"], []], "code_quality": [["severity"], []],
  "code_coverage": [[], ["max_coverage_drop", "minimum_coverage"]],
  "copilot_code_review": [[], ["review_draft_pull_requests", "review_on_push"]],
  "file_path_restriction": [["restricted_file_paths"], []], "max_file_path_length": [["max_file_path_length"], []],
  "file_extension_restriction": [["restricted_file_extensions"], []], "max_file_size": [["max_file_size"], []]
}'
bad="$(jq -r --argjson params "$RULE_PARAMS" '
  def known($ks): to_entries[] | select(.key | startswith("_") | not) | select(.key | IN($ks[]) | not) | .key;
  def lacks($ks): $ks[] as $k | select(has($k) | not) | $k;
  ( known(["branch", "protection", "rulesets", "merge_checks", "unexpressed"]) | "top-level key \(.)" ),
  ( select(has("protection") | not) | "top-level key protection is missing (null: no classic protection)" ),
  ( .protection | select(. != null and type != "object") | "protection must be an object or null" ),
  ( .protection | objects | known(["required_status_checks", "enforce_admins", "required_pull_request_reviews",
      "restrictions", "required_linear_history", "allow_force_pushes", "allow_deletions", "block_creations",
      "required_conversation_resolution", "lock_branch", "allow_fork_syncing"]) | "protection.\(.)" ),
  ( .protection | objects | lacks(["required_status_checks", "enforce_admins", "required_pull_request_reviews", "restrictions"])
      | "protection.\(.) is required by PUT branch protection" ),
  ( (.rulesets // [])[] | .name as $n
    | ( known(["name", "target", "enforcement", "bypass_actors", "conditions", "rules"]) | "ruleset \($n): key \(.)" ),
      ( select((.name | type) != "string" or .name == "") | "a ruleset has no name" ),
      ( (.bypass_actors // [])[] | select((.actor_type == "Integration" and .bypass_mode == "pull_request" and (.actor_id | type) == "number")
                                          or (.actor_type == "DeployKey" and .bypass_mode == "always" and .actor_id == null) | not)
        | "ruleset \($n): bypass_actors may hold only an App for pull requests only and the deploy keys (an App that always passes comes from FACTORY_APP_ID)" ),
      ( .conditions // {} | ( known(["ref_name"]) | "ruleset \($n): conditions.\(.)" ),
                            ( .ref_name // {} | known(["include", "exclude"]) | "ruleset \($n): conditions.ref_name.\(.)" ) ),
      ( (.rules // [])[] | .type as $t
        | if ($params | has($t) | not) then "ruleset \($n): rule type \($t)"
          else ( known(["type", "parameters"]) | "ruleset \($n): rule \($t): key \(.)" ),
               ( .parameters // {} | ( known($params[$t][0] + $params[$t][1]) | "ruleset \($n): rule \($t): parameter \(.)" ),
                                     ( lacks($params[$t][0]) | "ruleset \($n): rule \($t): parameter \(.) is required" ) ),
               ( select($t == "required_status_checks") | .parameters.required_status_checks // [] | .[]
                 | ( known(["context", "integration_id"]) | "ruleset \($n): required status check key \(.)" ),
                   ( select((.context | type) != "string") | "ruleset \($n): a required status check has no context" ) )
          end ) ),
  ( [(.rulesets // [])[].name] | group_by(.)[] | select(length > 1) | "ruleset name \(.[0]) appears twice" ),
  # Ruling Q2: classic protection keeps nothing an active policy ruleset covers.
  ( (.protection | objects) as $p
    | [(.rulesets // [])[] | select((.enforcement // "active") == "active") | (.rules // [])[].type] as $types
    | ( {pull_request: ($p.required_pull_request_reviews != null), required_status_checks: ($p.required_status_checks != null),
         non_fast_forward: (($p.allow_force_pushes // false) == false), deletion: (($p.allow_deletions // false) == false)}
        | to_entries[] | select(.value and (.key | IN($types[]))) | .key )
    | "protection duplicates ruleset rule \(.): classic protection keeps nothing a ruleset covers (step-2 ruling Q2)" ),
  ( (.unexpressed // [])[] | select((.rule | type) != "string" or (.why | type) != "string") | "an unexpressed entry needs rule and why" )
' "$policy")"
[ -z "$bad" ] || refuse "policy $policy is not GitHub REST: $(paste -sd ';' <<<"$bad")"

APP_ID="${FACTORY_APP_ID:-}"
[ -z "$APP_ID" ] || [[ "$APP_ID" =~ ^[1-9][0-9]{0,18}$ ]] || refuse "FACTORY_APP_ID must be the App's numeric ID, got '$APP_ID'"
[ -z "$APP_ID" ] || jq -e '.protection == null' "$policy" >/dev/null ||
  refuse "FACTORY_APP_ID is set but $policy keeps classic protection, which a ruleset bypass does not lift; move it into a ruleset (step-2 ruling Q2)"
REPO="$(resolve_repo "$repo")"
BRANCH="$(jq -r '.branch // "main"' "$policy")"
[[ "$BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] || die "bad branch name '$BRANCH'"

# --- read the current state ---
prot_path="repos/$REPO/branches/$BRANCH/protection"
errf="$(mktemp)"; trap 'rm -f "$errf"' EXIT
if current_prot="$(gh api "$prot_path" 2>"$errf")"; then
  current_prot="$(jq -c "$JQ_LIB protection_as_put" <<<"$current_prot")"
else
  # An unprotected branch is a 404 with this message; any other failure is not "absent".
  grep -q 'Branch not protected (HTTP 404)' "$errf" || die "cannot read $prot_path: $(tail -n1 "$errf")"
  current_prot=null
fi
existing="$(gh api --paginate "repos/$REPO/rulesets?includes_parents=false")" || die "cannot list rulesets of $REPO"
OWNER_TYPE="$(gh api "repos/$REPO" --jq .owner.type)" || die "cannot read the owner of $REPO"
if [ "$OWNER_TYPE" = Organization ]; then NATIVE_QUEUE=yes; else NATIVE_QUEUE=no; fi
existing="$(jq -c '[.[] | select((.source_type // "Repository") == "Repository") | {id, name}]' <<<"$existing")"

# --- plan: one entry per write, noops included so the reader sees every rule was checked ---
plan='[]'
add_call() {  # add_call <action> <method> <path> <body-json> <what>
  plan="$(jq -c --arg a "$1" --arg m "$2" --arg p "$3" --argjson b "$4" --arg w "$5" \
    '. + [{action: $a, method: $m, path: $p, what: $w, body: $b}]' <<<"$plan")"
}

want="$(jq -c "$JQ_LIB .protection | strip" "$policy")"
if [ "$want" = null ]; then
  # The policy keeps no classic protection: one on GitHub is removed (its rules are a ruleset's).
  if [ "$current_prot" = null ]; then action=noop; else action=delete; fi
  add_call "$action" DELETE "$prot_path" null "no classic branch protection on $BRANCH"
else
  if [ "$current_prot" = null ]; then action=create
  elif jq -e --argjson w "$want" "$JQ_LIB same(\$w)" <<<"$current_prot" >/dev/null; then action=noop
  else action=update; fi
  add_call "$action" PUT "$prot_path" "$want" "branch protection for $BRANCH"
fi

while IFS= read -r rs; do
  [ -n "$rs" ] || continue
  name="$(jq -r .name <<<"$rs")"
  id="$(jq -r --arg n "$name" '[.[] | select(.name == $n) | .id][0] // empty' <<<"$existing")"
  if [ -z "$id" ]; then
    add_call create POST "repos/$REPO/rulesets" "$rs" "ruleset $name"; continue
  fi
  cur="$(gh api "repos/$REPO/rulesets/$id")" || die "cannot read ruleset $name (id $id)"
  cur="$(jq -c '{name, target, enforcement, bypass_actors: (.bypass_actors // []), conditions, rules}' <<<"$cur")"
  if jq -e --argjson w "$rs" "$JQ_LIB same(\$w)" <<<"$cur" >/dev/null; then action=noop; else action=update; fi
  add_call "$action" PUT "repos/$REPO/rulesets/$id" "$rs" "ruleset $name"
done < <(jq -c --arg app "$APP_ID" --arg nq "$NATIVE_QUEUE" "$JQ_LIB (.rulesets // [])[] | strip
  | .bypass_actors = (.bypass_actors // []) + (if \$app == \"\" then []
                      else [{actor_id: (\$app | tonumber), actor_type: \"Integration\", bypass_mode: \"always\"}] end)
  | if \$nq == \"yes\" then . else .rules |= map(select(.type != \"merge_queue\")) end" "$policy")
skipped="$(jq -c --arg nq "$NATIVE_QUEUE" --arg ot "$OWNER_TYPE" '[if $nq == "yes" then empty else
  (.rulesets // [])[] | .name as $n | (.rules // [])[] | select(.type == "merge_queue")
  | {ruleset: $n, rule: "merge_queue", why: "native-queue: no (the repo owner is a \($ot); GitHub merge queues are for organization-owned repos, records/TB0.md (a)): the first-party serial queue lands with the App (docs/adr/0007-merge-queue.md)"} end]' "$policy")"

unmanaged="$(jq -c --argjson want "$(jq -c '[(.rulesets // [])[].name]' "$policy")" \
  '[.[] | select(.name | IN($want[]) | not) | .name]' <<<"$existing")"
unexpressed="$(jq -c '[(.unexpressed // [])[] | {rule, why, adr}]' "$policy")"

# --- apply ---
results='[]'
if [ "$apply" = 1 ]; then
  while IFS= read -r call; do
    m="$(jq -r .method <<<"$call")"; p="$(jq -r .path <<<"$call")"
    if [ "$m" = DELETE ]; then send() { gh api -X DELETE "$p"; }; else send() { jq -c .body <<<"$call" | gh api -X "$m" "$p" --input -; }; fi
    if out="$(send 2>&1 >/dev/null)"; then r=ok; out=""
    else r=failed; warn "$m $p failed: $(tail -n1 <<<"$out")"; fi
    results="$(jq -c --arg p "$p" --arg m "$m" --arg r "$r" --arg e "$(tail -n1 <<<"$out")" \
      '. + [{method: $m, path: $p, result: $r} + (if $e == "" then {} else {error: $e} end)]' <<<"$results")"
  done < <(jq -c '.[] | select(.action != "noop")' <<<"$plan")
fi

out="$(jq -cn --arg mode "$([ "$apply" = 1 ] && echo apply || echo dry-run)" --arg repo "$REPO" \
  --arg branch "$BRANCH" --argjson calls "$plan" --argjson results "$results" \
  --argjson unmanaged "$unmanaged" --argjson unexpressed "$unexpressed" --argjson skipped "$skipped" \
  --arg app "$APP_ID" --argjson rulesets "$(jq -c '[(.rulesets // [])[].name]' "$policy")" \
  '{mode: $mode, repo: $repo, branch: $branch, calls: $calls, results: $results,
    unmanaged_rulesets: $unmanaged, unexpressed: $unexpressed, skipped_rules: $skipped}
   + (if $app == "" then {} else {app_bypass: {actor_id: ($app | tonumber), actor_type: "Integration",
        bypass_mode: "always", rulesets: $rulesets}} end)')"
if [ "$json" = 1 ]; then printf '%s\n' "$out"; else
  jq -r '
    (.calls[] | "# \(.action): \(.what)" + (if .action == "noop" then " (already matches; not sent)" else "" end),
                (if .action == "noop" then empty
                 elif .method == "DELETE" then "gh api -X DELETE \(.path)"
                 else "gh api -X \(.method) \(.path) --input - <<< \(.body | tojson | @sh)" end)),
    (.results[] | "# \(.result): \(.method) \(.path)" + (if .error then " (\(.error))" else "" end)),
    (.unmanaged_rulesets[] | "# unmanaged ruleset on GitHub, not in the policy (left alone): \(.)"),
    (.skipped_rules[] | "# skipped: rule \(.rule) of ruleset \(.ruleset), not sent: \(.why)"),
    (.unexpressed[] | "# NOT EXPRESSIBLE on GitHub, not enforced: \(.rule). \(.why) See \(.adr // "the policy").") ,
    (.app_bypass // empty | "# bypass actor: GitHub App \(.actor_id) (\(.actor_type), \(.bypass_mode)), on ruleset(s) \(.rulesets | join(", ")) (FACTORY_APP_ID)"),
    (if .mode == "dry-run" then
       "# dry run: \([.calls[] | select(.action != "noop")] | length) write(s) planned, none sent; --apply to send"
     else "# applied \([.results[] | select(.result == "ok")] | length) of \(.results | length) write(s)" end)
  ' <<<"$out"
fi
if jq -e '[.results[] | select(.result != "ok")] | length > 0' <<<"$out" >/dev/null; then exit 1; fi
