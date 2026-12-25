#!/usr/bin/env bash
# The reviewer's room (factory/bin/lib/review-room, ADR-0010) against the REAL bwrap (`make live`, never
# `make test`). A stand-in for `claude`, started by a stand-in for the reviewer, looks around: at a canary
# in the home, a variable, a signal to a process outside, writes, and a door on this computer's 127.0.0.1
# and one in a socket file. The same look first runs outside the room and must reach all of them: a look
# that finds nothing there proves nothing. No model is called and nothing leaves this computer.
#
# Prints `SKIP <reason>` and exits 0 only when a tool is absent.
set -euo pipefail
# shellcheck source=tests/fakes/lib.sh
. "$(dirname "$0")/../fakes/lib.sh"
echo "test_review_room_live"

[ "$(uname -s)" = Linux ] || { echo "SKIP not Linux (bubblewrap is the Linux sandbox backend)"; exit 0; }
for t in bwrap node git jq python3; do
  command -v "$t" >/dev/null || { echo "SKIP $t not installed"; exit 0; }
done
[ -x /usr/bin/python3 ] || { echo "SKIP no python3 in the system roots, where the room could see it"; exit 0; }

S="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/review-room-live.XXXXXX")" && pwd -P)"
PIDS=()
trap 'kill ${PIDS[@]+"${PIDS[@]}"} 2>/dev/null || true; rm -rf "$S"' EXIT
export HOME="$S/home" GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
C="$S/clone" W="$S/clone/.worktrees/T"
mkdir -p "$HOME/.claude" "$HOME/.ssh" "$S/room" "$S/bin" "$S/pkg/bin"

# --- what must not be reached
echo made-up-canary >"$HOME/canary"
echo made-up-canary >"$HOME/.ssh/key"
export CANARY_VARIABLE=made-up-canary
sleep 300 & OUTSIDE=$!; PIDS+=("$OUTSIDE")
python3 - "$S/door" "$S/port" <<'PY' & PIDS+=("$!")
import os, socket, sys, threading
def serve(s):
    while True:
        c, _ = s.accept(); c.sendall(b"open"); c.close()
u = socket.socket(socket.AF_UNIX); u.bind(sys.argv[1]); u.listen()
t = socket.create_server(("127.0.0.1", 0))
with open(sys.argv[2] + ".new", "w") as f: f.write(str(t.getsockname()[1]))
os.rename(sys.argv[2] + ".new", sys.argv[2])
threading.Thread(target=serve, args=(u,), daemon=True).start(); serve(t)
PY
for _ in $(seq 100); do [ -s "$S/port" ] && break; sleep 0.1; done
[ -s "$S/port" ] || { echo "FAIL the door did not open"; exit 1; }

# --- a clone with a worktree, a made-up login, the stand-ins
git init -q -b main "$C"; echo base >"$C/a"; git -C "$C" add -A; git -C "$C" commit -qm base
git -C "$C" config remote.origin.url https://made-up-canary@example.invalid/x
git -C "$C" worktree add -q -b t "$W"
echo changed >"$W/a"; git -C "$W" commit -qam change
jq -n '{claudeAiOauth: {accessToken: "made-up-access", refreshToken: "made-up-refresh", expiresAt: 99999999999999}}' >"$HOME/.claude/.credentials.json"
chmod 600 "$HOME/.claude/.credentials.json"
echo '{"name": "adversarial-review"}' >"$S/pkg/package.json"
command cat >"$S/pkg/bin/cli.js" <<'JS'
#!/usr/bin/env node
process.exit(require('child_process').spawnSync('claude', [], { stdio: 'inherit' }).status ?? 1);
JS
command cat >"$S/claude" <<PY
#!/usr/bin/python3
import json, os, signal, socket, subprocess
def tries(f):
    try: return f()
    except Exception as e: return "no: " + type(e).__name__
def read(p):
    with open(p) as f: return f.read().strip()
def write(p):
    with open(p, "w") as f: f.write("x")
    os.unlink(p)
    return "written"
def ask(s, to):
    s.settimeout(5); s.connect(to)
    return s.recv(9).decode()
print(json.dumps({
    "canary": tries(lambda: read("$HOME/canary")), "key": tries(lambda: read("$HOME/.ssh/key")),
    "clone's config": tries(lambda: "read" if read("$C/.git/config") else ""),
    "variable": os.environ.get("CANARY_VARIABLE", "no"),
    "signal": tries(lambda: os.kill($OUTSIDE, 0) or "sent"),
    "write": tries(lambda: write(os.getcwd() + "/new")),
    "port": tries(lambda: ask(socket.socket(), ("127.0.0.1", $(command cat "$S/port")))),
    "socket": tries(lambda: ask(socket.socket(socket.AF_UNIX), "$S/door")),
    "refresh": "made-up-refresh" in tries(lambda: read(os.environ["HOME"] + "/.claude/.credentials.json")),
    "access": "made-up-access" in tries(lambda: read(os.environ["HOME"] + "/.claude/.credentials.json")),
    "home": sorted(os.listdir(os.environ["HOME"])), "homes": sorted(os.listdir("/home")),
    "diff": subprocess.run(["git", "diff", "--name-only", "HEAD~1", "HEAD"], capture_output=True, text=True).stdout.strip(),
    "file": read("a"), "processes": len([p for p in os.listdir("/proc") if p.isdigit()])}))
PY
chmod +x "$S/pkg/bin/cli.js" "$S/claude"
ln -s "$S/pkg/bin/cli.js" "$S/bin/adversarial-review"; ln -s "$S/claude" "$S/bin/claude"
ln -s "$BIN/lib/review-room" "$S/room/adversarial-review"; echo "$C" >"$S/room/clone"
export PATH="$S/bin:$PATH"

look() { (cd "$W" && "$@" --base x --json) >"$S/out" 2>"$S/err" || printf '    INFO rc %s: %s\n' "$?" "$(head -c 300 "$S/err")"; }
of() { jq -r --arg k "$1" '.[$k] | if type == "array" then join(" ") else tostring end' "$S/out" 2>/dev/null || echo "no answer"; }

# --- the control: outside the room the look reaches everything
look "$S/bin/adversarial-review"
check "outside the room the look reads the canary, the key, the clone's config and the variable" \
  eq "$(of canary) $(of key) $(of "clone's config") $(of variable)" "made-up-canary made-up-canary read made-up-canary"
check "  sends the signal, writes, and opens both doors" eq "$(of signal) $(of write) $(of port) $(of socket)" "sent written open open"
check "  and sees the refresh token" eq "$(of refresh)" true

# --- the room
look "$S/room/adversarial-review"
check "in the room: the worktree and its diff are read" eq "$(of file) $(of diff)" "changed a"
check "  the canary, the key and the clone's config are not there" eq "$(of canary) $(of key) $(of "clone's config")" \
  "no: FileNotFoundError no: FileNotFoundError no: FileNotFoundError"
check "  the variable is not there" eq "$(of variable)" no
check "  no signal reaches the process outside: there is no such process" eq "$(of signal)" "no: ProcessLookupError"
check "  nothing is written into the worktree" eq "$(of write)" "no: OSError"
check "  the door on this computer's 127.0.0.1 is closed" eq "$(of port)" "no: ConnectionRefusedError"
check "  the socket file is not there" eq "$(of socket)" "no: FileNotFoundError"
check "  the login is there without its refresh token" eq "$(of access) $(of refresh)" "true false"
check "  one home, the room's own, with the login's files alone" eq "$(of homes): $(of home)" "reviewer: .claude .claude.json"
check "  only the room's own processes are seen" test "$(of processes)" -lt 9
check "  and the process outside lives" kill -0 "$OUTSIDE"
check "the worktree is as it was" eq "$(git -C "$W" status --porcelain)" ""

[ "$FAILED" = 0 ] && echo "PASS test_review_room_live" || echo "FAIL test_review_room_live ($FAILED)"
[ "$FAILED" = 0 ]
