#!/usr/bin/env bash
# The room of fleet's reviewer (factory/bin/lib/review-room, ADR-0010). Offline: a stand-in for bwrap
# writes down the arguments it got and what came through the pipes, and asks the proxy from the room's
# side. The real room: tests/live/test_review_room_live.sh.
set -euo pipefail
# shellcheck source=tests/fakes/lib.sh
. "$(dirname "$0")/fakes/lib.sh"
ROOM="$BIN/lib/review-room"

setup() {  # a clone with one worktree, a made-up login, the reviewer's package, the link run.sh makes
  WORLD="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/review-room.XXXXXX")" && pwd -P)"
  # shellcheck disable=SC2064  # expand now: WORLD is per case
  trap "rm -rf '$WORLD'" EXIT
  export HOME="$WORLD/home" TMPDIR="$WORLD/tmp" GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  C="$WORLD/clone" W="$WORLD/clone/.worktrees/T/.worktrees/fleet-t-gate" LINK="$WORLD/room/adversarial-review"
  mkdir -p "$HOME/.claude" "$TMPDIR" "$WORLD/room" "$WORLD/bin" "$WORLD/shim" "$WORLD/pkg/bin"
  git init -q -b main "$C"; echo a >"$C/a"; git -C "$C" add -A; git -C "$C" commit -qm base
  git -C "$C" pack-refs --all
  git -C "$C" config remote.origin.url https://made-up-key@example.invalid/x
  git -C "$C" worktree add -q -b fleet/t "$W"; git -C "$C" worktree add -q -b other "$C/.worktrees/other"
  jq -n '{claudeAiOauth: {accessToken: "made-up-access", refreshToken: "made-up-refresh", expiresAt: 99999999999999, scopes: ["a"]}, mcpOAuth: {x: "made-up-other"}}' \
    >"$HOME/.claude/.credentials.json"
  chmod 600 "$HOME/.claude/.credentials.json"
  jq -n '{model: "claude-opus-5-6", hooks: {x: 1}, env: {KEY: "made-up-env"}}' >"$HOME/.claude/settings.json"
  echo '{"name": "adversarial-review"}' >"$WORLD/pkg/package.json"
  printf '#!/bin/sh\n' >"$WORLD/pkg/bin/cli.js"; printf '#!/bin/sh\n' >"$WORLD/claude.real"
  chmod +x "$WORLD/pkg/bin/cli.js" "$WORLD/claude.real"
  ln -s "$WORLD/pkg/bin/cli.js" "$WORLD/bin/adversarial-review"; ln -s "$WORLD/claude.real" "$WORLD/bin/claude"
  ln -s "$ROOM" "$LINK"; echo "$C" >"$WORLD/room/clone"
  ln -s "$BIN/lib/bwrap-shim" "$WORLD/shim/bwrap"
  command cat >"$WORLD/bin/bwrap" <<'JS'
#!/usr/bin/env node
const fs = require('fs'), net = require('net'), a = process.argv.slice(2), data = {};
a.forEach((x, i) => { if (x === '--ro-bind-data' || x === '--file') data[a[i + 2]] = fs.readFileSync(Number(a[i + 1]), 'utf8'); });
const ask = (first) => new Promise((done) => {
  const s = net.connect(a[a.indexOf('/run/factory/egress.sock') - 1]); let t = '';
  s.on('data', (d) => { t += d; }); s.on('close', () => done(t.split('\r\n')[0])); s.on('error', (e) => done(e.code)); s.write(first);
});
(async () => {
  const asked = [];
  for (const q of ['CONNECT example.com:443 HTTP/1.1\r\n\r\n', 'CONNECT api.anthropic.com:80 HTTP/1.1\r\n\r\n', 'CONNECT api.anthropic.com.example.com:443 HTTP/1.1\r\n\r\n',
    'CONNECT 127.0.0.1:443 HTTP/1.1\r\n\r\n', 'GET http://api.anthropic.com/ HTTP/1.1\r\n\r\n', 'x'.repeat(9000)]) asked.push(await ask(q));
  fs.writeFileSync(process.env.SEEN, JSON.stringify({ args: a, data, asked }));
  console.log('{"verdict":"approve"}');
  process.exit(Number(process.env.ROOM_RC ?? 0));
})();
JS
  chmod +x "$WORLD/bin/bwrap"
  export SEEN="$WORLD/seen.json"
  export PATH="$WORLD/room:$WORLD/shim:$WORLD/bin:$PATH"
}
review() {  # review [args...]: as fleet starts it; sets RC, OUT, ERR
  rm -f "$SEEN"; RC=0
  OUT="$(cd "$W" && "$LINK" "$@" 2>"$WORLD/err")" || RC=$?
  ERR="$(command cat "$WORLD/err")"
}
refused() {  # refused <what> <words>: exit 1, no verdict, no room, and the reason
  review --base x
  check "$1: no review" eq "$RC [$OUT] $([ -e "$SEEN" ] && echo started) $ERR" "1 []  review-room: $2; no review"
}
seen() { jq -r "$@" "$SEEN"; }
mounts() { seen '.args as $a | range($a | index("--")) | select($a[.] == "'"$1"'") | "\($a[. + 1]) \($a[. + 2])"'; }

case_room() {
  setup
  review --base abc --json --fail-on medium
  check "fleet's verdict and exit code come through" eq "$RC $OUT" '0 {"verdict":"approve"}'
  ROOM_RC=2 review --base abc
  check "  exit 2 (needs attention) too" eq "$RC" 2
  review --base abc --json --fail-on medium
  check "every namespace is new, the environment empty, and the network is not shared" \
    eq "$(seen '[.args[] | select(test("^--(unshare|share|clearenv|die|new-session)"))] | join(" ")')" "--unshare-all --die-with-parent --new-session --clearenv"
  check "no writable bind at all" eq "$(seen '[.args[] | select(IN("--bind", "--bind-try", "--dev-bind", "--dev-bind-try", "--bind-data", "--bind-fd"))] | length')" 0
  local g="$C/.git" e; e="$g/worktrees/$(basename "$W")"
  check "read-only from this computer: the worktree, what a diff needs of its git folder, the programs, one socket" \
    eq "$(mounts --ro-bind | grep -vE '^(/usr|/bin|/sbin|/lib|/lib64|/etc/ssl|/etc/alternatives) ' | sed "s#$TMPDIR/review-room-[^/]*/#TMP/#")" \
       "$W /work
$g/objects /run/factory/git/objects
$g/refs /run/factory/git/refs
$g/packed-refs /run/factory/git/packed-refs
$g/HEAD /run/factory/git/HEAD
$e/HEAD /run/factory/git/worktrees/fleet-t-gate/HEAD
$e/index /run/factory/git/worktrees/fleet-t-gate/index
$e/commondir /run/factory/git/worktrees/fleet-t-gate/commondir
$e/gitdir /run/factory/git/worktrees/fleet-t-gate/gitdir
$(node -p 'fs.realpathSync(process.execPath)') /run/factory/bin/node
$WORLD/claude.real /run/factory/claude
$WORLD/pkg /run/factory/reviewer
$ROOM /run/factory/review-room
TMP/egress.sock /run/factory/egress.sock"
  check "the worktree's .git is written anew" eq "$(seen '.data["/work/.git"]')" "gitdir: /run/factory/git/worktrees/fleet-t-gate"
  check "the login has no refresh token and nothing beside it" \
    eq "$(seen '.data["/home/reviewer/.claude/.credentials.json"] | fromjson | tojson')" '{"claudeAiOauth":{"accessToken":"made-up-access","expiresAt":99999999999999,"scopes":["a"]}}'
  check "of the settings only the model's name" eq "$(seen '.data["/home/reviewer/.claude/settings.json"]')" '{"model":"claude-opus-5-6"}'
  check "no made-up secret is in an argument" eq "$(seen '[.args[] | select(test("made-up"))] | length')" 0
  check "claude is started without the settings, hooks and servers of the build" \
    eq "$(seen '.data["/run/factory/bin/claude"] | rtrimstr("\n")' | tail -n1)" 'exec /run/factory/claude --setting-sources user --strict-mcp-config "$@"'
  check "the command: the way out, then the reviewer with fleet's arguments" \
    eq "$(seen '.args[(.args | index("--")) + 1:] | join(" ")')" \
       "/run/factory/bin/node /run/factory/review-room --inside /run/factory/egress.sock -- /run/factory/bin/node /run/factory/reviewer/bin/cli.js --base abc --json --fail-on medium"
  check "the way out refuses another name, port, address, a plain request and a long head" \
    eq "$(seen '.asked | unique | join(",")')" "HTTP/1.1 403 Forbidden"
  check "nothing is left in the temporary folder" eq "$(ls -A "$TMPDIR")" ""
}

case_git_is_not_believed() {
  setup
  echo "gitdir: $C/.git/worktrees/other" >"$W/.git"
  review --base x
  check "a .git that a build wrote again: the clone says which entry it is" \
    eq "$RC $(seen '.data["/work/.git"]')" "0 gitdir: /run/factory/git/worktrees/fleet-t-gate"
  rm "$W/.git"; ln -s /etc/passwd "$W/.git"
  refused "a .git that is a link" "the worktree's .git is no plain file"
  rm "$W/.git"; echo "gitdir: x" >"$W/.git"; rm -r "$C/.git/worktrees/fleet-t-gate"
  refused "a folder that is no worktree of the clone" "this folder is no worktree of the clone"
}

case_fails_closed() {
  setup
  local cred="$HOME/.claude/.credentials.json" keep="$WORLD/keep.json"
  command cp -p "$cred" "$keep"
  back() { rm -rf "$cred"; command cp -p "$keep" "$cred"; }
  rm "$cred"; refused "no login" "no login of claude, or it is a link"
  ln -s "$keep" "$cred"; refused "a login that is a link" "no login of claude, or it is a link"; back
  chmod 644 "$cred"; refused "a login that others can read" "the login of claude is not a file of this user alone"; back
  echo '{"made-up-access' >"$cred"; refused "a broken login, and its text is not said" "the login of claude cannot be read"; back
  jq '.claudeAiOauth.expiresAt = 1000' "$keep" >"$cred"; refused "a login that has run out" "the login of claude has run out"; back
  jq 'del(.claudeAiOauth.accessToken)' "$keep" >"$cred"; refused "a login without a token" "the login of claude holds no access token"; back
  rm "$WORLD/room/clone"; refused "no clone beside the link" "the clone's folder is not written beside this link"; echo "$C" >"$WORLD/room/clone"
  rm "$WORLD/bin/adversarial-review"; refused "no real reviewer behind it" "no other adversarial-review on PATH"
  ln -s "$ROOM" "$WORLD/bin/adversarial-review"; refused "  the room itself is not the real one" "no other adversarial-review on PATH"
  rm "$WORLD/bin/adversarial-review"; ln -s "$WORLD/pkg/bin/cli.js" "$WORLD/bin/adversarial-review"
  echo '{"name": "x"}' >"$WORLD/pkg/package.json"; refused "a reviewer that is not in its package" "$WORLD/bin/adversarial-review is not in a package called adversarial-review"
  echo '{"name": "adversarial-review"}' >"$WORLD/pkg/package.json"
  # Only the shim is left, and the room does not lean on it. A closed PATH, so that no real bwrap is found.
  mkdir "$WORLD/sys"; ln -s "$(command -v node)" "$WORLD/sys/node"; ln -s "$(command -v env)" "$WORLD/sys/env"
  rm "$WORLD/bin/bwrap"
  RC=0; ERR="$(cd "$W" && PATH="$WORLD/room:$WORLD/shim:$WORLD/bin:$WORLD/sys" "$LINK" --base x 2>&1)" || RC=$?
  check "no bubblewrap but the shim: no review" eq "$RC $ERR" "1 review-room: no bubblewrap on PATH; no review"
}

case_way_out() {
  setup
  # The other end is a stand-in: the proxy hands a CONNECT on to the name it was asked for, bytes unchanged.
  check "the one name on the list is reached, and bytes go both ways" eq "$(node -e '
    const net = require("net"), room = require(process.argv[1]);
    const far = net.createServer((s) => s.on("data", (d) => s.end("got " + d))).listen(0, "127.0.0.1", () => {
      let to = "";
      const p = room.proxy((h, port) => { to = h + ":" + port; return net.connect(far.address().port, "127.0.0.1"); }).listen(process.argv[2], () => {
        const c = net.connect(process.argv[2]); let t = "";
        c.write("CONNECT api.anthropic.com:443 HTTP/1.1\r\nHost: x\r\n\r\nhello");
        c.on("data", (d) => { t += d; }); c.on("close", () => { console.log(to, JSON.stringify(t)); process.exit(0); });
      });
    });' "$ROOM" "$WORLD/s")" 'api.anthropic.com:443 "HTTP/1.1 200 Connection Established\r\n\r\ngot hello"'
  check "the list holds one name" eq "$(node -p 'require(process.argv[1]).EGRESS.join()' "$ROOM")" "api.anthropic.com:443"
  # The room's side, without a room: the command gets the proxy's address, and its exit code comes back.
  local rc=0 out
  out="$("$ROOM" --inside "$WORLD/none" -- /bin/sh -c 'echo "$HTTPS_PROXY" | sed "s/[0-9]*$/PORT/"; exit 7')" || rc=$?
  check "inside: the command gets a proxy on 127.0.0.1, and its exit code comes back" eq "$rc $out" "7 http://127.0.0.1:PORT"
}

cd "$REPO_ROOT"
echo "test_review_room"
for c in room git-is-not-believed fails-closed way-out; do run_case "$c"; done
[ "$FAILED" = 0 ]
