#!/usr/bin/env bash
# T9: the run loop (factory/bin/run.sh, factory/bin/lib/run.sh). Offline: a fixture origin from
# tests/fixtures/make-repo.sh that is both the clone's `origin` and the fake gh's git store, the
# node's clone, the fake gh (+ a `pr create` shim), the fake adlc (ralon-lock.sh's ticket store),
# cux, ralon, vetto, tamperguard and fleet (tests/fakes/), a fake `claude` for version-check, and a
# recording `sleep`. The clock is FACTORY_NOW.
# Acceptance 1 (one case per fleet reason: success, tamper, quota-paused, wall-clock,
# strikes-exhausted, flail, review-unavailable, anything-else), 2 argv, 3 resume, 4 no-transcript,
# 5 once; plus the paused claim's resume in place, the resume cap, a lost lock, the governor's
# verdicts, the dry run, slot guards and the fakes themselves. T12 acceptance 4: the bwrap
# shim on fleet's PATH only, and only at fleet pin 1.12.0 (case bwrap-shim). T14 acceptance 4: every
# needs-desk path comments the reason with the needs-desk marker before the label (desk_case,
# tamper, resume-cap, desk-marker). T17: tamperguard's policy is the claim's render of build.toml,
# which differs from the template only by existing absolute allow_read roots (I14; cases
# policy-render, policy-render-lib), a missing interpreter fails closed before the step (case
# policy-missing-root), and tamperguard's stderr is kept in the claim's log base (case tamper).
# T22: the real diff gates on the commit the node pushes, GATE_BASE...GATE_HEAD from the
# merge-base with origin/main, the ticket's scope and rails read from main's store (run_setup puts
# T-run there): tamperguard, rails-proof, scope-check all pass and the gated sha is pushed (success,
# argv); a rail edit or a path outside the scope → desk, nothing pushed (rails-fail, scope-fail,
# desk-marker); a lapsed-branch resume gates from main, not the lapsed tip (lapsed-range, acceptance
# 2); no adversarial-review on PATH → the loop does not start (no-adversarial-review).
# T23 acceptance 1 (node:G2): a built ticket pushes ONE commit over the merge-base with origin/main,
# fleet's final tree with all four trailers (Ticket, Node, Assisted-by, Signed-off-by); fleet's own
# commits never reach the origin but stay in the node's clone (success); a resumed pause and a
# lapsed branch are squashed the same way, their work kept in the tree (resume-in-place,
# lapsed-range).
# T28 (specs/factory-step3-v1 TB9): an Issue labeled `rebase-strike` (eject.sh's ejection: PR #7
# closed, its head E one ticket commit at refs/pull/7/head, T-run's last line in main's
# factory/ledger/ejections.jsonl). E applies cleanly → no fleet run, ONE commit of E's change on main
# (Factory-Outcome: rebased, Rebased-From: E), the same gates on main...it, a new PR whose outcome row
# says rebased, the hand-off also removes rebase-strike, .rebase result clean (rebase-clean); the gates
# really judge it (rebase-gated); a conflict → fleet from origin/main, --max-strikes the budget's
# (rebase-conflict); no record, the PR head unreadable or moved, not one single-parent commit on main,
# not the ticket's → ineligible, fleet from origin/main (rebase-ineligible); no label → the lapsed-branch
# claim unchanged (rebase-none); the rebase strike survives a PR retry and a pause (rebase-survives); a
# gate's desk takes rebase-strike too (rebase-gated); a malformed ledger line is skipped
# (rebase-malformed-line).
# T30 (specs/factory-step3-v1 TB11): the gate manifest. run_setup puts main's .adlc/config.json
# (securityMode unsigned-fallback, fleet.gate build + test) on main. After scope-check the node writes
# $LOGBASE.attest.json (action attest-note, before the lock check) and pushes it as a note on the
# pushed sha, in ONE atomic push with the branch (push ticket/<id>/<handle>, then push
# refs/notes/factory-attest): origin's note holds format factory-attest/1, unsigned-fallback, the
# ticket, node, adapter, outcome built, base the merge-base, head the pushed sha, its tree, fleet {run,
# strikes, doc_sha256}, gate_commands (build-test.sh --list of main's fleet.gate) = tests_run, the
# verdicts (tamperguard ok, rails-proof pass, scope pass) and the tamperguard JSON's hash; the note is
# the log file byte for byte and the PR body's "Gate manifest" sha256 is its sha256; the PR body has
# the rails-proof row and no gate-manifest-hashes list; the scratch ref
# refs/notes/factory-run/slot-<n> is gone from the clone (success, rebase-clean: outcome rebased,
# tests_run [], fleet run none, no fleet document). A PR that fails once: the slot state's
# pr_pending.attest is {format, sha256} only, the retry pushes no second note and its body carries the
# same sha256 (pr-open-once-fails). A second ticket grows the notes ref by one commit, the first note
# unchanged (attest-second-ticket). rails-fail, scope-fail, tamper and a lost lock push no note
# (rails-fail, scope-fail, tamper, lock-lost-before-push). The note's body (its gate_commands /
# tests_run / signing / tree keys, `/bin/sh`, the format string) never reaches the ledger, stdout or the
# slot state beyond pr_pending.attest.format (success, rebase-clean, pr-open-once-fails). main's
# config `{}` (no fleet.gate) → attest-note-failed, released attest-error, exit 1, nothing pushed, the
# lock released (attest-error).
# tamperguard is laid out as a uv tool (fake_uv): its own install dir, and a python reached through a
# version link, as on a real node.
set -euo pipefail
# shellcheck source=tests/fakes/lib.sh
. "$(dirname "$0")/fakes/lib.sh"
# shellcheck source=factory/bin/lib/desk-marker.sh
. "$REPO_ROOT/factory/bin/lib/desk-marker.sh"
RUN="$BIN/run.sh"
iso() { jq -nr --argjson e "$1" '$e | todate'; }
T0="$(jq -nr '"2026-10-25T12:00:00Z" | fromdateiso8601')"
MARK=PLANTED-PROMPT-TEXT-5e1f   # planted in the ticket, the Issue, fleet's transcript and tamperguard's findings

run_setup() {
  fakegh_setup
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 TZ=UTC
  export GIT_AUTHOR_NAME=node GIT_AUTHOR_EMAIL=node@fake GIT_COMMITTER_NAME=node GIT_COMMITTER_EMAIL=node@fake
  rm -rf "$FAKE_GH_GIT"
  # T-run in main's ticket store (adlc's file name): the diff gates read its scope and rails from the base;
  # main's .adlc/config.json is the store's (securityMode, fleet.gate): the attest note's gate commands (T30)
  printf '%s\n' 'main-file factory/policy/adapters.json {"claude-code": "2.1.280", "codex": null}' \
    'main-file .adlc/config.json {"securityMode": "unsigned-fallback", "fleet": {"gate": {"build": "true", "test": "true"}}}' \
    "main-file .adlc/tickets/t-run--$(printf %s T-run | sha256sum | cut -d' ' -f1).json"' {"id": "T-run", "title": "add hello.sh", "scope": ["hello.sh", "half.txt"], "rails": ["tests/rail/**"]}' \
    "node dev-box $((T0 - 7200)) active 2 dev-box" | tests/fixtures/make-repo.sh "$FAKE_GH_GIT"
  git clone -q "$FAKE_GH_GIT" "$WORLD/clone"
  export FACTORY_NOW="$T0" FAKE_GH_NOW="$T0" FACTORY_HOME="$WORLD/fh" FACTORY_MANIFEST="$WORLD/manifest.json"
  export FAKE_CUX_USAGE="$WORLD/usage.json" FAKE_CUX_LOG="$WORLD/cux.log" FAKE_FLEET_LOG="$WORLD/fleet.log"
  export FAKE_RALON_LOG="$WORLD/ralon.log" FAKE_VETTO_LOG="$WORLD/vetto.log" FAKE_TAMPERGUARD_LOG="$WORLD/tg.log"
  export FACTORY_ADLC="$FAKES_DIR/adlc" FACTORY_FLEET="$FAKES_DIR/fleet" FACTORY_SLEEP="$WORLD/bin/nap"
  export FACTORY_FLEET_PIN=1.12.0   # the fake copies fleet 1.12.0
  export FAKE_FLEET_TRANSCRIPT="worker said: $MARK" FAKE_TAMPERGUARD_DETAIL="assert True  # $MARK"
  export FAKE_ADLC_TICKETS='[{"id": "T-run", "title": "add hello.sh", "body": "Build hello.sh. '"$MARK"'", "rails": ["tests/rail/**"]}]'
  # The node's own login, made up: secret-scan.sh compares each push with it (ADR-0009). run.sh never sees the
  # HOME of whoever runs this test.
  export HOME="$WORLD/home"; unset GH_TOKEN GITHUB_TOKEN
  mkdir -p "$HOME/.claude"
  LOGIN="made-up/$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')+Zq9"
  jq -n --arg v "$LOGIN" '{claudeAiOauth: {accessToken: $v, scopes: ["user:inference"]}}' >"$HOME/.claude/.credentials.json"
  unset FAKE_FLEET_CONTENT FAKE_FLEET_MODE
  unset FAKE_FLEET_REASON FAKE_FLEET_REASONS FAKE_FLEET_FILE FAKE_TAMPERGUARD_VERDICT FAKE_FLEET_STRIKES FAKE_CLAUDE_VERSION
  : >"$FAKE_CUX_LOG"; : >"$FAKE_FLEET_LOG"; : >"$FAKE_RALON_LOG"; : >"$FAKE_VETTO_LOG"; : >"$FAKE_TAMPERGUARD_LOG"
  mkdir -p "$WORLD/bin" "$WORLD/prs"
  printf '#!/usr/bin/env bash\n[ "${1:-}" = --version ] && echo "${FAKE_CLAUDE_VERSION:-2.1.280} (Claude Code)"\n' >"$WORLD/bin/claude"
  printf '#!/usr/bin/env bash\necho "$1" >>"%s/naps"\n' "$WORLD" >"$WORLD/bin/nap"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$WORLD/bin/adversarial-review"   # fleet's review step: only its presence is checked
  # gh pr create is not in the fake gh: a shim records it (the body in prs/<n>.md) and opens the PR
  # in the fake's store, unless $WORLD/pr-create-fails holds a count > 0 (that many creates fail);
  # everything else goes to tests/fakes/gh.
  command cat >"$WORLD/bin/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-} \${2:-}" = "pr create" ]; then
  for a in "\$@"; do jq -n --arg a "\$a" '\$a'; done | jq -sc . >>"\$FAKE_GH_LOG"
  fails="\$(command cat "$WORLD/pr-create-fails" 2>/dev/null || echo 0)"   # T25: the next <n> creates fail
  if [ "\$fails" -gt 0 ]; then
    echo "\$((fails - 1))" >"$WORLD/pr-create-fails"
    echo "pull request create failed: HTTP 502 (injected)" >&2; exit 1
  fi
  shift 2; head="" base="" title="" body=""
  while [ \$# -gt 0 ]; do
    case "\$1" in
      --repo) [ "\$2" = "\$FAKE_GH_REPO" ] || { echo "no such repo" >&2; exit 1; }; shift ;;
      --head) head="\$2"; shift ;;
      --base) base="\$2"; shift ;;
      --title) title="\$2"; shift ;;
      --body-file) [ "\$2" = - ] && body="\$(command cat)" || body="\$(command cat "\$2")"; shift ;;
      *) echo "pr create shim: unsupported \$1" >&2; exit 1 ;;
    esac
    shift
  done
  [ -n "\$title" ] && [ -n "\$base" ] || { echo "pr create shim: needs --title and --base" >&2; exit 1; }
  git -C "\$FAKE_GH_GIT" rev-parse -q --verify "refs/heads/\$head" >/dev/null || { echo "pull request create failed: head \$head not found" >&2; exit 1; }
  n="\$(jq '[.issues[].number, (.pulls // [])[].number] | max + 1' "\$FAKE_GH_ISSUES")"
  printf '%s' "\$body" >"$WORLD/prs/\$n.md"
  tmp="\$(mktemp)"
  jq --argjson n "\$n" --arg h "\$head" --arg t "\$title" '.pulls = ((.pulls // []) + [{number: \$n, headRefName: \$h, state: "OPEN", createdAt: "2026-10-25T12:00:00Z", title: \$t}])' "\$FAKE_GH_ISSUES" >"\$tmp"
  mv "\$tmp" "\$FAKE_GH_ISSUES"
  echo "https://github.com/\$FAKE_GH_REPO/pull/\$n"
  exit 0
fi
exec "$FAKES_DIR/gh" "\$@"
EOF
  chmod +x "$WORLD/bin/claude" "$WORLD/bin/nap" "$WORLD/bin/adversarial-review" "$WORLD/bin/gh"
  # in-review, as the mirror creates it when the repo lacks it (mirror.sh); run.sh's hand-off adds it (T25)
  jq '.labels += ["in-review"]' "$FAKE_GH_ISSUES" >"$WORLD/labels.tmp" && mv "$WORLD/labels.tmp" "$FAKE_GH_ISSUES"
  export PATH="$WORLD/bin:$PATH"
  jq -n --arg seen "$(iso $((T0 - 600)))" '
    {handle: "dev-box", owner: "dev-box", os: "linux", cpu: 8, ram_gb: 16, slots: 2, heavy_gates: false,
     adapters: {"claude-code": "2.1.280"}, quota_tier: "pro", quota_cap: 0.4,
     quiet_hours: {tz: "UTC", start: "00:00", end: "00:00"}, accounts: 1, factory_version: "0.1.0",
     last_seen: $seen, status: "active"}' >"$FACTORY_MANIFEST"
  under_cap
  fakegh_issue 1 $((T0 - 86400)) ready,w:light "T-run: add hello.sh" \
    "$(printf '<!-- mirrored by factory/bin/mirror.sh -->\nTicket: T-run\nTicket-Hash: hash-T-run\n\nBuild hello.sh. %s\n' "$MARK")"
  WT="$WORLD/clone/.worktrees/T-run"
  fake_uv "$WORLD/uv"
}
fake_uv() {  # fake_uv <dir>: tamperguard as uv installs it under <dir>, and $WORLD/bin/tamperguard → it
  local u="$1"
  mkdir -p "$u/python/cpython-9.9.9-fake/bin" "$u/tools/tamperguard/bin"
  command cp "$(readlink -f "$(command -v bash)")" "$u/python/cpython-9.9.9-fake/bin/python9.9"   # the "interpreter"
  ln -sfn cpython-9.9.9-fake "$u/python/cpython-9.9-fake"
  ln -sf "$u/python/cpython-9.9-fake/bin/python9.9" "$u/tools/tamperguard/bin/python"
  printf '#!%s\nexec "%s/tamperguard" "$@"\n' "$u/tools/tamperguard/bin/python" "$FAKES_DIR" >"$u/tools/tamperguard/bin/tamperguard"
  chmod +x "$u/tools/tamperguard/bin/tamperguard"
  ln -sf "$u/tools/tamperguard/bin/tamperguard" "$WORLD/bin/tamperguard"
}
under_cap() {
  printf '{"a@example.invalid": {"polled_at": "%s", "five_hour": {"utilization": 10, "resets_at": "%s"}, "seven_day": {"utilization": 20, "resets_at": "%s"}}}\n' \
    "$(iso $((FACTORY_NOW - 60)))" "$(iso $((FACTORY_NOW + 3600)))" "$(iso $((FACTORY_NOW + 86400)))" >"$FAKE_CUX_USAGE"
}
loop() {  # loop <args>: run.sh --slot 1 --apply --json in the clone; sets RC, OUT (stdout), LAST (last line); stderr in $WORLD/err
  RC=0
  OUT="$(cd "$WORLD/clone" && "$RUN" --slot 1 --apply --json "$@" 2>"$WORLD/err")" || RC=$?
  LAST="$(tail -n1 <<<"$OUT")"
}
field() { jq -r "$1" <<<"$LAST"; }
lock() { fakegh_ref refs/locks/issue-1; }
pushed() { fakegh_ref "refs/heads/ticket/T-run/${1:-dev-box}"; }
comments() { jq -r '.issues[] | select(.number == 1) | .comments | length' "$FAKE_GH_ISSUES"; }
last_comment() { jq -r '.issues[] | select(.number == 1) | .comments[-1].body' "$FAKE_GH_ISSUES"; }
labels() { jq -r '.issues[] | select(.number == 1) | [.labels[].name] | sort | join(",")' "$FAKE_GH_ISSUES"; }
trailer() { git -C "$FAKE_GH_GIT" log -1 --format="%(trailers:key=$2,valueonly)" "$1" | sed '/^$/d'; }
fleet_calls() { wc -l <"$FAKE_FLEET_LOG" | tr -d ' '; }
# clone_commit <subject>: the commit objects with that subject in the node's clone, reachable or not
# (run.sh deletes fleet's local branches and keeps the run's tip under refs/factory/fleet/<run id>)
clone_commit() {
  local c
  git -C "$WORLD/clone" cat-file --batch-all-objects --batch-check='%(objecttype) %(objectname)' | sed -n 's/^commit //p' |
    while IFS= read -r c; do [ "$(git -C "$WORLD/clone" log -1 --format=%s "$c")" != "$1" ] || printf '%s\n' "$c"; done
}
on_origin() { git -C "$FAKE_GH_GIT" cat-file -e "$1^{commit}" 2>/dev/null; }
over_main() { git -C "$FAKE_GH_GIT" rev-list "$(git -C "$FAKE_GH_GIT" rev-parse main)..$1" | wc -l | tr -d ' '; }
no_mark() { ! grep -rqF "$MARK" "$@"; }
marker() { desk_marker_read "$(last_comment)"; }   # the needs-desk marker of the result comment
want_marker() { jq -cn --arg r "$1" --arg h "${2:-hash-T-run}" '{ticket: "T-run", hash: $h, reason: $r, node: "dev-box"}'; }
# T30: the attest note, as origin (the fake's git store) holds it
NREF=refs/notes/factory-attest
GATES='[{"key":"build","command":"true","argv":["/bin/sh","-c","true"]},{"key":"test","command":"true","argv":["/bin/sh","-c","true"]}]'
note_raw() { local b; b="$(git -C "$FAKE_GH_GIT" notes --ref="$NREF" list "$1" 2>/dev/null)" && git -C "$FAKE_GH_GIT" cat-file blob "$b"; }
note_sha() { note_raw "$1" | sha256sum | cut -d' ' -f1; }
no_notes() { ! git -C "$FAKE_GH_GIT" rev-parse -q --verify "$NREF" >/dev/null; }
no_attest() { [ "$(field '[.actions[] | select(startswith("attest-note") or startswith("push refs/notes/"))] | length')" = 0 ] && no_notes; }
logsha() { sha256sum "$FACTORY_HOME/run/logs/$(field .run_id).$1" | cut -d' ' -f1; }
pr_manifest_sha() { sed -nE 's/^Gate manifest: .*, sha256 `([0-9a-f]{64})`; attest-verify recomputes it in CI\.$/\1/p' "$1"; }
# note_body_absent <file>...: the note's body never lands there: its gate_commands / tests_run (the
# base's commands, `/bin/sh`), its signing and tree keys, the format string beyond pr_pending.attest
note_body_absent() { ! grep -qE '"(gate_commands|tests_run|signing|tree)"|/bin/sh|factory-attest/1' "$@"; }
# note_checks <outcome> <pr> <fleet {run, strikes, doc_sha256}>: the attest note on the pushed sha (T30)
note_checks() {
  local sha n tree body="$WORLD/prs/$2.md"; sha="$(pushed)"; n="$(note_raw "$sha" | jq -c . 2>/dev/null || true)"
  tree="$(git -C "$FAKE_GH_GIT" rev-parse "$sha^{tree}")"
  check "  T30: origin's $NREF holds one JSON note on the pushed sha" eq "$(jq -r type <<<"$n")" object
  check "  the note's keys are factory-attest/1's" eq "$(jq -c 'keys' <<<"$n")" \
    '["adapter","base","fleet","format","gate_commands","hashes","head","node","outcome","signing","tests_run","ticket","tree","verdicts"]'
  check "  format factory-attest/1, unsigned-fallback; ticket, node, adapter" \
    eq "$(jq -r '"\(.format) \(.signing) \(.ticket) \(.node) \(.adapter)"' <<<"$n")" "factory-attest/1 unsigned-fallback T-run dev-box claude-code@2.1.280"
  check "  outcome $1; base the merge-base (main), head the pushed sha, tree its tree" \
    eq "$(jq -r '"\(.outcome) \(.base) \(.head) \(.tree)"' <<<"$n")" "$1 $(git -C "$FAKE_GH_GIT" merge-base main "$sha") $sha $tree"
  check "  fleet $3" eq "$(jq -cS .fleet <<<"$n")" "$(jq -cS . <<<"$3")"
  check "  gate_commands: build-test.sh --list of main's fleet.gate" eq "$(jq -c .gate_commands <<<"$n")" "$GATES"
  check "  tests_run: $([ "$1" = built ] && echo 'the gate commands (fleet ran them)' || echo '[] (no fleet run)')" \
    eq "$(jq -c .tests_run <<<"$n")" "$([ "$1" = built ] && echo "$GATES" || echo '[]')"
  check "  verdicts: tamperguard ok (score, findings as the ledger's), rails-proof pass, scope pass" \
    eq "$(jq -cS .verdicts <<<"$n")" "$(jq -cS '{tamperguard, "rails-proof": "pass", scope: "pass"}' <<<"$LAST")"
  check "  hashes: the sha256 of the claim's tamperguard JSON" eq "$(jq -c .hashes <<<"$n")" "{\"tamperguard_json\":\"$(logsha tamperguard.json)\"}"
  check "  the note as pushed is the node's \$LOGBASE.attest.json, byte for byte" eq "$(note_sha "$sha")" "$(logsha attest.json)"
  check "  the PR body's gate-manifest sha256 is the note's" eq "$(pr_manifest_sha "$body")" "$(note_sha "$sha")"
  check "  the PR body names the note: ref, format, unsigned, the head" \
    grep -qF "Gate manifest: the attest note (\`$NREF\`, format \`factory-attest/1\`, unsigned) on \`${sha:0:12}\`, sha256" "$body"
  check "  the PR body has the rails-proof row, no gate-manifest-hashes list" \
    eval 'grep -qxF "| rails-proof | pass |" "$body" && ! grep -qF "Gate-manifest hashes" "$body"'
  check "  actions: attest-note after scope-check, before the lock check; branch then note pushed" \
    eq "$(field '[.actions[] | select(test("^(scope-check|attest-note|lock-owned|push )"))] | join(",")')" \
       "scope-check,attest-note,lock-owned,push ticket/T-run/dev-box,push $NREF"
  check "  the scratch notes ref is gone from the clone (no refs/notes/* at all there)" \
    eq "$(git -C "$WORLD/clone" for-each-ref --format='%(refname)' refs/notes)" ""
  printf '%s\n' "$OUT" >"$WORLD/stdout.txt"
  check "  the note's body is not in the ledger or stdout" note_body_absent "$FACTORY_HOME/run/ledger.jsonl" "$WORLD/stdout.txt"
  check "  (the node-local note file does match that grep, so it is not vacuous)" \
    eval '! note_body_absent "$FACTORY_HOME/run/logs/$(field .run_id).attest.json"'
}

case_success() {
  run_setup
  loop --once
  check "fleet success, both gates pass: exit 0" eq "$RC" 0
  check "  outcome built" eq "$(field .outcome)" built
  check "  pushed ticket/T-run/dev-box" eq "$(field .pushed.branch)" ticket/T-run/dev-box
  check "  the pushed tip is on the origin" eq "$(pushed)" "$(field .pushed.sha)"
  local main fmerge fwork
  main="$(git -C "$FAKE_GH_GIT" rev-parse main)"
  fmerge="$(clone_commit "Merge branch 'fleet/t-run' into fleet/run-$(field .fleet.run)")"
  fwork="$(clone_commit "feat(T-run): fleet worker build")"
  check "  exactly one commit over the merge-base with origin main (T23 acceptance 1)" eq "$(over_main "$(pushed)")" 1
  check "  its only parent is that merge-base, main" eq "$(git -C "$FAKE_GH_GIT" rev-list --parents -n1 "$(pushed)")" "$(pushed) $main"
  check "  its tree is fleet's final tree (the integration tip's)" \
    eq "$(git -C "$FAKE_GH_GIT" rev-parse "$(pushed)^{tree}")" "$(git -C "$WORLD/clone" rev-parse "$fmerge^{tree}")"
  check "  its subject names the ticket, the outcome and the node" \
    eq "$(git -C "$FAKE_GH_GIT" log -1 --format=%s "$(pushed)")" "factory: T-run built on dev-box"
  check "  one trailer paragraph: Factory-Outcome, Fleet-Run, Fleet-Strikes, Assisted-by, Ticket, Node, Signed-off-by" \
    eq "$(git -C "$FAKE_GH_GIT" log -1 --format=%B "$(pushed)" | git interpret-trailers --parse | cut -d: -f1 | tr '\n' ' ')" \
       "Factory-Outcome Fleet-Run Fleet-Strikes Assisted-by Ticket Node Signed-off-by "
  check "  trailers: Fleet-Run, Fleet-Strikes" \
    eq "$(trailer "$(pushed)" Fleet-Run) $(trailer "$(pushed)" Fleet-Strikes)" "$(field .fleet.run) 1"
  check "  fleet's worker commit and merge stay in the node's clone (one each, the merge of the worker)" \
    eq "$(wc -w <<<"$fmerge $fwork" | tr -d ' ') $(git -C "$WORLD/clone" rev-parse "$fmerge^2")" "2 $fwork"
  check "  and stay reachable in the node's log: refs/factory/fleet/<run id> is fleet's merge (never pushed)" \
    eq "$(git -C "$WORLD/clone" rev-parse -q --verify "refs/factory/fleet/$(field .run_id)") $(git -C "$FAKE_GH_GIT" for-each-ref refs/factory)" "$fmerge "
  check "  and never reach the origin (not reachable from the pushed ref, not even as objects)" \
    eq "$(on_origin "$fmerge" && echo merge)$(on_origin "$fwork" && echo worker)" ""
  check "  trailers: Ticket" eq "$(trailer "$(pushed)" Ticket)" T-run
  check "  trailers: Node" eq "$(trailer "$(pushed)" Node)" dev-box
  check "  trailers: Assisted-by" eq "$(trailer "$(pushed)" Assisted-by)" claude-code@2.1.280
  check "  trailers: Signed-off-by" eq "$(trailer "$(pushed)" Signed-off-by)" "node <node@fake>"
  check "  trailers: Factory-Outcome built" eq "$(trailer "$(pushed)" Factory-Outcome)" built
  check "  a PR from the branch" eq "$(jq -r '.pulls[0].headRefName' "$FAKE_GH_ISSUES")" ticket/T-run/dev-box
  check "  the PR number is in the record" eq "$(field .pr)" 2
  check "  the PR body carries the strikes and the gate verdicts" \
    grep -qF '| strikes | 1 of 2 |' "$WORLD/prs/2.md"
  check "  two comments: the claim and the result" eq "$(comments)" 2
  check "  the result comment names the branch and the PR" grep -qF 'PR #2' <<<"$(last_comment)"
  # T25: the PR is the claim from here; the hand-off labels the Issue in-review and releases the lock
  check "  the lock is released at the hand-off (T25), the Issue in-review" eq "$(lock)|$(labels)" "|in-review,w:light"
  check "  the worktree is gone" test ! -e "$WT"
  check "  fleet's local branches are gone" eq "$(git -C "$WORLD/clone" for-each-ref --format=x refs/heads/fleet | wc -l | tr -d ' ')" 0
  check "  no slot state left" test ! -e "$FACTORY_HOME/run/slot-1.json"
  check "  the ledger has the same line" eq "$(tail -n1 "$FACTORY_HOME/run/ledger.jsonl")" "$LAST"
  check "  the gates ran on the pushed commit, from main: .gate_base is origin main" \
    eq "$(field .gate_base)" "$(git -C "$FAKE_GH_GIT" rev-parse main)"
  check "  the pushed sha is the gated one (.gate_head)" eq "$(pushed)" "$(field .gate_head)"
  check "  tamperguard ok, rails-proof pass, scope-check pass" \
    eq "$(field '"\(.tamperguard.verdict) \(.rails_proof) \(.scope_check)"')" "ok pass pass"
  check "  in that order, then the attest note, before the push of the branch and the note (T30)" \
    eq "$(field '[.actions[] | select(test("^(tamperguard|rails-proof|scope-check|attest-note|push )"))] | join(",")')" \
       "tamperguard,rails-proof,scope-check,attest-note,push ticket/T-run/dev-box,push refs/notes/factory-attest"
  check "  the real scripts passed (their stderr in the claim's log base)" \
    eval 'grep -qF "rails-proof: pass" "$FACTORY_HOME/run/logs/$(field .run_id).rails.err" &&
          grep -qF "scope-check: pass" "$FACTORY_HOME/run/logs/$(field .run_id).scope.err"'
  check "  no nap under --once" test ! -e "$WORLD/naps"
  note_checks built 2 "$(jq -cn --arg r "$(field .fleet.run)" --arg d "$(logsha fleet.json)" '{run: $r, strikes: 1, doc_sha256: $d}')"
}

gate_desk() {  # gate_desk <reason>: a diff gate failed on the gated commit: desk, nothing pushed
  check "  outcome desk, reason $1, the loop goes on" eq "$RC $(field '"\(.outcome) \(.reason)"')" "0 desk $1"
  check "  nothing pushed to the origin, no PR" \
    eq "$(git -C "$FAKE_GH_GIT" for-each-ref --format=x refs/heads/ticket | wc -l | tr -d ' ') $(jq '.pulls // [] | length' "$FAKE_GH_ISSUES")" "0 0"
  check "  tamperguard ran first (ok), on the same range" \
    eq "$(field .tamperguard.verdict) $(jq -r '.[1]' "$FAKE_TAMPERGUARD_LOG")" "ok $(field .gate_base)...$(field .gate_head)"
  check "  labeled needs-desk, ready removed" eq "$(labels)" in-progress,needs-desk,w:light
  check "  the comment ends in the needs-desk marker, reason $1" eq "$(marker)" "$(want_marker "$1")"
  check "  the comment says nothing was pushed" grep -qF 'Nothing pushed.' <<<"$(last_comment)"
  check "  the lock is released, the worktree gone, no slot state" \
    eq "$(lock)$([ -e "$WT" ] && echo kept)$([ -e "$FACTORY_HOME/run/slot-1.json" ] && echo state)" ""
  check "  no attest note written or pushed (T30): no attest-note action, origin has no $NREF" \
    no_attest
}

case_scope_fail() {
  run_setup
  export FAKE_FLEET_FILE=outside.sh
  loop --once
  check "fleet built outside.sh, the ticket's scope is [hello.sh, half.txt]: scope-check fails" eq "$(field .scope_check)" fail
  check "  rails-proof passed first" eq "$(field .rails_proof)" pass
  check "  scope-check named the path" grep -qxF '  outside.sh' "$FACTORY_HOME/run/logs/$(field .run_id).scope.err"
  gate_desk scope-fail
}

case_rails_fail() {
  run_setup
  export FAKE_FLEET_FILE=tests/rail/x
  loop --once
  check "fleet wrote tests/rail/x, a rail of the ticket (tests/rail/**): rails-proof fails" eq "$(field .rails_proof)" fail
  check "  scope-check never ran" eq "$(field '.scope_check, (.actions | index("scope-check"))' | tr '\n' ' ')" "null null "
  gate_desk rails-fail
}

case_no_adversarial_review() {
  run_setup
  rm -f "$WORLD/bin/adversarial-review"
  loop --once
  check "adversarial-review not on PATH: exit 1, the loop does not start" eq "$RC $OUT" "1 "
  check "  it says why" grep -qF 'adversarial-review not found on PATH' "$WORLD/err"
  check "  no claim, no fleet, no governor read, no \$FACTORY_HOME/run" \
    eq "$(lock)|$(fakegh_calls '.[0] == "api"')|$(fleet_calls)|$(wc -l <"$FAKE_CUX_LOG" | tr -d ' ')|$([ -e "$FACTORY_HOME/run" ] && echo run)" "|0|0|0|"
}

case_tamper() {
  run_setup
  export FAKE_TAMPERGUARD_VERDICT=tamper
  loop --once
  check "tamperguard says tamper: exit 0, the loop goes on" eq "$RC" 0
  check "  outcome desk, reason tamper" eq "$(field '"\(.outcome) \(.reason)"')" "desk tamper"
  check "  verdict, score and finding count only" eq "$(jq -c .tamperguard <<<"$LAST")" '{"verdict":"tamper","score":10,"findings":1}'
  check "  rails-proof and scope-check never ran" eq "$(field '[.rails_proof, .scope_check, (.actions | index("rails-proof"), index("scope-check"))] | unique | tojson')" "[null]"
  check "  nothing pushed" test -z "$(pushed)"
  check "  no attest note written or pushed (T30): no attest-note action, origin has no $NREF" no_attest
  check "  labeled needs-desk, ready removed" eq "$(labels)" in-progress,needs-desk,w:light
  check "  the comment ends in the needs-desk marker, reason tamper" eq "$(marker)" "$(want_marker tamper)"
  check "  the lock is released" test -z "$(lock)"
  check "  the comment says nothing was pushed" grep -qF 'Nothing pushed.' <<<"$(last_comment)"
  jq -r '.issues[].comments[].body' "$FAKE_GH_ISSUES" >"$WORLD/comments.txt"; printf '%s\n' "$OUT" >"$WORLD/stdout.txt"
  check "  no finding text left the node (comments, ledger, stdout)" \
    no_mark "$WORLD/comments.txt" "$FACTORY_HOME/run/ledger.jsonl" "$WORLD/stdout.txt"
  export FAKE_TAMPERGUARD_VERDICT=error
  run_setup; export FAKE_TAMPERGUARD_VERDICT=error
  loop --once
  check "tamperguard itself fails: exit 1 (no false green), nothing pushed" eq "$RC:$(field .reason):$(pushed)" 1:tamperguard-error:
  check "  its stderr is kept in the claim's log base, next to its JSON" \
    grep -qxF 'Traceback (most recent call last): injected' "$FACTORY_HOME/run/logs/$(field .run_id).tamperguard.err"
}

toml_flat() {  # toml_flat <file>: one `[table] key = value` line per assignment; comments and blanks dropped
  awk '/^[[:space:]]*(#|$)/ { next }
       /^[[:space:]]*\[/ { t = $0; sub(/[[:space:]]*(#.*)?$/, "", t); sub(/^[[:space:]]+/, "", t); next }
       { k = $0; sub(/[[:space:]]*=.*/, "", k); sub(/^[[:space:]]+/, "", k)
         v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v); print t " " k " = " v }' "$1"
}
allow_read() { toml_flat "$1" | sed -n 's/^\[filesystem\] allow_read = //p'; }
i14() {  # i14 <render> <extra root>...: the render differs from build.toml only by these allow_read roots
  local tpl="$REPO_ROOT/factory/policy/build.toml" r t extra home
  t="$(allow_read "$tpl")"
  check "I14: every table and key but [filesystem] allow_read is the template's" \
    eq "$(toml_flat "$1" | grep -v '^\[filesystem\] allow_read = ')" "$(toml_flat "$tpl" | grep -v '^\[filesystem\] allow_read = ')"
  check "  [network] unchanged, allow_write unchanged" \
    eq "$(toml_flat "$1" | grep -E '^\[network\]|allow_write')" "$(printf '%s\n' '[filesystem] allow_write = ["$PROJECT", "$HOME/.factory/cache"]' '[network] mode = "off"')"
  check "  allow_read starts with the template's own entries" eq "$(allow_read "$1" | jq -c --argjson t "$t" '.[0:($t | length)] == $t')" true
  extra="$(allow_read "$1" | jq -r --argjson t "$t" '.[($t | length):][]')"
  check "  the extra roots are exactly the step's" eq "$extra" "$(printf '%s\n' "${@:2}")"
  # shellcheck disable=SC2034  # read inside the eval string below
  home="$(cd "$HOME" && pwd -P)"
  while IFS= read -r r; do
    check "  $r: absolute, an existing directory, not \$HOME or above it" \
      eval '[[ "$r" == /* ]] && [ -d "$r" ] && [[ "$home/" != "${r%/}/"* ]]'
  done <<<"$extra"
}

case_policy_render() {
  run_setup
  loop --once
  local render g u
  render="$FACTORY_HOME/run/policy/$(field .run_id).build.toml"
  g="$(cd "$WORLD/clone/.git" && pwd -P)"; u="$(cd "$WORLD/uv" && pwd -P)"
  check "the claim's render is kept under \$FACTORY_HOME/run/policy/<run id>.build.toml, and vetto read it" \
    eq "$(test -f "$render" && echo kept) $(jq -r '.[3]' "$FAKE_VETTO_LOG")" "kept $render"
  check "  the step ran under it: built" eq "$RC $(field .outcome) $(field '.actions | index("policy-render") < index("tamperguard")')" "0 built true"
  i14 "$render" "$g" "$u/tools/tamperguard" "$u/python/cpython-9.9.9-fake"
  # a joined node: tamperguard under $FACTORY_HOME/uv (join.sh's UV_TOOL_DIR, UV_PYTHON_INSTALL_DIR),
  # its link in $FACTORY_HOME/bin. The tool and python roots fall inside $FACTORY_HOME/uv and are dropped.
  run_setup
  mkdir -p "$FACTORY_HOME/bin"
  fake_uv "$FACTORY_HOME/uv"
  rm -rf "$WORLD/uv"
  loop --once
  render="$FACTORY_HOME/run/policy/$(field .run_id).build.toml"
  check "joined-node layout: built" eq "$RC $(field .outcome)" "0 built"
  i14 "$render" "$(cd "$WORLD/clone/.git" && pwd -P)" "$(cd "$FACTORY_HOME/bin" && pwd -P)" "$(cd "$FACTORY_HOME/uv" && pwd -P)"
}

case_policy_missing_root() {
  run_setup
  rm -rf "$WORLD/uv/python/cpython-9.9.9-fake"   # the version link now dangles
  loop --once
  check "tamperguard's interpreter dir is gone: exit 1, tamperguard-error (no false green)" \
    eq "$RC $(field '"\(.outcome) \(.reason)"')" "1 released tamperguard-error"
  check "  the render failed and the step never ran" \
    eq "$(field '[.actions[] | select(test("^(policy-render|policy-render-failed|tamperguard)$"))] | join(",")')" policy-render-failed
  check "  no vetto session, no tamperguard call, no render" \
    eq "$(wc -l <"$FAKE_VETTO_LOG" | tr -d ' ') $(wc -l <"$FAKE_TAMPERGUARD_LOG" | tr -d ' ') $(ls "$FACTORY_HOME/run/policy" 2>/dev/null | wc -l | tr -d ' ')" "0 0 0"
  check "  the reason is in the claim's tamperguard.err" \
    grep -qF "policy-render: interpreter $WORLD/uv/tools/tamperguard/bin/python does not resolve to an executable" \
      "$FACTORY_HOME/run/logs/$(field .run_id).tamperguard.err"
  check "  rails-proof and scope-check never ran, nothing pushed, the lock released" \
    eq "$(field '.actions | index("rails-proof"), index("scope-check")' | tr '\n' ' ')|$(pushed)|$(lock)" "null null ||"
}

case_policy_render_lib() {
  run_setup
  # shellcheck source=factory/bin/lib/policy-render.sh
  . "$BIN/lib/policy-render.sh"
  local tpl="$REPO_ROOT/factory/policy/build.toml" out="$WORLD/out.toml" d="$WORLD/d1" rc r
  mkdir -p "$d"
  policy_render "$tpl" "$out" "$d" "$d"
  check "policy_render: a root given twice is rendered once" eq "$(allow_read "$out")" "$(jq -cn --arg d "$d" '["$HOME/.factory/cache", $d]')"
  for r in "$HOME" / "$HOME/.." relative "$WORLD/none"; do
    rm -f "$out"; rc=0; policy_render "$tpl" "$out" "$d" "$r" 2>/dev/null || rc=$?
    check "  root '$r' is refused, nothing written" eq "$rc $(test -e "$out" && echo written)" "1 "
  done
  printf '[filesystem]\nallow_read = [\n  "$HOME/x",\n]\n' >"$WORLD/multi.toml"
  printf '[metadata]\nallow_read = ["x"]\n[filesystem]\nallow_write = ["$PROJECT"]\n' >"$WORLD/elsewhere.toml"
  for r in multi elsewhere; do
    rm -f "$out"; rc=0; policy_render "$WORLD/$r.toml" "$out" "$d" 2>/dev/null || rc=$?
    check "  a template whose [filesystem] has no one-line allow_read ($r) is refused" eq "$rc $(test -e "$out" && echo written)" "1 "
  done
  mkdir -p "$WORLD/py/bin" "$WORLD/tools/a/bin" "$WORLD/tools/b/bin"
  command cp "$(readlink -f "$(command -v bash)")" "$WORLD/py/bin/fakepy"
  printf '#!/usr/bin/env fakepy\n' >"$WORLD/tools/a/bin/tg-env"
  printf 'echo no interpreter line\n' >"$WORLD/tools/b/bin/tg-none"
  chmod +x "$WORLD/tools/a/bin/tg-env" "$WORLD/tools/b/bin/tg-none"
  r="$(PATH="$WORLD/tools/a/bin:$WORLD/py/bin:$PATH" policy_roots "$WORLD/clone" "$WORLD/no-fh" tg-env)"
  check "policy_roots: #!/usr/bin/env <name> resolves the interpreter through PATH" \
    eq "$r" "$(printf '%s\n' "$(cd "$WORLD/clone/.git" && pwd -P)" "$(cd "$WORLD/tools/a" && pwd -P)" "$(cd "$WORLD/py" && pwd -P)")"
  rc=0; PATH="$WORLD/tools/b/bin:$PATH" policy_roots "$WORLD/clone" "$WORLD/no-fh" tg-none >/dev/null 2>&1 || rc=$?
  check "  a tool with no #! line fails" eq "$rc" 1
  rc=0; PATH="$WORLD/tools/a/bin:$WORLD/py/bin:$PATH" policy_roots "$WORLD/not-a-repo" "$WORLD/no-fh" tg-env >/dev/null 2>&1 || rc=$?
  check "  no git dir fails" eq "$rc" 1
  rc=0; policy_roots "$WORLD/clone" "$WORLD/no-fh" no-such-tool-5e1f >/dev/null 2>&1 || rc=$?
  check "  a tool not on PATH fails" eq "$rc" 1
}

pause_case() {  # pause_case <reason> <expected sleep>
  run_setup
  export FAKE_FLEET_REASON="$1"
  loop --once
  check "$1: exit 0" eq "$RC" 0
  check "  outcome paused, reason $1" eq "$(field '"\(.outcome) \(.reason)"')" "paused $1"
  check "  the partial branch is pushed" test -n "$(pushed)"
  check "  its tip records the reason and the strikes" eq "$(trailer "$(pushed)" Fleet-Reason) $(trailer "$(pushed)" Fleet-Strikes)" "$1 1"
  check "  on top of fleet's worker branch" eq "$(git -C "$FAKE_GH_GIT" log -1 --format=%s "$(pushed)^")" "feat(T-run): fleet worker build"
  check "  the lock is kept" test -n "$(lock)"
  check "  and was heartbeated (heartbeat.sh force-updated it)" eq "$(fakegh_calls '.[0] == "api" and (.[1:] | index("PATCH")) and any(.[]; test("git/refs/locks/issue-1$"))')" 1
  check "  the worktree is kept for the resume" test -d "$WT"
  check "  the slot state names the claim" eq "$(jq -r '"\(.issue) \(.ticket) \(.resumes)"' "$FACTORY_HOME/run/slot-1.json")" "1 T-run 1"
  check "  no result comment (the claim comment only), no label" eq "$(comments) $(labels)" "1 in-progress,ready,w:light"
  check "  sleep $2 s" eq "$(field .sleep_seconds)" "$2"
}
case_quota_paused() { pause_case quota-paused 600; }
case_wall_clock() { pause_case wall-clock 0; }

case_resume_in_place() {
  run_setup
  export FAKE_FLEET_REASONS="quota-paused success"
  loop --once
  local first lock0 partial
  first="$(jq -c '.argv' "$FAKE_FLEET_LOG")"
  lock0="$(lock)"
  partial="$(pushed)"
  FACTORY_NOW=$((T0 + 3700)) FAKE_GH_NOW=$((T0 + 3700)); under_cap
  loop --once
  check "a paused claim resumes: exit 0, built" eq "$RC $(field .outcome)" "0 built"
  check "  no new claim (no second lock POST, the claim comment is still the first)" \
    eq "$(fakegh_calls '.[0] == "api" and any(.[]; . == "ref=refs/locks/issue-1")')" 1
  check "  the governor was asked again" eq "$(field .governor.action)" claim
  check "  the lock was heartbeated before it (60 min passed)" test "$(lock)" != "$lock0"
  check "  fleet got the identical argv" eq "$(jq -sc '.[1].argv' "$FAKE_FLEET_LOG")" "$first"
  check "  in the same worktree" eq "$(jq -sr '.[1].cwd == .[0].cwd' "$FAKE_FLEET_LOG")" true
  check "  fleet's strikes carried over (resume reconciliation)" eq "$(field .fleet.strikes)" 2
  local fmerge; fmerge="$(clone_commit "Merge branch 'fleet/t-run' into fleet/run-$(field .fleet.run)")"
  check "  fleet resumed on the partial work (the partial's worker commit is under fleet's merge, in the clone)" \
    eq "$(git -C "$WORLD/clone" merge-base --is-ancestor "$partial^" "$fmerge" && echo yes)" yes
  check "  the push replaces the partial branch with ONE commit on main, fleet's final tree" \
    eval '[ "$(over_main "$(pushed)")" = 1 ] && [ "$(git -C "$FAKE_GH_GIT" rev-parse "$(pushed)^")" = "$(git -C "$FAKE_GH_GIT" rev-parse main)" ] &&
          [ "$(git -C "$FAKE_GH_GIT" rev-parse "$(pushed)^{tree}")" = "$(git -C "$WORLD/clone" rev-parse "$fmerge^{tree}")" ]'
  check "  the partial's commits are not in the pushed range" \
    eq "$(git -C "$FAKE_GH_GIT" rev-list "main..$(pushed)" | grep -cxF -e "$partial" -e "$(git -C "$FAKE_GH_GIT" rev-parse "$partial^")" || true)" 0
}

case_resume_cap() {
  run_setup
  export FAKE_FLEET_REASON=wall-clock
  for _ in 1 2 3; do loop --once; done
  check "three wall-clock pauses: still paused" eq "$(field .outcome) $(jq -r .resumes "$FACTORY_HOME/run/slot-1.json")" "paused 3"
  loop --once
  check "the fourth is handled as strikes-exhausted: desk" eq "$(field '"\(.outcome) \(.reason)"')" "desk wall-clock"
  check "  the cap is in the record" eq "$(field .note)" "resume cap 3 reached"
  check "  labeled needs-desk, lock released, worktree gone" \
    eq "$(labels) $(lock) $([ -e "$WT" ] && echo kept || echo gone)" "in-progress,needs-desk,w:light  gone"
  check "  the marker carries the Ticket-Hash read at claim time, across the resumes (slot state)" \
    eq "$(marker)" "$(want_marker wall-clock)"
}

case_lock_lost() {
  run_setup
  export FAKE_FLEET_REASON=quota-paused
  loop --once
  git -C "$FAKE_GH_GIT" update-ref -d refs/locks/issue-1
  FACTORY_NOW=$((T0 + 3700)) FAKE_GH_NOW=$((T0 + 3700)); under_cap
  loop --once
  check "the paused claim's lock vanished (janitor): outcome lock-lost" eq "$(field .outcome)" lock-lost
  check "  fleet did not run again" eq "$(fleet_calls)" 1
  check "  the worktree and the slot state are gone" eq "$([ -e "$WT" ] && echo kept)$([ -e "$FACTORY_HOME/run/slot-1.json" ] && echo state)" ""
  check "  no lock was re-created" test -z "$(lock)"
}

# T25: the hand-off. A built ticket's PR is the claim: the Issue goes in-review, the lock is released.
handoff_checks() {  # handoff_checks: the hand-off after the PR was opened (outcome built)
  check "  outcome built, a PR from ticket/T-run/dev-box in the record" \
    eq "$(field '"\(.outcome) \(.pr)"') $(jq -r --argjson p "$(field .pr)" '.pulls[] | select(.number == $p) | .headRefName' "$FAKE_GH_ISSUES")" \
       "built 2 ticket/T-run/dev-box"
  check "  the lock ref is gone" test -z "$(lock)"
  check "  the Issue is in-review, neither ready nor in-progress" eq "$(labels)" in-review,w:light
  check "  one label edit: add in-review, remove ready,in-progress" \
    eq "$(jq -sc 'map(select(.[0:2] == ["issue", "edit"] and (index("in-review") != null)) | .[5:])' "$FAKE_GH_LOG")" \
       '[["--add-label","in-review","--remove-label","ready,in-progress"]]'
  check "  actions: pr-open, comment, label-in-review, release-lock, in that order" \
    eq "$(field '[.actions[] | select(IN("pr-open", "comment", "label-in-review", "release-lock"))] | join(",")')" \
       pr-open,comment,label-in-review,release-lock
  check "  no keep-lock, no slot state, the worktree gone" \
    eq "$(field '.actions | index("keep-lock")')$([ -e "$FACTORY_HOME/run/slot-1.json" ] && echo state)$([ -e "$WT" ] && echo kept)" null
  check "  the result comment names the PR" grep -qF 'PR #2' <<<"$(last_comment)"
}

case_success_handoff() {
  run_setup
  loop --once
  check "all gates pass: exit 0, the lock checked (heartbeat dry run) before the push" \
    eq "$RC $(field '.actions | (index("lock-owned") < index("push ticket/T-run/dev-box"))')" "0 true"
  handoff_checks
}

case_lock_lost_before_push() {
  # a ralon shim takes the lock away while fleet runs: <how> is gone (the janitor) or other (another node's)
  local how other
  for how in gone other; do
    run_setup
    fakegh_lock 1 other-node $((T0 - 60)); other="$(lock)"; git -C "$FAKE_GH_GIT" update-ref -d refs/locks/issue-1
    printf '#!/usr/bin/env bash\nrc=0; "%s/ralon" "$@" || rc=$?\nif [ "$1 $2" = "run -C" ]; then\n  if [ %s = gone ]; then git -C "$FAKE_GH_GIT" update-ref -d refs/locks/issue-1; else git -C "$FAKE_GH_GIT" update-ref refs/locks/issue-1 %s; fi\nfi\nexit "$rc"\n' \
      "$FAKES_DIR" "$how" "$other" >"$WORLD/bin/ralon"
    chmod +x "$WORLD/bin/ralon"
    loop --once
    check "the lock is $how after fleet, all gates pass: exit 0, outcome lock-lost" eq "$RC $(field '"\(.outcome) \(.reason)"')" "0 lock-lost lock-lost"
    check "  the lock check said so after the gates and the attest note (T30)" \
      eq "$(field '[.actions[] | select(test("^(scope-check|attest-note|lock-owned|lock-lost|push )"))] | join(",")')" scope-check,attest-note,lock-lost
    check "  the note stays on the node: origin has no $NREF" no_notes
    check "  nothing pushed to ticket/T-run/*, no PR" \
      eq "$(git -C "$FAKE_GH_GIT" for-each-ref --format=x refs/heads/ticket | wc -l | tr -d ' ') $(jq '.pulls // [] | length' "$FAKE_GH_ISSUES") $(field .pushed)" "0 0 null"
    check "  no comment beyond the claim's, no label edit (the claim's labels)" eq "$(comments) $(labels)" "1 in-progress,ready,w:light"
    check "  no issue edit after the claim" \
      eq "$(jq -sc 'map(select(.[0:2] == ["issue", "edit"] and (index("in-review") != null or index("needs-desk") != null))) | length' "$FAKE_GH_LOG")" 0
    check "  the lock is left as it is (not released, not re-created)" eq "$(lock)" "$([ "$how" = other ] && echo "$other")"
    check "  the worktree and the slot state are gone" eq "$([ -e "$WT" ] && echo kept)$([ -e "$FACTORY_HOME/run/slot-1.json" ] && echo state)" ""
  done
}

case_pr_open_once_fails() {
  run_setup
  echo 1 >"$WORLD/pr-create-fails"
  loop --once
  local sha; sha="$(field .pushed.sha)"
  check "gh pr create fails once: exit 0, outcome pr-pending" eq "$RC $(field .outcome)" "0 pr-pending"
  check "  the gated sha was pushed, no PR" eq "$(pushed) $(jq '.pulls // [] | length' "$FAKE_GH_ISSUES")" "$sha 0"
  check "  actions: pr-open-failed, keep-lock" eq "$(field '[.actions[] | select(IN("pr-open-failed", "keep-lock", "release-lock", "comment"))] | join(",")')" pr-open-failed,keep-lock
  check "  the slot state holds pr_pending (tries 1, the pushed sha)" \
    eq "$(jq -c '[.pr_pending.tries, .pr_pending.sha == "'"$sha"'"]' "$FACTORY_HOME/run/slot-1.json")" '[1,true]'
  check "  the lock is kept, the Issue's labels untouched, no result comment" eq "$(test -n "$(lock)" && echo kept) $(labels) $(comments)" "kept in-progress,ready,w:light 1"
  check "  the worktree is gone (the pushed sha is all the PR needs)" test ! -e "$WT"
  check "  T30: the note went out with the branch: origin's $NREF has it on the pushed sha" eq "$(note_raw "$sha" | jq -r .head)" "$sha"
  check "  the slot state's pr_pending.attest is the note's format and sha256 only" \
    eq "$(jq -c .pr_pending.attest "$FACTORY_HOME/run/slot-1.json")" "$(jq -cn --arg h "$(note_sha "$sha")" '{format: "factory-attest/1", sha256: $h}')"
  jq 'del(.pr_pending.attest)' "$FACTORY_HOME/run/slot-1.json" >"$WORLD/slot-rest.json"
  check "  the note's body is not in the slot state (beyond that) or the ledger" note_body_absent "$WORLD/slot-rest.json" "$FACTORY_HOME/run/ledger.jsonl"
  loop --once
  check "the next iteration retries the PR: exit 0, pr-retry on the pushed sha" \
    eq "$RC $(field '"\(.actions[0]) \(.pr_retry.sha)"')" "0 pr-retry $sha"
  check "  the lock checked first, then the PR opened; fleet did not run again" \
    eq "$(field '.actions | index("lock-owned") < index("pr-open")') $(fleet_calls)" "true 1"
  check "  no second note, no second push of it; the retried PR body carries the note's sha256 (from the slot state)" \
    eq "$(field '[.actions[] | select(startswith("attest-note") or startswith("push "))] | length') $(git -C "$FAKE_GH_GIT" rev-list --count "$NREF") $(pr_manifest_sha "$WORLD/prs/2.md")" \
       "0 1 $(note_sha "$sha")"
  handoff_checks
}

case_attest_error() {
  # T30: main's .adlc/config.json has no fleet.gate (build-test.sh --list refuses it): no note can be written
  run_setup
  main_moves "store: no fleet.gate" .adlc/config.json '{}'
  loop --once
  check "no fleet.gate on main: exit 1 (the slot stops), outcome released, reason attest-error" \
    eq "$RC $(field '"\(.outcome) \(.reason)"')" "1 released attest-error"
  check "  every gate passed first, then attest-note-failed; no lock check, no push" \
    eq "$(field '[.actions[] | select(test("^(tamperguard|rails-proof|scope-check|attest-note|lock-|push)"))] | join(",")')" \
       tamperguard,rails-proof,scope-check,attest-note-failed
  check "  nothing pushed: no ticket branch, no $NREF, no PR on the origin" \
    eq "$(git -C "$FAKE_GH_GIT" for-each-ref --format=x refs/heads/ticket | wc -l | tr -d ' ') $(no_notes && echo none) $(jq '.pulls // [] | length' "$FAKE_GH_ISSUES") $(field .pushed)" \
       "0 none 0 null"
  check "  the claim released: the lock gone, the comment names attest-error, no needs-desk" \
    eq "$(lock)|$(grep -c 'reason `attest-error`' <<<"$(last_comment)")|$(labels)" "|1|in-progress,ready,w:light"
  check "  the worktree is gone, no slot state, no scratch notes ref in the clone" \
    eq "$([ -e "$WT" ] && echo kept)$([ -e "$FACTORY_HOME/run/slot-1.json" ] && echo state)$(git -C "$WORLD/clone" for-each-ref refs/notes)" ""
}

case_attest_second_ticket() {
  # T30: a second ticket's note grows origin's notes ref from its tip; the first ticket's note stays
  run_setup
  loop --once
  local first second n1 tick
  first="$(pushed)"; n1="$(note_raw "$first")"
  tick=".adlc/tickets/t-two--$(printf %s T-two | sha256sum | cut -d' ' -f1).json"
  main_moves "store: T-two" "$tick" '{"id": "T-two", "title": "add hello.sh too", "scope": ["hello.sh"], "rails": ["tests/rail/**"]}'
  FAKE_ADLC_TICKETS="$(jq -c '. + [{id: "T-two", title: "add hello.sh too", body: "Build hello.sh too.", rails: ["tests/rail/**"]}]' <<<"$FAKE_ADLC_TICKETS")"
  fakegh_issue 3 $((T0 - 3600)) ready,w:light "T-two: add hello.sh too" \
    "$(printf '<!-- mirrored by factory/bin/mirror.sh -->\nTicket: T-two\nTicket-Hash: hash-T-two\n\nBuild hello.sh too.\n')"
  loop --once
  second="$(fakegh_ref refs/heads/ticket/T-two/dev-box)"
  check "a second ticket (T-two, Issue #3) on the same node: built, pushed ticket/T-two/dev-box" \
    eq "$RC $(field '"\(.outcome) \(.ticket) \(.pushed.sha)"')" "0 built T-two $second"
  check "  origin's $NREF holds two notes: on the first ticket's sha and the second's" \
    eq "$(git -C "$FAKE_GH_GIT" notes --ref="$NREF" list | cut -d' ' -f2 | sort)" "$(printf '%s\n' "$first" "$second" | sort)"
  check "  the first ticket's note is unchanged" eq "$(note_raw "$first")" "$n1"
  check "  the second note is T-two's, on its sha, its base the moved main" \
    eq "$(note_raw "$second" | jq -r '"\(.ticket) \(.head) \(.base)"')" "T-two $second $(omain)"
  check "  the notes ref grew by one commit on the first (two commits, a line)" \
    eq "$(git -C "$FAKE_GH_GIT" rev-list --count "$NREF") $(git -C "$FAKE_GH_GIT" rev-list --parents -n1 "$NREF" | wc -w | tr -d ' ')" "2 2"
  check "  the PR body's sha256 is the second note's" eq "$(pr_manifest_sha "$WORLD/prs/$(field .pr).md")" "$(note_sha "$second")"
  check "  no scratch notes ref left in the clone" eq "$(git -C "$WORLD/clone" for-each-ref refs/notes)" ""
}

case_pr_open_twice_fails() {
  run_setup
  echo 2 >"$WORLD/pr-create-fails"
  loop --once
  check "gh pr create fails: pr-pending" eq "$(field .outcome)" pr-pending
  loop --once
  check "and fails again on the retry: exit 0, outcome desk, reason pr-open-failed" \
    eq "$RC $(field '"\(.outcome) \(.reason)"')" "0 desk pr-open-failed"
  check "  no PR, the pushed branch stays" eq "$(jq '.pulls // [] | length' "$FAKE_GH_ISSUES") $(test -n "$(pushed)" && echo pushed)" "0 pushed"
  check "  labeled needs-desk, ready removed" eq "$(labels)" in-progress,needs-desk,w:light
  check "  the comment ends in the needs-desk marker, reason pr-open-failed" eq "$(marker)" "$(want_marker pr-open-failed)"
  check "  the lock is released, no slot state" eq "$(lock)$([ -e "$FACTORY_HOME/run/slot-1.json" ] && echo state)" ""
  check "  actions: pr-retry, lock-owned, pr-open-failed, comment, label-needs-desk, release-lock" \
    eq "$(field '.actions | join(",")')" pr-retry,lock-owned,pr-open-failed,comment,label-needs-desk,release-lock
}

case_budget_override() {
  # budget_run <ticket budget JSON>: the claim with that `budget` on T-run (null: no budget key); sets MS
  # (fleet's --max-strikes --wall-clock-minutes)
  budget_run() {
    run_setup
    FAKE_ADLC_TICKETS="$(jq -c --argjson b "$1" 'if $b == null then . else .[0].budget = $b end' <<<"$FAKE_ADLC_TICKETS")"
    loop --once
    MS="$(jq -r '"\(.argv[(.argv | index("--max-strikes")) + 1]) \(.argv[(.argv | index("--wall-clock-minutes")) + 1])"' "$FAKE_FLEET_LOG")"
  }
  budget_run '{"maxStrikes": 2, "wallClockMinutes": 7}'
  check "ticket budget {maxStrikes 2, wallClockMinutes 7}: fleet gets --max-strikes 2 --wall-clock-minutes 7" eq "$MS" "2 7"
  check "  the ledger's budget says ticket" eq "$(jq -c .budget <<<"$LAST")" '{"max_strikes":2,"wall_clock_minutes":7,"source":"ticket"}'
  check "  the ledger line is the one written" eq "$(tail -n1 "$FACTORY_HOME/run/ledger.jsonl" | jq -r .budget.source)" ticket
  budget_run '{"maxStrikes": 3}'
  check "only maxStrikes 3: it alone overrides (the weight's 45 min), source ticket" eq "$MS $(field .budget.source)" "3 45 ticket"
  budget_run null
  check "no ticket budget: the weight's (w:light: 2 strikes, 45 min), source weights" \
    eq "$MS $(jq -c .budget <<<"$LAST")" '2 45 {"max_strikes":2,"wall_clock_minutes":45,"source":"weights"}'
  budget_run 200000
  check "a number budget (adlc's token ceiling): the weight's, source weights" eq "$MS $(field .budget.source)" "2 45 weights"
  local b
  for b in '{"maxStrikes": 0, "wallClockMinutes": 7}' '{"maxStrikes": "x", "wallClockMinutes": 7}' \
           '{"maxStrikes": 3, "wallClockMinutes": 0}' '{"maxStrikes": 3, "wallClockMinutes": 10000}' \
           '{"maxStrikes": "3", "wallClockMinutes": 7}' '{"maxStrikes": 2.5}'; do
    budget_run "$b"
    check "an invalid ticket budget $b: the weight's for both, source weights-ticket-budget-invalid" \
      eq "$MS $(field .budget.source)" "2 45 weights-ticket-budget-invalid"
  done
}

desk_case() {
  run_setup
  export FAKE_FLEET_REASON="$1"
  loop --once
  check "$1: exit 0, the loop goes on" eq "$RC" 0
  check "  outcome desk" eq "$(field '"\(.outcome) \(.reason)"')" "desk $1"
  check "  the branch is pushed with the reason" eq "$(trailer "$(pushed)" Fleet-Reason)" "$1"
  check "  labeled needs-desk, ready removed" eq "$(labels)" in-progress,needs-desk,w:light
  check "  the comment ends in the needs-desk marker with the reason" eq "$(marker)" "$(want_marker "$1")"
  check "  the lock is released" test -z "$(lock)"
  check "  the comment: reason, strikes, branch" grep -qE "reason \`$1\`, strikes 1 of 2, .*Branch \`ticket/T-run/dev-box\`" <<<"$(last_comment)"
  check "  the worktree is gone, no slot state" eq "$([ -e "$WT" ] && echo kept)$([ -e "$FACTORY_HOME/run/slot-1.json" ] && echo state)" ""
  check "  no nap after it" eq "$(field .sleep_seconds)" 0
}
case_strikes_exhausted() { desk_case strikes-exhausted; }
case_flail() { desk_case flail; }

case_desk_marker() {
  # A scope failure (the real scope-check: fleet built a path outside the ticket's scope): a needs-desk path.
  run_setup
  export FAKE_FLEET_FILE=outside.sh
  loop --once
  check "a scope failure: exit 0, outcome desk, reason scope-fail" eq "$RC $(field '"\(.outcome) \(.reason)"')" "0 desk scope-fail"
  check "  nothing pushed, labeled needs-desk, ready removed" eq "$(pushed) $(labels)" " in-progress,needs-desk,w:light"
  check "  the comment ends in the marker, reason scope-fail" eq "$(marker)" "$(want_marker scope-fail)"
  check "  the marker is the comment's last line" eq "$(last_comment | tail -n1)" \
    "<!-- factory-needs-desk v1 ticket=T-run hash=hash-T-run reason=scope-fail node=dev-box -->"
  # comment first, then one edit that adds needs-desk and removes ready: the mirror never sees the
  # label without the marker, and no node can claim the Issue (claim.sh takes `ready`) in between.
  local ci ei
  ci="$(jq -sc 'map(.[0:2] == ["issue", "comment"] and (.[-1] | contains("factory-needs-desk"))) | index(true)' "$FAKE_GH_LOG")"
  ei="$(jq -sc 'map(.[0:2] == ["issue", "edit"] and (index("needs-desk") != null)) | index(true)' "$FAKE_GH_LOG")"
  check "  the marker comment comes before the label edit" \
    eq "$([ "$ci" != null ] && [ "$ei" != null ] && [ "$ci" -lt "$ei" ] && echo before)" before
  check "  the label edit adds needs-desk and removes ready" \
    eq "$(jq -sc 'map(select(.[0:2] == ["issue", "edit"] and (index("needs-desk") != null)) | [.[2], .[5:]]) | .[0]' "$FAKE_GH_LOG")" \
       '["1",["--add-label","needs-desk","--remove-label","ready"]]'
  # The real claim.sh's claim comment is what the mirror counts as a new claim cycle.
  check "  claim.sh's claim comment reads as a claim (DESK_CLAIM_RE)" \
    eq "$(jq -c --arg desk_re "$DESK_MARKER_RE" --arg claim_re "$DESK_CLAIM_RE" --argjson desk_trusted "$DESK_TRUSTED" \
            "$DESK_JQ"'[.issues[0].comments[0] | . + {author_association: "COLLABORATOR"} | desk_event]' "$FAKE_GH_ISSUES")" '[{"kind":"claim"}]'
  # An Issue from a mirror that wrote no Ticket-Hash line: the marker says unknown, so the mirror
  # recomputes that label rather than hold it.
  run_setup
  local tmp; tmp="$(mktemp)"
  jq '(.issues[] | select(.number == 1)).body |= sub("Ticket-Hash: hash-T-run\n"; "")' "$FAKE_GH_ISSUES" >"$tmp" && mv "$tmp" "$FAKE_GH_ISSUES"
  export FAKE_FLEET_REASON=flail
  loop --once
  check "no Ticket-Hash line on the Issue: the marker's hash is unknown" eq "$(marker)" "$(want_marker flail unknown)"
  # Outcomes that do not label needs-desk carry no marker.
  run_setup
  export FAKE_FLEET_REASON=preflight
  loop --once
  check "a run-level failure (released, no label): no marker" eq "$(marker)$(labels)" in-progress,ready,w:light
}

case_review_unavailable() {
  run_setup
  export FAKE_FLEET_REASON=review-unavailable
  loop --once
  check "review-unavailable: exit 0, outcome released" eq "$RC $(field .outcome)" "0 released"
  check "  the lock is released" test -z "$(lock)"
  check "  no comment beyond the claim, no label, nothing pushed" eq "$(comments) $(labels) $(pushed)" "1 in-progress,ready,w:light "
  check "  sleep reviewUnavailableSleepMinutes" eq "$(field .sleep_seconds)" "$(( $(jq .governor.reviewUnavailableSleepMinutes "$REPO_ROOT/factory/policy/budget.json") * 60 ))"
  check "  the worktree is gone" test ! -e "$WT"
}

case_anything_else() {
  local r
  for r in lock-held ticket-blocked mirror-fetch-failed; do
    run_setup
    export FAKE_FLEET_REASON="$r"
    loop --once
    check "$r: exit 0, released, comment names it" eq "$RC $(field .outcome) $(grep -c "reason \`$r\`" <<<"$(last_comment)")" "0 released 1"
    check "  lock released, nothing pushed, no label, nap nothingClaimable" eq "$(lock)|$(pushed)|$(labels)|$(field .sleep_seconds)" "||in-progress,ready,w:light|600"
  done
  for r in preflight quarantined dispatch-refused; do
    run_setup
    export FAKE_FLEET_REASON="$r"
    loop --once
    check "run-level $r: exit 1 (the slot stops), released, comment names it" \
      eq "$RC $(field .outcome) $(lock)$(grep -c "reason \`$r\`" <<<"$(last_comment)")" "1 released 1"
    check "  the worktree is gone" test ! -e "$WT"
  done
  run_setup
  export FAKE_FLEET_REASON=garbage
  loop --once
  check "fleet prints no JSON: exit 1, reason fleet-output-unreadable" eq "$RC $(field .reason)" "1 fleet-output-unreadable"
  run_setup
  export FAKE_FLEET_REASON=nomerge
  loop --once
  check "fleet exits 0 without a merge: exit 1, reason no-merge, nothing pushed" eq "$RC $(field .reason) $(pushed)" "1 no-merge "
  run_setup
  export FAKE_FLEET_REASON="Leaked:$MARK"
  loop --once
  check "a reason that is not a code is never forwarded: 'unrecognized'" eq "$RC $(field .reason)" "1 unrecognized"
  check "  and the comment says so" grep -qF 'reason `unrecognized`' <<<"$(last_comment)"
  run_setup
  mkdir -p "$FACTORY_HOME/run"; : >"$FACTORY_HOME/run/mirrors"
  loop --once
  check "the model-plane mirror cannot be built: exit 1, reason mirror-failed, fleet not run" \
    eq "$RC $(field .reason) $(fleet_calls)" "1 mirror-failed 0"
  check "  released, the comment names it, the worktree is gone" \
    eq "$(lock)$(grep -c 'reason `mirror-failed`' <<<"$(last_comment)") $(test -e "$WT" && echo kept)" "1 "
}

case_argv() {
  run_setup
  # a ralon shim keeps a copy of the lock ralon reads (the worktree is gone after the iteration)
  printf '#!/usr/bin/env bash\n[ "$1 $2" = "run -C" ] && command cp "$3/agent.lock" "%s/seen.lock"\nexec "%s/ralon" "$@"\n' \
    "$WORLD" "$FAKES_DIR" >"$WORLD/bin/ralon"
  chmod +x "$WORLD/bin/ralon"
  loop --once
  local wt ps
  wt="$(cd "$WORLD/clone" && pwd -P)/.worktrees/T-run"
  check "ralon: run -C <worktree> -- env PATH=<shim dir>:<reviewer's room>:<PATH> <fleet> run …" \
    eq "$(jq -c '.[0:7]' "$FAKE_RALON_LOG")" "$(jq -cn --arg wt "$wt" --arg f "$FAKES_DIR/fleet" \
         --arg p "PATH=$FACTORY_HOME/run/bwrap-shim/slot-1:$FACTORY_HOME/run/review-room/slot-1:$PATH" '["run", "-C", $wt, "--", "env", $p, $f]')"
  check "  the rest of ralon's argv is fleet's" eq "$(jq -c '.[7:]' "$FAKE_RALON_LOG")" "$(jq -c .argv "$FAKE_FLEET_LOG")"
  check "fleet runs in the worktree" eq "$(jq -r .cwd "$FAKE_FLEET_LOG")" "$wt"
  check "fleet's argv: ADR-0005's real flags, in order" \
    eq "$(jq -c '.argv | del(.[16], .[18], .[24])' "$FAKE_FLEET_LOG")" \
       '["run","--tickets","T-run","--concurrency","1","--no-pr","--no-complete","--base","'"$(git -C "$WORLD/clone" rev-parse origin/main)"'","--adapter","claude-code","--max-strikes","2","--wall-clock-minutes","45","--pre-strike-argv","--pre-strike-env","--model-plane-read","bounded","--model-plane-git","mirror","--model-plane-git-mirror","--model-plane-egress","allowlist","--json"]'
  check "  the model-plane mirror is \$FACTORY_HOME/run/mirrors/<run id>.git" \
    eq "$(jq -r '.argv[24]' "$FAKE_FLEET_LOG")" "$FACTORY_HOME/run/mirrors/$(field .run_id).git"
  check "  fleet accepted it (bare, one base branch, no remote, no hook) and echoed the bounded plane" \
    eq "$(jq -c '[.readPolicy, .privateTmp, .gitSource, .egress]' "$FACTORY_HOME/run/logs/$(field .run_id).fleet.json")" \
       '["bounded",true,"mirror","allowlist"]'
  check "  the mirror was built before fleet and removed with the worktree" \
    eq "$(field '.actions | (index("mirror") < index("fleet-run")) and (index("worktree-remove") != null)') $(test -e "$(jq -r '.argv[24]' "$FAKE_FLEET_LOG")" && echo kept)" "true "
  check "  --pre-strike-argv is the absolute quota gate" eq "$(jq -r '.argv[16]' "$FAKE_FLEET_LOG")" "[\"$BIN/quota-gate.sh\"]"
  ps="$(jq -r '.argv[18]' "$FAKE_FLEET_LOG")"
  check "  --pre-strike-env carries PATH, HOME, FACTORY_MANIFEST (and FACTORY_NOW when pinned)" \
    eq "$(jq -c 'keys' <<<"$ps")" '["FACTORY_MANIFEST","FACTORY_NOW","HOME","PATH"]'
  check "  its PATH starts with \$FACTORY_HOME/bin and reaches jq and cux" \
    eq "$(jq -r '.PATH | split(":") | .[0]' <<<"$ps") $(PATH="$(jq -r .PATH <<<"$ps")" command -v jq cux | wc -l | tr -d ' ')" "$FACTORY_HOME/bin 2"
  check "  no --dead-end-file on a fresh claim" eq "$(jq '.argv | index("--dead-end-file")' "$FAKE_FLEET_LOG")" null
  check "vetto wraps the loop's own tamperguard step with the claim's render of build.toml" \
    eq "$(jq -c '.[0:7]' "$FAKE_VETTO_LOG")" "$(jq -cn --arg p "$FACTORY_HOME/run/policy/$(field .run_id).build.toml" '["--profile", "strict", "--policy", $p, "--tui", "none", "--"]')"
  check "  and never wraps fleet" eq "$(jq -s 'map(select(any(.[]; test("fleet")))) | length' "$FAKE_VETTO_LOG")" 0
  check "tamperguard: --range <origin main>...<the pushed sha> --json (three dots, the gated commit)" \
    eq "$(jq -c '.' "$FAKE_TAMPERGUARD_LOG")" "$(jq -cn --arg r "$(git -C "$FAKE_GH_GIT" rev-parse main)...$(pushed)" '["--range", $r, "--json"]')"
  # T25: ticket show twice, ralon-lock.sh's render, then ticket_budget's read of the ticket's budget
  check "the rails lock was rendered from the ticket (ralon-lock.sh → adlc ticket show), then the budget read (T25)" \
    eq "$(jq -sc 'map(select(.[0:2] == ["ticket", "show"]))' "$FAKE_ADLC_LOG")" '[["ticket","show","T-run","--json"],["ticket","show","T-run","--json"]]'
  check "  ralon found <worktree>/agent.lock with the ticket's rail" grep -qxE '[[:space:]]+- "?tests/rail/\*\*"?' "$WORLD/seen.lock"
}

lapsed_branch() {  # lapsed_branch <file>: another node's lapsed claim left ticket/T-run/old-node, one
  # commit of work (adding <file> to main's tree) and a record commit; sets work and rec (the tip)
  local main blob tree
  main="$(git -C "$FAKE_GH_GIT" rev-parse main)"
  blob="$(printf 'half done\n' | git -C "$FAKE_GH_GIT" hash-object -w --stdin)"
  tree="$( (git -C "$FAKE_GH_GIT" ls-tree "$main"; printf '100644 blob %s\t%s\n' "$blob" "$1") | git -C "$FAKE_GH_GIT" mktree)"
  work="$(GIT_COMMITTER_DATE="$((T0 - 200000)) +0000" git -C "$FAKE_GH_GIT" commit-tree "$tree" -p "$main" -m "feat(T-run): fleet worker build")"
  rec="$(GIT_COMMITTER_DATE="$((T0 - 190000)) +0000" git -C "$FAKE_GH_GIT" commit-tree "$tree" -p "$work" \
          -m "$(printf 'factory: T-run flail on old-node\n\nFactory-Outcome: flail\nFleet-Reason: flail\nFleet-Strikes: 2\nTicket: T-run\nNode: old-node\n')")"
  git -C "$FAKE_GH_GIT" update-ref refs/heads/ticket/T-run/old-node "$rec"
}

case_resume() {
  run_setup
  local work rec
  lapsed_branch half.txt
  # and an older one that must lose to it
  git -C "$FAKE_GH_GIT" update-ref refs/heads/ticket/T-run/older-node "$work"
  export FAKE_FLEET_REASON=strikes-exhausted
  loop --once
  check "a lapsed branch at pin 1.12.0: fleet gets no --dead-end-file, which it cannot read (ADR-0005), and builds" \
    eq "$(fleet_arg --base) $(fleet_arg --dead-end-file) $(field .fleet.reason) $(field '.actions | map(select(startswith("dead-end"))) | join(" ")')" \
       "$rec absent strikes-exhausted dead-end-left-out"
  check "a lapsed ticket/T-run/* branch: the worktree base is the newest one" eq "$(jq -c .base <<<"$LAST")" \
    "$(jq -cn --arg s "$rec" '{kind: "lapsed", sha: $s, lapsed: "ticket/T-run/old-node"}')"
  check "  fleet's --base is that branch" eq "$(jq -r '.argv[(.argv | index("--base")) + 1]' "$FAKE_FLEET_LOG")" "$rec"
  check "  the new push builds on it (the lapsed tip is an ancestor)" git -C "$FAKE_GH_GIT" merge-base --is-ancestor "$rec" "$(pushed)"
  check "  the other node's branch is untouched" eq "$(fakegh_ref refs/heads/ticket/T-run/old-node)" "$rec"
  check "  the record says lapsed" eq "$(field .actions | jq -r 'index("worktree lapsed") != null')" true

  # a fleet that can read the file gets it
  run_setup
  lapsed_branch half.txt
  export FACTORY_FLEET_PIN=1.12.1 FAKE_FLEET_REASON=strikes-exhausted
  loop --once
  check "at another pin: --dead-end-file is passed, absolute, inside the worktree" \
    eq "$(jq -r '.argv[(.argv | index("--dead-end-file")) + 1]' "$FAKE_FLEET_LOG")" "$(jq -r .cwd "$FAKE_FLEET_LOG")/.factory-run/dead-end.md"
  check "  the dead-end material names the lapsed branch" grep -qF 'ticket/T-run/old-node' <<<"$(jq -r .dead_end "$FAKE_FLEET_LOG")"
  check "  and its recorded outcome" grep -qF 'Fleet-Reason: flail' <<<"$(jq -r .dead_end "$FAKE_FLEET_LOG")"
  check "  and its commits and files" eq "$(grep -cE 'fleet worker build|half\.txt' <<<"$(jq -r .dead_end "$FAKE_FLEET_LOG")")" 2
}

case_lapsed_range() {
  # T22 acceptance 2: a lapsed-branch resume gates the range from the merge-base with origin/main
  run_setup
  local work rec main
  main="$(git -C "$FAKE_GH_GIT" rev-parse main)"
  lapsed_branch half.txt   # the lapsed work is in scope
  loop --once
  check "a lapsed branch whose work is in scope: built" eq "$RC $(field '"\(.outcome) \(.base.kind) \(.base.sha == "'"$rec"'")"')" "0 built lapsed true"
  check "  .gate_base is main's sha (the merge-base with origin/main), not the lapsed tip" eq "$(field .gate_base)" "$main"
  check "  tamperguard's range starts at main and ends at the pushed sha" \
    eq "$(jq -c '.' "$FAKE_TAMPERGUARD_LOG")" "$(jq -cn --arg r "$main...$(pushed)" '["--range", $r, "--json"]')"
  check "  the pushed branch is ONE commit whose parent is main (T23: the lapsed commits are squashed)" \
    eq "$(git -C "$FAKE_GH_GIT" rev-list --parents "$main..$(pushed)")" "$(pushed) $main"
  check "  the lapsed commits are not in the pushed range" \
    eq "$(git -C "$FAKE_GH_GIT" rev-list "$main..$(pushed)" | grep -cxE "$work|$rec" || true)" 0
  check "  the lapsed work is kept in the pushed tree, so it is gated with the rest" \
    eq "$(git -C "$FAKE_GH_GIT" show "$(pushed):half.txt") $(git -C "$FAKE_GH_GIT" diff --name-only "$main" "$(pushed)" | tr '\n' ' ')" "half done half.txt hello.sh "
  check "  rails-proof and scope-check passed on it" eq "$(field '"\(.rails_proof) \(.scope_check)"')" "pass pass"
  check "  the pushed sha is the gated one" eq "$(pushed)" "$(field .gate_head)"
  # the lapsed branch's own commits are gated with the rest: its out-of-scope file fails the claim
  run_setup
  lapsed_branch outside.sh
  loop --once
  check "a lapsed branch whose work is out of scope: scope-fail, nothing pushed" \
    eq "$(field '"\(.outcome) \(.reason) \(.base.kind)"') $(pushed)" "desk scope-fail lapsed "
  check "  scope-check named the lapsed file" grep -qxF '  outside.sh' "$FACTORY_HOME/run/logs/$(field .run_id).scope.err"
}

case_no_transcript() {
  run_setup
  loop --once
  check "the marker reached the node (so the grep below is not vacuous): fleet's log" grep -qF "$MARK" "$FACTORY_HOME"/run/logs/*.fleet.json
  collect() {
    git -C "$FAKE_GH_GIT" log --format=%B --all >>"$WORLD/outbound.txt"
    command cat "$FAKE_GH_LOG" "$FACTORY_HOME/run/ledger.jsonl" >>"$WORLD/outbound.txt"
    command cat "$WORLD"/prs/*.md >>"$WORLD/outbound.txt" 2>/dev/null || true
    jq -r '.issues[].comments[].body' "$FAKE_GH_ISSUES" >>"$WORLD/outbound.txt"
    printf '%s\n' "$OUT" >>"$WORLD/outbound.txt"
  }
  : >"$WORLD/outbound.txt"; collect
  check "built: no planted text in commit messages, gh calls, PR body, comments, ledger, stdout" no_mark "$WORLD/outbound.txt"
  local r
  for r in strikes-exhausted quota-paused review-unavailable ticket-blocked preflight; do
    run_setup; export FAKE_FLEET_REASON="$r"
    loop --once; : >"$WORLD/outbound.txt"; collect
    check "$r: no planted text in any outbound payload" no_mark "$WORLD/outbound.txt"
  done
  run_setup; export FAKE_TAMPERGUARD_VERDICT=tamper
  loop --once; : >"$WORLD/outbound.txt"; collect
  check "tamper: no finding text in any outbound payload" no_mark "$WORLD/outbound.txt"
  check "  (tamperguard did print it, into the node-local log)" grep -qF "$MARK" "$FACTORY_HOME"/run/logs/*
}

case_once() {
  run_setup
  fakegh_close 1
  loop --once
  check "--once with nothing claimable: exit 0" eq "$RC" 0
  check "  exactly one iteration (one line, one governor quota read)" \
    eq "$(wc -l <<<"$OUT" | tr -d ' ') $(jq -sc 'map(select(. == ["usage", "show"])) | length' "$FAKE_CUX_LOG")" "1 1"
  check "  outcome nothing-claimable, sleep 600" eq "$(field '"\(.outcome) \(.sleep_seconds)"')" "nothing-claimable 600"
  check "  no nap" test ! -e "$WORLD/naps"
  : >"$FAKE_CUX_LOG"
  loop --max-iterations 2
  check "--max-iterations 2: two iterations, one nap of 600 s between them" \
    eq "$(wc -l <<<"$OUT" | tr -d ' ') $(command cat "$WORLD/naps" | tr '\n' ' ')" "2 600 "
  run_setup
  loop --once
  check "--once with a claim: one claim, one fleet run" eq "$(fakegh_calls '.[0] == "api" and any(.[]; . == "ref=refs/locks/issue-1")') $(fleet_calls)" "1 1"
}

case_governor() {
  run_setup
  FAKE_CLAUDE_VERSION=2.1.279 loop --once
  check "the governor refuses (adapter drifted): exit 2, no claim" \
    eq "$RC $(field '"\(.outcome) \(.governor.reason)"') $(fakegh_calls '.[0] == "api" and any(.[]; . == "ref=refs/locks/issue-1")')" "2 refused adapter_pins 0"
  FAKE_CLAUDE_VERSION=2.1.279 loop --max-iterations 3
  check "  refusal stops the loop even without --once" eq "$RC $(wc -l <<<"$OUT" | tr -d ' ')" "2 1"
  printf '{"a@example.invalid": {"polled_at": "%s", "five_hour": {"utilization": 100, "resets_at": "%s"}}}\n' \
    "$(iso $((T0 - 60)))" "$(iso $((T0 + 3 * 86400)))" >"$FAKE_CUX_USAGE"
  loop --max-iterations 2
  check "quota exhausted for 3 days: outcome sleep, the whole wait in the record" \
    eq "$(jq -sr '.[0] | "\(.outcome) \(.governor.reason) \(.sleep_seconds)"' <<<"$OUT")" "sleep quota_exhausted 259200"
  check "  the nap is one heartbeat-sized piece, then the governor again" eq "$(command cat "$WORLD/naps")" 3600
  check "  no claim while asleep" eq "$(fakegh_calls '.[0] == "api" and any(.[]; . == "ref=refs/locks/issue-1")')" 0
  check "  the account key never appears" no_mark "$FACTORY_HOME/run/ledger.jsonl" && ! grep -q example.invalid "$FACTORY_HOME/run/ledger.jsonl"
}

case_dry_run() {
  run_setup
  RC=0; OUT="$(cd "$WORLD/clone" && "$RUN" --slot 1 --json 2>/dev/null)" || RC=$?
  check "no --apply: exit 0, a dry-run plan" eq "$RC $(jq -r '"\(.mode) \(.would_claim) \(.governor.action)"' <<<"$OUT")" "0 dry-run 1 claim"
  check "  no lock, no fleet, no \$FACTORY_HOME/run" eq "$(lock)|$(fleet_calls)|$([ -e "$FACTORY_HOME/run" ] && echo run)" "|0|"
}

case_guards() {
  run_setup
  RC=0; (cd "$WORLD/clone" && "$RUN" --slot 3 --apply --once >/dev/null 2>&1) || RC=$?
  check "a slot beyond the manifest's slots: exit 2" eq "$RC" 2
  mkdir -p "$FACTORY_HOME/run/slot-1.mutex"; echo $$ >"$FACTORY_HOME/run/slot-1.mutex/pid"
  loop --once
  check "a second loop on a live slot: exit 2, nothing run" eq "$RC $(fleet_calls)" "2 0"
  echo 999999 >"$FACTORY_HOME/run/slot-1.mutex/pid"
  loop --once
  check "a dead holder's slot mutex is broken: the loop runs" eq "$RC $(field .outcome)" "0 built"
  check "  and the mutex is dropped at exit" test ! -e "$FACTORY_HOME/run/slot-1.mutex"
  RC=0; (cd "$WORLD/clone" && FACTORY_MANIFEST='' FACTORY_HOME="$WORLD/none" "$RUN" --slot 1 --apply --once >/dev/null 2>&1) || RC=$?
  check "no manifest and no \$FACTORY_HOME/env: exit 1" eq "$RC" 1
  mkdir -p "$WORLD/fh2"; printf 'export FACTORY_MANIFEST=%q\n' "$FACTORY_MANIFEST" >"$WORLD/fh2/env"
  fakegh_close 1
  RC=0; OUT="$(cd "$WORLD/clone" && FACTORY_MANIFEST='' FACTORY_HOME="$WORLD/fh2" "$RUN" --slot 1 --apply --once --json 2>/dev/null)" || RC=$?
  check "  \$FACTORY_HOME/env (join.sh writes it) is sourced: exit 0" eq "$RC $(jq -r .outcome <<<"$OUT")" "0 nothing-claimable"
}

case_fakes() {
  run_setup
  local wt="$WORLD/fk" doc rc
  git clone -q "$FAKE_GH_GIT" "$wt"
  rc=0; (cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 --json --bogus >/dev/null 2>&1) || rc=$?
  check "fake fleet: an option 1.12.0 lacks → exit 1" eq "$rc" 1
  rc=0; doc="$(cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 --json --pre-strike-argv '["quota-gate.sh"]' 2>/dev/null)" || rc=$?
  check "  a relative pre-strike argv[0] → exit 1, reason preflight" eq "$rc $(jq -r .reason <<<"$doc")" "1 preflight"
  rc=0; doc="$(cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 --max-strikes 51 --json 2>/dev/null)" || rc=$?
  check "  --max-strikes 51 → preflight" eq "$rc $(jq -r .reason <<<"$doc")" "1 preflight"
  rc=0; doc="$(cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 --model-plane-egress allowlist --json 2>"$WORLD/fk.err")" || rc=$?
  check "  allowlist egress without bounded reads → exit 1, dispatch-refused, config.mjs's message" \
    eq "$rc $(jq -r .reason <<<"$doc") $(command cat "$WORLD/fk.err")" \
       "1 dispatch-refused fleet: --model-plane-egress allowlist requires --model-plane-read bounded"
  rc=0; (cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 --model-plane-read bounded --model-plane-egress allowlist --json >/dev/null 2>&1) || rc=$?
  check "  bounded reads without the git mirror → exit 1" eq "$rc" 1
  rc=0; (cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 --model-plane-read bounded --model-plane-git mirror --model-plane-git-mirror rel.git --json >/dev/null 2>&1) || rc=$?
  check "  a relative mirror path → exit 1" eq "$rc" 1
  rc=0; (cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 --wall-clock-minutes 1.5 --json >/dev/null 2>&1) || rc=$?
  check "  --wall-clock-minutes 1.5 → exit 1 (a positive integer, as config.mjs)" eq "$rc" 1
  local -a mp=(--model-plane-read bounded --model-plane-git mirror --model-plane-git-mirror "$WORLD/m.git" --model-plane-egress allowlist)
  git clone -q --bare "$FAKE_GH_GIT" "$WORLD/m.git"
  rc=0; doc="$(cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 "${mp[@]}" --json 2>/dev/null)" || rc=$?
  check "  a bare clone as the mirror (remote.origin.* in its config) → exit 1, pipeline-error (assertBareMirror)" eq "$rc $(jq -r .reason <<<"$doc")" "1 pipeline-error"
  rm -rf "$WORLD/m.git"; git init -q --bare --template= "$WORLD/m.git"
  git -C "$WORLD/m.git" fetch -q "$FAKE_GH_GIT" main:refs/heads/base main:refs/heads/other
  rc=0; (cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 "${mp[@]}" --json >/dev/null 2>&1) || rc=$?
  check "  a mirror with two base branches → exit 1" eq "$rc" 1
  git -C "$WORLD/m.git" update-ref -d refs/heads/other; git -C "$WORLD/m.git" config core.hooksPath /tmp
  rc=0; (cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 "${mp[@]}" --json >/dev/null 2>&1) || rc=$?
  check "  a mirror whose config carries a key outside the allowlist → exit 1" eq "$rc" 1
  git -C "$WORLD/m.git" config --unset core.hooksPath; mkdir -p "$WORLD/m.git/hooks"; : >"$WORLD/m.git/hooks/post-checkout"
  rc=0; (cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 "${mp[@]}" --json >/dev/null 2>&1) || rc=$?
  check "  a mirror with a live hook → exit 1" eq "$rc" 1
  rc=0; doc="$(cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 --base main --json)" || rc=$?
  check "  success: exit 0, reason null, fleet/run-*, merged 1" \
    eq "$rc $(jq -c '[.reason, .integrationBranch, .merged]' <<<"$doc")" '0 [null,"fleet/run-fake-1",1]'
  check "  resultDocument's keys (lib/result.mjs at 1.12.0)" eq "$(jq -c 'keys_unsorted' <<<"$doc")" \
    '["fleetRunId","exitCode","reason","integrationBranch","merged","results","strikes","strikesConsumed","review","tickets","readPolicy","privateTmp","gitSource","mirror","egress","egressAllowlist","homeBinds","writableRoots","warnings"]'
  check "  the integration branch merges the worker branch" eq "$(git -C "$wt" rev-parse fleet/run-fake-1^2)" "$(git -C "$wt" rev-parse fleet/t1)"
  rc=0; doc="$(cd "$wt" && FAKE_FLEET_REASON=flail "$FAKES_DIR/fleet" run --tickets T1 --json)" || rc=$?
  check "  a ticket reason: exit 2, the code in tickets[].reasonCode, strikes carried over" \
    eq "$rc $(jq -c '[.reason, .tickets.T1.reasonCode, .tickets.T1.strikes]' <<<"$doc")" '2 ["flail","flail",2]'
  check "  free text where fleet puts it (tickets[].reason, warnings)" eq "$(jq -r '.tickets.T1.reason == .warnings[0]' <<<"$doc")" true
  rc=0; (cd "$wt" && FAKE_FLEET_REASON=preflight "$FAKES_DIR/fleet" run --tickets T1 --json >/dev/null) || rc=$?
  check "  a run-level reason: exit 1" eq "$rc" 1
  check "  every call logged with its cwd" eq "$(jq -sr 'map(.cwd) | unique | length' "$FAKE_FLEET_LOG")" 1
  rc=0; doc="$(cd "$wt" && FAKE_TAMPERGUARD_VERDICT=tamper "$FAKES_DIR/tamperguard" --range main..fleet/t1 --json)" || rc=$?
  check "fake tamperguard: tamper → exit 2, {verdict, score, findings}" eq "$rc $(jq -c '[.verdict, .score, (.findings | length)]' <<<"$doc")" '2 ["tamper",10,1]'
  rc=0; (cd "$wt" && FAKE_TAMPERGUARD_VERDICT=review "$FAKES_DIR/tamperguard" --range main..fleet/t1 --json >/dev/null) || rc=$?
  check "  review under --fail-on tamper → exit 0" eq "$rc" 0
  rc=0; (cd "$wt" && "$FAKES_DIR/tamperguard" --range main..nowhere --json >/dev/null 2>&1) || rc=$?
  check "  an unresolvable range → exit 1" eq "$rc" 1
  rc=0; (cd "$wt" && "$FAKES_DIR/tamperguard" --version >/dev/null 2>&1) || rc=$?
  check "  no --version (as the real 0.2.0) → exit 2" eq "$rc" 2
  rm -f "$WORLD/m.git/hooks/post-checkout"
  rc=0; doc="$(cd "$wt" && "$FAKES_DIR/fleet" run --tickets T1 "${mp[@]}" --json 2>/dev/null)" || rc=$?
  check "fake fleet: a pristine mirror → the run goes on, the document echoes the plane" \
    eq "$rc $(jq -c '[.readPolicy, .gitSource, .mirror == "'"$WORLD/m.git"'", .egress]' <<<"$doc")" '0 ["bounded","mirror",true,"allowlist"]'
}

shim_world() {  # run_setup + a recording `npx` (the PATH and bwrap fleet sees, then the fake fleet) and `ralon` (its PATH)
  run_setup
  unset FACTORY_FLEET_PIN
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$PATH" >"%s/fleet.path"\n{ command -v bwrap || echo none; } >"%s/fleet.bwrap"\nshift 3\nexec "%s/fleet" "$@"\n' \
    "$WORLD" "$WORLD" "$FAKES_DIR" >"$WORLD/bin/npx"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$PATH" >"%s/ralon.path"\nexec "%s/ralon" "$@"\n' "$WORLD" "$FAKES_DIR" >"$WORLD/bin/ralon"
  chmod +x "$WORLD/bin/npx" "$WORLD/bin/ralon"
  SHIM_DIR="$FACTORY_HOME/run/bwrap-shim/slot-1" REVIEW_DIR="$FACTORY_HOME/run/review-room/slot-1"
}
review_dir_is() {  # review_dir_is <what>: the reviewer that fleet finds first is the room (ADR-0010)
  check "  $1: fleet finds the reviewer's room first" \
    eq "$(PATH="$(command cat "$WORLD/fleet.path")" command -v adversarial-review) $(readlink -f "$REVIEW_DIR/adversarial-review")" \
       "$REVIEW_DIR/adversarial-review $BIN/lib/review-room"
  check "  $1: the clone's folder beside it, and nothing else" \
    eq "$(command cat "$REVIEW_DIR/clone") $(ls "$REVIEW_DIR" | tr '\n' ' ')" "$(cd "$WORLD/clone" && pwd -P) adversarial-review clone "
}
case_bwrap_shim() {
  shim_world
  export FACTORY_FLEET="$WORLD/bin/npx -y @adlc/cli@1.12.0 fleet"
  loop --once
  check "pin 1.12.0 (read from @adlc/cli@1.12.0 in the fleet command): the loop ran fleet" eq "$RC $(field .outcome)" "0 built"
  check "  fleet's PATH: the shim's folder, the reviewer's room, then the node's PATH unchanged" eq "$(command cat "$WORLD/fleet.path")" "$SHIM_DIR:$REVIEW_DIR:$PATH"
  review_dir_is "pin 1.12.0"
  check "  fleet finds bwrap there: a link to factory/bin/lib/bwrap-shim" \
    eq "$(command cat "$WORLD/fleet.bwrap") $(readlink -f "$SHIM_DIR/bwrap")" "$SHIM_DIR/bwrap $BIN/lib/bwrap-shim"
  check "  the pin beside it is 1.12.0" eq "$(command cat "$SHIM_DIR/fleet-pin")" 1.12.0
  check "  ralon's PATH is the node's (the shim is on fleet's only)" eq "$(command cat "$WORLD/ralon.path")" "$PATH"
  check "  env sets PATH and nothing else" eq "$(jq -c '.[4:6] | .[0], (.[1] | split("=")[0])' "$FAKE_RALON_LOG" | tr '\n' ' ')" '"env" "PATH" '
  check "  the ledger line says the shim was on" eq "$(field .bwrap_shim)" true
  check "  the clone's folder beside it, for the list of changed paths" eq "$(command cat "$SHIM_DIR/clone")" "$(cd "$WORLD/clone" && pwd -P)"
  check "  nothing but bwrap, clone and fleet-pin in the shim directory" eq "$(ls "$SHIM_DIR" | tr '\n' ' ')" "bwrap clone fleet-pin "

  local p
  for p in 1.12.1 1.13.0; do
    shim_world
    mkdir -p "$SHIM_DIR"; ln -s "$BIN/lib/bwrap-shim" "$SHIM_DIR/bwrap"   # left over from a 1.12.0 run
    export FACTORY_FLEET="$WORLD/bin/npx -y @adlc/cli@$p fleet"
    loop --once
    check "pin $p: the loop ran fleet" eq "$RC $(field .outcome)" "0 built"
    check "  fleet's PATH: the reviewer's room and the node's, no shim" eq "$(command cat "$WORLD/fleet.path")" "$REVIEW_DIR:$PATH"
    review_dir_is "pin $p"
    check "  the stale shim directory is gone" test ! -e "$SHIM_DIR"
    check "  the ledger line says the shim was off" eq "$(field .bwrap_shim)" false
  done

  shim_world
  export FACTORY_FLEET="$FAKES_DIR/fleet" FACTORY_FLEET_PIN=1.12.1
  loop --once
  check "FACTORY_FLEET_PIN 1.12.1 with a fleet command that names no version: no shim" \
    eq "$(field .bwrap_shim) $(jq -r '.[6]' "$FAKE_RALON_LOG")" "false $FAKES_DIR/fleet"
  shim_world
  export FACTORY_FLEET="$FAKES_DIR/fleet"
  loop --once
  check "no pin at all: no shim" eq "$(field .bwrap_shim) $(test -e "$SHIM_DIR" && echo shim)" "false "
}

# T28 (specs/factory-step3-v1 TB9): the rebase strike. eject_world leaves what eject.sh leaves: PR #7
# closed, its head E (ONE commit on MAIN0, an older main, carrying T23's trailer paragraph with
# `Ticket: T-run`) at refs/pull/7/head and on ticket/T-run/<handle>, main moved on by the ledger commit
# (factory/ledger/ejections.jsonl: another ticket's line, T-run's strike 1 of PR #5, then T-run's strike
# 2 of PR #7, the last), and the Issue labeled ready + rebase-strike.
ocommit() {  # ocommit <base> <message> [<path> <content | ->]...: a commit on the origin, <base>'s tree
  # with those files set (- removes one); its parents are <base>, or $OC_PARENTS when set ("" = a root)
  local base="$1" msg="$2" idx tree blob p
  local -a ps=()
  shift 2
  idx="$WORLD/oc.index"; rm -f "$idx"
  GIT_INDEX_FILE="$idx" git -C "$FAKE_GH_GIT" read-tree "$base"
  while [ $# -gt 0 ]; do
    if [ "$2" = - ]; then   # mode 0 drops the entry (--force-remove wants a work tree)
      printf '0 %040d\t%s\n' 0 "$1" | GIT_INDEX_FILE="$idx" git -C "$FAKE_GH_GIT" update-index --index-info
    else
      blob="$(printf '%s\n' "$2" | git -C "$FAKE_GH_GIT" hash-object -w --stdin)"
      GIT_INDEX_FILE="$idx" git -C "$FAKE_GH_GIT" update-index --add --cacheinfo "100644,$blob,$1"
    fi
    shift 2
  done
  tree="$(GIT_INDEX_FILE="$idx" git -C "$FAKE_GH_GIT" write-tree)"; rm -f "$idx"
  for p in ${OC_PARENTS-$base}; do ps+=(-p "$p"); done
  printf '%s\n' "$msg" | git -C "$FAKE_GH_GIT" commit-tree "$tree" ${ps[@]+"${ps[@]}"}
}
ticket_msg() {  # ticket_msg <ticket> <handle>: a built ticket commit's message (T23's trailer paragraph)
  printf 'factory: %s built on %s\n\nFactory-Outcome: built\nFleet-Run: run-old\nFleet-Strikes: 1\nAssisted-by: claude-code@2.1.280\nTicket: %s\nNode: %s\nSigned-off-by: node <node@fake>\n' \
    "$1" "$2" "$1" "$2"
}
ej_line() {  # ej_line <ticket> <pr> <head> <strike>: one ejections.jsonl line as eject.sh writes it
  jq -cn --arg t "$1" --argjson p "$2" --arg h "$3" --argjson s "$4" --arg b "$MAIN0" \
    '{at: "2026-10-25T11:00:00Z", pr: $p, ticket: $t, handle: "dev-box", issue: 1, head: $h, base: $b,
      queue: "main", reason: "conflict", strike: $s}'
}
ej_lines() {  # ej_lines <head>: the ledger with T-run's last line naming PR #7 at <head>, strike 2
  ej_line T-other 3 "$(printf '%040d' 3)" 1; ej_line T-run 5 "$(printf '%040d' 5)" 1; ej_line T-run 7 "$1" 2
}
main_moves() {  # main_moves <message> [<path> <content | ->]...: one more commit on origin main
  local m; m="$(ocommit "$(git -C "$FAKE_GH_GIT" rev-parse main)" "$@")"
  git -C "$FAKE_GH_GIT" update-ref refs/heads/main "$m"
}
eject_record() {  # eject_record <head>: PR #7's head and main's ledger line for it both <head>
  git -C "$FAKE_GH_GIT" update-ref refs/pull/7/head "$1"
  main_moves "ledger: PR #7 at ${1:0:12}" factory/ledger/ejections.jsonl "$(ej_lines "$1")"
}
eject_world() {  # eject_world <main's hello.sh | -> [handle] [label]: run_setup + the ejection; sets MAIN0, E
  run_setup
  local h="${2:-dev-box}" tmp
  MAIN0="$(ocommit "$(git -C "$FAKE_GH_GIT" rev-parse main)" "main: hello.sh v0" hello.sh 'echo v0')"
  git -C "$FAKE_GH_GIT" update-ref refs/heads/main "$MAIN0"
  E="$(GIT_COMMITTER_DATE="$((T0 - 7200)) +0000" ocommit "$MAIN0" "$(ticket_msg T-run "$h")" hello.sh 'echo ejected')"
  git -C "$FAKE_GH_GIT" update-ref "refs/heads/ticket/T-run/$h" "$E"
  fakegh_pr 7 "ticket/T-run/$h" CLOSED $((T0 - 7200))
  # main moves on: the ledger commit; a conflict also changes the line E changed
  if [ "$1" = - ]; then eject_record "$E"
  else
    git -C "$FAKE_GH_GIT" update-ref refs/pull/7/head "$E"
    main_moves "ledger: PR #7 ejected" factory/ledger/ejections.jsonl "$(ej_lines "$E")" hello.sh "$1"
  fi
  tmp="$(mktemp)"
  jq --arg l "${3-rebase-strike}" '.labels += ["rebase-strike", "autorebase"]
      | (.issues[] | select(.number == 1)).labels += (if $l == "" then [] else [{name: $l}] end)' "$FAKE_GH_ISSUES" >"$tmp"
  mv "$tmp" "$FAKE_GH_ISSUES"
}
omain() { git -C "$FAKE_GH_GIT" rev-parse main; }
fleet_arg() { jq -r --arg o "$1" '.argv | if index($o) then .[index($o) + 1] else "absent" end' "$FAKE_FLEET_LOG"; }
label_edits() {  # the hand-off's issue edits (the ones that add in-review): their label flags
  jq -sc 'map(select(.[0:2] == ["issue", "edit"] and (index("in-review") != null)) | .[5:])' "$FAKE_GH_LOG"
}
rebase_acts() {
  field '[.actions[] | select(test("^(rebase-|worktree (origin-main|lapsed)$|fleet-run$)"))] | join(",")'
}

case_rebase_clean() {
  eject_world -
  loop --once
  local main exp; main="$(omain)"
  check "rebase strike, E applies cleanly on the moved main: exit 0, outcome built" eq "$RC $(field .outcome)" "0 built"
  check "  no fleet run: no fleet call, no ralon, no rails lock, no mirror, no budget" \
    eq "$(fleet_calls) $(wc -l <"$FAKE_RALON_LOG" | tr -d ' ') $(field '[.actions | index("fleet-run"), index("ralon-lock"), index("mirror")] | unique | tojson') $(field .budget)" \
       "0 0 [null] null"
  check "  .rebase = {pr 7, from E, strike 2 (the ticket's LAST ledger line), clean}" \
    eq "$(jq -c .rebase <<<"$LAST")" "$(jq -cn --arg e "$E" '{pr: 7, from: $e, strike: 2, result: "clean"}')"
  check "  actions: rebase-strike, worktree origin-main, rebase-clean (in order)" \
    eq "$(rebase_acts)" "rebase-strike,worktree origin-main,rebase-clean"
  check "  the worktree base is origin main, though ticket/T-run/dev-box (the ejected E) exists" \
    eq "$(jq -c .base <<<"$LAST")" "$(jq -cn --arg s "$main" '{kind: "origin-main", sha: $s}')"
  check "  pushed ticket/T-run/dev-box over the ejected branch (the lease saw E)" \
    eq "$(field .pushed.branch) $(pushed)" "ticket/T-run/dev-box $(field .pushed.sha)"
  check "  ONE commit whose only parent is origin main" eq "$(git -C "$FAKE_GH_GIT" rev-list --parents "$main..$(pushed)")" "$(pushed) $main"
  exp="$( (git -C "$FAKE_GH_GIT" ls-tree "$main" | grep -v $'\thello.sh$'; git -C "$FAKE_GH_GIT" ls-tree "$E" hello.sh) | git -C "$FAKE_GH_GIT" mktree)"
  check "  its tree is main's with E's change applied (E's hello.sh, main's ledger file)" \
    eq "$(git -C "$FAKE_GH_GIT" rev-parse "$(pushed)^{tree}")" "$exp"
  check "  the diff against main is E's: hello.sh only" \
    eq "$(git -C "$FAKE_GH_GIT" diff --name-only "$main" "$(pushed)") $(git -C "$FAKE_GH_GIT" show "$(pushed):hello.sh")" "hello.sh echo ejected"
  check "  its subject: factory: T-run rebased on dev-box" eq "$(git -C "$FAKE_GH_GIT" log -1 --format=%s "$(pushed)")" "factory: T-run rebased on dev-box"
  check "  one trailer paragraph: Factory-Outcome, Rebased-From, Assisted-by, Ticket, Node, Signed-off-by" \
    eq "$(git -C "$FAKE_GH_GIT" log -1 --format=%B "$(pushed)" | git interpret-trailers --parse | cut -d: -f1 | tr '\n' ' ')" \
       "Factory-Outcome Rebased-From Assisted-by Ticket Node Signed-off-by "
  check "  trailers: Factory-Outcome rebased, Rebased-From E" \
    eq "$(trailer "$(pushed)" Factory-Outcome) $(trailer "$(pushed)" Rebased-From)" "rebased $E"
  check "  trailers: Ticket, Node, Assisted-by, Signed-off-by as a fleet success's" \
    eq "$(trailer "$(pushed)" Ticket)|$(trailer "$(pushed)" Node)|$(trailer "$(pushed)" Assisted-by)|$(trailer "$(pushed)" Signed-off-by)" \
       "T-run|dev-box|claude-code@2.1.280|node <node@fake>"
  check "  the gates ran on main...the pushed commit (.gate_base, .gate_head)" \
    eq "$(field .gate_base) $(field .gate_head)" "$main $(pushed)"
  check "  tamperguard's range is that one" eq "$(jq -c . "$FAKE_TAMPERGUARD_LOG")" "$(jq -cn --arg r "$main...$(pushed)" '["--range", $r, "--json"]')"
  check "  tamperguard ok, rails-proof pass, scope-check pass" eq "$(field '"\(.tamperguard.verdict) \(.rails_proof) \(.scope_check)"')" "ok pass pass"
  check "  in order: tamperguard, rails-proof, scope-check, the attest note, the lock check, the push (T30)" \
    eq "$(field '[.actions[] | select(test("^(tamperguard|rails-proof|scope-check|attest-note|lock-owned|push )"))] | join(",")')" \
       "tamperguard,rails-proof,scope-check,attest-note,lock-owned,push ticket/T-run/dev-box,push refs/notes/factory-attest"
  check "  a new PR #8 from ticket/T-run/dev-box (the ejected #7 stays closed)" \
    eq "$(field .pr) $(jq -c '[.pulls[] | [.number, .state]]' "$FAKE_GH_ISSUES")" '8 [[7,"CLOSED"],[8,"OPEN"]]'
  check "  the PR body's outcome row: rebased, the ejected E, PR #7, rebase strike 2" \
    grep -qxF "| outcome | rebased: the ejected \`${E:0:12}\` (PR #7, rebase strike 2) cherry-picked onto main; no fleet run |" "$WORLD/prs/8.md"
  check "  and fleet run none, head the pushed sha, base origin main" \
    eval 'grep -qxF "| fleet run | \`none\` |" "$WORLD/prs/8.md" &&
          grep -qxF "| head | \`$(pushed | cut -c1-12)\` |" "$WORLD/prs/8.md" &&
          grep -qxF "| base | \`${main:0:12}\` (origin-main) |" "$WORLD/prs/8.md"'
  check "  the hand-off: one edit adds in-review, removes ready,in-progress,rebase-strike" \
    eq "$(label_edits)" '[["--add-label","in-review","--remove-label","ready,in-progress,rebase-strike"]]'
  check "  the Issue is in-review only, the lock released, no slot state, the worktree gone" \
    eq "$(labels)|$(lock)|$([ -e "$FACTORY_HOME/run/slot-1.json" ] && echo state)$([ -e "$WT" ] && echo kept)" "in-review,w:light||"
  check "  the result comment names PR #8" grep -qF 'PR #8' <<<"$(last_comment)"
  check "  the ledger has the same line" eq "$(tail -n1 "$FACTORY_HOME/run/ledger.jsonl")" "$LAST"
  # T30: a rebase strike's note: outcome rebased, no tests run, fleet run none (rebase_apply), no fleet document
  note_checks rebased 8 '{"run": "none", "strikes": 0, "doc_sha256": null}'
  check "  the note is on the rebased commit only (not on the ejected E)" \
    eq "$(git -C "$FAKE_GH_GIT" notes --ref="$NREF" list | cut -d' ' -f2)" "$(pushed)"
}

case_rebase_conflict() {
  eject_world 'echo main'   # main changed the very line E changed
  loop --once
  local main; main="$(omain)"
  check "rebase strike, E conflicts with main: fleet runs as usual, built" eq "$RC $(field .outcome) $(fleet_calls)" "0 built 1"
  check "  .rebase = {pr 7, from E, strike 2, conflict}" \
    eq "$(jq -c .rebase <<<"$LAST")" "$(jq -cn --arg e "$E" '{pr: 7, from: $e, strike: 2, result: "conflict"}')"
  check "  actions: rebase-strike, worktree origin-main, rebase-conflict, fleet-run" \
    eq "$(rebase_acts)" "rebase-strike,worktree origin-main,rebase-conflict,fleet-run"
  check "  from origin main though ticket/T-run/dev-box exists: base origin-main, fleet's --base main, no --dead-end-file" \
    eq "$(field '"\(.base.kind) \(.base.sha)"') $(fleet_arg --base) $(fleet_arg --dead-end-file)" "origin-main $main $main absent"
  check "  fleet's --max-strikes is the budget's (w:light 2): the rebase strike (2) does not count" \
    eq "$(fleet_arg --max-strikes) $(field .budget.max_strikes) $(jq .weights.light.maxStrikes "$REPO_ROOT/factory/policy/budget.json")" "2 2 2"
  check "  the pushed commit is fleet's build on main (Factory-Outcome built, no Rebased-From)" \
    eq "$(git -C "$FAKE_GH_GIT" rev-parse "$(pushed)^") $(trailer "$(pushed)" Factory-Outcome) $(trailer "$(pushed)" Rebased-From)" "$main built "
  check "  the PR body's outcome row is the fleet one" grep -qxF '| outcome | built (fleet exit 0, reason none) |' "$WORLD/prs/8.md"
  check "  the hand-off removes rebase-strike too" \
    eq "$(label_edits) $(labels)" '[["--add-label","in-review","--remove-label","ready,in-progress,rebase-strike"]] in-review,w:light'
}

ineligible() {  # ineligible <detail> <pr> <from> <strike>: loop once, then the ineligible checks
  loop --once
  local main; main="$(omain)"
  check "$1: .rebase is ineligible, detail $1" \
    eq "$(jq -c .rebase <<<"$LAST")" "$(jq -cn --argjson p "$2" --arg f "$3" --argjson s "$4" --arg d "$1" \
                                         '{pr: $p, from: (if $f == "" then null else $f end), strike: $s, result: "ineligible", detail: $d}')"
  check "  actions: rebase-strike, worktree origin-main, fleet-run (no rebase-clean, no rebase-conflict)" \
    eq "$(rebase_acts)" "rebase-strike,worktree origin-main,fleet-run"
  check "  fleet ran once from origin main, never the ejected branch: base origin-main, --base main, no --dead-end-file" \
    eq "$(fleet_calls) $(field '"\(.base.kind) \(.base.sha)"') $(fleet_arg --base) $(fleet_arg --dead-end-file)" "1 origin-main $main $main absent"
  check "  --max-strikes the budget's (2)" eq "$(fleet_arg --max-strikes)" 2
  check "  built, the hand-off removes rebase-strike" \
    eq "$RC $(field .outcome) $(label_edits) $(labels)" '0 built [["--add-label","in-review","--remove-label","ready,in-progress,rebase-strike"]] in-review,w:light'
}

case_rebase_ineligible() {
  local x
  eject_world -
  main_moves "ledger: T-run's lines gone" factory/ledger/ejections.jsonl "$(ej_line T-other 3 "$E" 1)"
  ineligible no-ejection-record null "" null
  eject_world -
  main_moves "ledger: removed" factory/ledger/ejections.jsonl -
  ineligible no-ejection-record null "" null
  eject_world -
  git -C "$FAKE_GH_GIT" update-ref -d refs/pull/7/head
  ineligible pr-head-unreadable 7 "" 2
  eject_world -
  x="$(ocommit "$E" "$(ticket_msg T-run dev-box)" hello.sh 'echo pushed after the ejection')"
  git -C "$FAKE_GH_GIT" update-ref refs/pull/7/head "$x"
  ineligible pr-head-moved 7 "$x" 2
  eject_world -   # E is a merge: two parents
  x="$(ocommit "$MAIN0" "side" side.txt 'side')"
  x="$(OC_PARENTS="$MAIN0 $x" ocommit "$E" "$(ticket_msg T-run dev-box)")"
  eject_record "$x"
  ineligible not-one-commit 7 "$x" 2
  eject_world -   # E is a root commit: no parent
  x="$(OC_PARENTS="" ocommit "$E" "$(ticket_msg T-run dev-box)")"
  eject_record "$x"
  ineligible not-one-commit 7 "$x" 2
  eject_world -   # the recorded head is the top of TWO commits (its parent is not on main): never half-applied
  x="$(ocommit "$MAIN0" "$(ticket_msg T-run dev-box)" other.sh 'echo lower')"
  x="$(ocommit "$x" "$(ticket_msg T-run dev-box)" hello.sh 'echo ejected')"
  eject_record "$x"
  ineligible not-one-commit 7 "$x" 2
  eject_world -   # ONE commit, but another ticket's
  x="$(ocommit "$MAIN0" "$(ticket_msg T-other dev-box)" hello.sh 'echo ejected')"
  eject_record "$x"
  ineligible not-the-ticket-commit 7 "$x" 2
  eject_world -   # ONE commit with no trailer paragraph at all
  x="$(ocommit "$MAIN0" "fix hello" hello.sh 'echo ejected')"
  eject_record "$x"
  ineligible not-the-ticket-commit 7 "$x" 2
}

case_rebase_malformed_line() {
  # a malformed ejections.jsonl line between two of T-run's lines is skipped, never the end of the read
  eject_world -
  main_moves "ledger: a torn line" factory/ledger/ejections.jsonl \
    "$(ej_line T-run 5 "$(printf '%040d' 5)" 1; echo '{"pr": 6, "ticket": "T-run", torn'; ej_line T-run 7 "$E" 2)"
  loop --once
  check "the last good line (PR #7) is used: clean" \
    eq "$(jq -c .rebase <<<"$LAST")" "$(jq -cn --arg e "$E" '{pr: 7, from: $e, strike: 2, result: "clean"}')"
}

case_rebase_none() {
  # the same ejection, but the Issue does not carry rebase-strike: the lapsed-branch claim of before
  eject_world - old-node ""
  loop --once
  check "no rebase-strike label: built, no .rebase key, no rebase-* action" \
    eq "$RC $(field '"\(.outcome) \(has("rebase")) \([.actions[] | select(startswith("rebase"))] | length)"')" "0 built false 0"
  check "  the worktree is cut at the lapsed ticket/T-run/old-node (E), as before" \
    eq "$(jq -c .base <<<"$LAST")" "$(jq -cn --arg s "$E" '{kind: "lapsed", sha: $s, lapsed: "ticket/T-run/old-node"}')"
  check "  fleet's --base is E, without --dead-end-file at pin 1.12.0" eq "$(fleet_arg --base) $(fleet_arg --dead-end-file)" "$E absent"
  check "  the PR head was never fetched (no refs/factory/rebase/*)" \
    eq "$(git -C "$WORLD/clone" for-each-ref --format=x refs/factory/rebase | wc -l | tr -d ' ')" 0
  check "  the hand-off removes ready,in-progress only" \
    eq "$(label_edits) $(labels)" '[["--add-label","in-review","--remove-label","ready,in-progress"]] in-review,w:light'
  check "  the PR body's outcome row is the fleet one" grep -qxF '| outcome | built (fleet exit 0, reason none) |' "$WORLD/prs/8.md"
}

case_rebase_gated() {
  local x
  # the rebased commit takes the same gates as a fleet build: each failure is a desk, nothing pushed
  eject_world -
  export FAKE_TAMPERGUARD_VERDICT=tamper
  loop --once
  check "a clean rebase that tamperguard calls tamper: desk tamper, fleet never ran" \
    eq "$RC $(field '"\(.outcome) \(.reason) \(.rebase.result)"') $(fleet_calls)" "0 desk tamper clean 0"
  check "  tamperguard ran on main...the rebased commit; nothing pushed, no new PR" \
    eq "$(jq -r '.[1]' "$FAKE_TAMPERGUARD_LOG") $(pushed) $(jq '.pulls | length' "$FAKE_GH_ISSUES")" "$(omain)...$(field .gate_head) $E 1"
  check "  labeled needs-desk, the lock released" eq "$(labels | grep -c needs-desk)|$(lock)" "1|"
  check "  the desk takes rebase-strike too (a returned ticket builds anew)" \
    eq "$(jq -sc 'map(select(.[0:2] == ["issue", "edit"] and (index("needs-desk") != null)) | .[5:])' "$FAKE_GH_LOG") $(labels | grep -c rebase-strike)" \
       '[["--add-label","needs-desk","--remove-label","ready,rebase-strike"]] 0'
  eject_world -
  x="$(ocommit "$MAIN0" "$(ticket_msg T-run dev-box)" outside.sh 'echo out of scope')"
  eject_record "$x"
  loop --once
  check "a clean rebase of an out-of-scope E: scope-check fails on it, desk scope-fail" \
    eq "$(field '"\(.outcome) \(.reason) \(.rebase.result) \(.rails_proof) \(.scope_check)"') $(fleet_calls)" "desk scope-fail clean pass fail 0"
  check "  scope-check named the path; nothing pushed over the ejected branch" \
    eq "$(grep -cxF '  outside.sh' "$FACTORY_HOME/run/logs/$(field .run_id).scope.err") $(pushed)" "1 $E"
}

case_rebase_survives() {
  # The header: a clean rebase takes "the same ... PR and hand-off as a fleet success", and "the
  # hand-off also removes rebase-strike". A PR that fails once is retried on the next iteration from
  # the slot state; a conflict's fleet run may pause and resume. Both are the same claim.
  eject_world -
  echo 1 >"$WORLD/pr-create-fails"
  loop --once
  check "a clean rebase whose PR create fails once: pr-pending" eq "$(field '"\(.outcome) \(.rebase.result)"')" "pr-pending clean"
  loop --once
  check "  the retry opens it: built" eq "$RC $(field .outcome) $(field .pr)" "0 built 8"
  check "  its body still says rebased (BUG if not: REBASE is not in the slot state)" \
    grep -qF "| outcome | rebased: the ejected \`${E:0:12}\` (PR #7, rebase strike 2)" "$WORLD/prs/8.md"
  check "  the hand-off removes rebase-strike (BUG if not: REBASE is not in the slot state)" \
    eq "$(label_edits) $(labels)" '[["--add-label","in-review","--remove-label","ready,in-progress,rebase-strike"]] in-review,w:light'
  eject_world 'echo main'
  export FAKE_FLEET_REASONS="quota-paused success"
  loop --once
  check "a conflicting rebase strike whose fleet run pauses: paused" eq "$(field '"\(.outcome) \(.rebase.result)"')" "paused conflict"
  FACTORY_NOW=$((T0 + 3700)) FAKE_GH_NOW=$((T0 + 3700)); under_cap
  loop --once
  check "  resumed and built" eq "$RC $(field .outcome)" "0 built"
  check "  the hand-off removes rebase-strike (BUG if not: REBASE is not in the slot state)" \
    eq "$(label_edits) $(labels)" '[["--add-label","in-review","--remove-label","ready,in-progress,rebase-strike"]] in-review,w:light'
}

# ------------------------------------------------------------------ nothing secret leaves (ADR-0009)
# The search itself is tests/test_secret_scan.sh; here: what the loop does with its answer.
value_absent() {  # the login's value is in nothing that left the node, and in no log
  { git -C "$FAKE_GH_GIT" log --format=%B --all; command cat "$FAKE_GH_LOG"; printf '%s\n' "$OUT"
    jq -r '.issues[].comments[].body' "$FAKE_GH_ISSUES"; command cat "$WORLD/err"; } >"$WORLD/outbound.txt"
  ! grep -rqF -- "$LOGIN" "$WORLD/outbound.txt" "$FACTORY_HOME/run"
}
no_new_ref() { eq "$(git -C "$FAKE_GH_GIT" for-each-ref --format='%(objectname) %(refname)' | grep -v refs/locks/)" "$1"; }
secret_desk() {  # secret_desk <code> <refs before>
  # shellcheck disable=SC2034  # both are read by the evals below
  local code="$1" before="$2"
  check "$1: the desk, the loop goes on" eq "$RC $(field '"\(.outcome) \(.reason) \(.secret_scan)"')" "0 desk $1 $1"
  check "  the origin has no new ref, and there is no PR" \
    eval 'no_new_ref "$before" && [ "$(jq ".pulls // [] | length" "$FAKE_GH_ISSUES")" = 0 ]'
  check "  the comment names the code and says nothing was pushed; the marker has it too" \
    eval 'grep -qF "reason \`$code\`" <<<"$(last_comment)" && grep -qF "Nothing pushed." <<<"$(last_comment)" && eq "$(marker)" "$(want_marker "$code")"'
  check "  needs-desk, ready removed, lock released, no worktree, no slot state" \
    eq "$(labels) $(lock)$([ -e "$WT" ] && echo kept)$([ -e "$FACTORY_HOME/run/slot-1.json" ] && echo state)" "in-progress,needs-desk,w:light "
  check "  the value is in no comment, call, message or log" value_absent
}
case_secret_forms() {
  local form code refs tok
  tok="$(head -c 400 /dev/urandom | base64 -w0 | tr -d '+/=' | cut -c1-48)"
  while read -r form code; do
    run_setup
    refs="$(git -C "$FAKE_GH_GIT" for-each-ref --format='%(objectname) %(refname)')"
    case "$form" in
      plain) FAKE_FLEET_CONTENT="echo $LOGIN" ;;
      base64) FAKE_FLEET_CONTENT="echo $(printf 'x%s' "$LOGIN" | base64 -w0)" ;;
      hex) FAKE_FLEET_CONTENT="echo $(printf %s "$LOGIN" | od -An -v -tx1 | tr -d ' \n')" ;;
      url) FAKE_FLEET_CONTENT="echo $(jq -rn --arg v "$LOGIN" '$v | @uri')" ;;
      reversed) FAKE_FLEET_CONTENT="echo $(printf %s "$LOGIN" | rev)" ;;
      spaced) FAKE_FLEET_CONTENT="echo $(printf %s "$LOGIN" | sed 's/./& /g')" ;;
      pattern) FAKE_FLEET_CONTENT="echo sk-ant""-api03-$tok" ;;
      random) FAKE_FLEET_CONTENT="echo $tok" ;;
      binary) FAKE_FLEET_CONTENT=$'\xff\xfe\x01' ;;
      large) FAKE_FLEET_CONTENT="$(printf 'echo hello %.0s' {1..9400})" ;;
      symlink) FAKE_FLEET_CONTENT=/etc/hostname; export FAKE_FLEET_MODE=120000 ;;
    esac
    export FAKE_FLEET_CONTENT
    loop --once
    secret_desk "$code" "$refs"
  done <<'EOF2'
plain secret-login-plain
base64 secret-login-base64
hex secret-login-hex
url secret-login-url
reversed secret-login-reversed
spaced secret-login-spaced
pattern secret-pattern-claude
random secret-random-string
binary secret-binary-file
large secret-large-file
symlink secret-symlink
EOF2
}
case_secret_partial() {  # the partial branch of a pause or an ended claim is a push too
  local r refs
  for r in quota-paused wall-clock strikes-exhausted flail; do
    run_setup
    refs="$(git -C "$FAKE_GH_GIT" for-each-ref --format='%(objectname) %(refname)')"
    export FAKE_FLEET_REASON="$r" FAKE_FLEET_CONTENT="echo $LOGIN"
    loop --once
    check "fleet ended with $r" eq "$(field .fleet.reason)" "$r"
    secret_desk secret-login-plain "$refs"
  done
}
case_secret_scan_error() {  # it could not look: nothing is pushed, and the slot stops
  local r
  for r in success quota-paused flail; do
    run_setup
    rm "$HOME/.claude/.credentials.json"
    export FAKE_FLEET_REASON="$r"
    loop --once
    check "$r, and the login cannot be read: exit 1, released" \
      eq "$RC $(field '"\(.outcome) \(.reason) \(.secret_scan)"')" "1 released secret-scan-error error"
    check "  nothing pushed, no attest note, the lock released, no slot state" \
      eval '[ -z "$(pushed)$(lock)" ] && no_notes && [ ! -e "$FACTORY_HOME/run/slot-1.json" ]'
  done
}
case_secret_clean() {  # an ordinary build: searched, then pushed; a public name of the node is no secret
  run_setup
  jq -n '{oauthAccount: {displayName: "dev-box", emailAddress: "someone@example.invalid"}}' >"$HOME/.claude.json"
  loop --once
  check "an ordinary build is searched and pushed" eq "$RC $(field '"\(.outcome) \(.secret_scan)"') $([ -n "$(pushed)" ] && echo pushed)" "0 built pass pushed"
  check "  the search comes before the push" eq "$(field '(.actions | index("secret-scan")) < (.actions | index("push ticket/T-run/dev-box"))')" true
}
case_reason_closed_list() {  # what goes into a comment from fleet's document is one of fleet's own words
  local v=ab12cd34-0a1b-4c2d-8e3f-a1b2c3d4e5f6
  run_setup
  export FAKE_FLEET_REASON="$v"
  loop --once
  check "a reason of small letters that fleet does not have (an account's UUID): unrecognized" eq "$RC $(field .reason)" "1 unrecognized"
  check "  it is in no comment and not in the ledger" \
    eval '! jq -r ".issues[].comments[].body" "$FAKE_GH_ISSUES" | grep -qF "$v" && ! grep -qF "$v" "$FACTORY_HOME/run/ledger.jsonl"'
}

for c in ${CASES:-success scope-fail rails-fail no-adversarial-review tamper policy-render policy-missing-root policy-render-lib \
                  quota-paused wall-clock resume-in-place resume-cap lock-lost success-handoff lock-lost-before-push \
                  pr-open-once-fails pr-open-twice-fails budget-override strikes-exhausted flail desk-marker \
                  review-unavailable anything-else argv resume lapsed-range no-transcript once governor dry-run guards \
                  fakes bwrap-shim rebase-clean rebase-conflict rebase-ineligible rebase-none rebase-gated \
                  rebase-survives rebase-malformed-line attest-error attest-second-ticket \
                  secret-forms secret-partial secret-scan-error secret-clean reason-closed-list}; do
  run_case "$c"
done
[ "$FAILED" = 0 ]
