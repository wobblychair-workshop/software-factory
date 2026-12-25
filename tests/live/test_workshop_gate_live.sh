#!/usr/bin/env bash
# `make test` in the room where a build's tests run (`make live`, never `make test`; ADR-0008). Against the
# REAL bwrap and the REAL fleet that run.sh pins: `new Sandbox(...)` from fleet's own lib/sandbox.mjs, the env
# of repoCommandEnv, and the shim as run.sh links it. The fixture is this repo's working tree in a clone, with a
# worktree that holds a small build, as fleet cuts one for the gate.
#
# It shows: a good toy green and a broken one red, each by its own test alone; the room's /dev, /proc and
# /tmp work; no mount of the shim can write to the computer; the network is cut.
#
# Prints `SKIP <reason>` and exits 0 only when a tool is absent. FACTORY_FLEET_DIR names another copy of
# @adlc/fleet.
set -euo pipefail
# shellcheck source=tests/fakes/lib.sh
. "$(dirname "$0")/../fakes/lib.sh"
echo "test_workshop_gate_live"

[ "$(uname -s)" = Linux ] || { echo "SKIP not Linux (bubblewrap is the Linux sandbox backend)"; exit 0; }
for t in bwrap node npx npm jq git curl; do
  command -v "$t" >/dev/null || { echo "SKIP $t not installed"; exit 0; }
done
PIN="$(sed -nE 's/.*FACTORY_FLEET:-npx -y @adlc\/cli@([^ }]+) fleet\}.*/\1/p' "$BIN/run.sh")"
check "run.sh names the fleet it pins" test -n "$PIN"
[ -n "$PIN" ] || { echo "FAIL test_workshop_gate_live ($FAILED)"; exit 1; }
FLEET="${FACTORY_FLEET_DIR:-}"
if [ -z "$FLEET" ]; then
  npx -y "@adlc/cli@$PIN" --version >/dev/null 2>&1 || { echo "SKIP @adlc/cli@$PIN not installable"; exit 0; }
  for p in "$(npm config get cache)"/_npx/*/node_modules/@adlc/cli/package.json; do
    [ "$(jq -r .version "$p" 2>/dev/null)" = "$PIN" ] && { FLEET="$(dirname "$p")/../fleet"; break; }
  done
fi
[ -n "$FLEET" ] && [ -f "$FLEET/lib/sandbox.mjs" ] || { echo "SKIP no @adlc/fleet beside @adlc/cli@$PIN in the npx cache"; exit 0; }
FLEET="$(cd "$FLEET" && pwd)"

S="$(mktemp -d)"
trap 'rm -rf "$S"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
C="$S/clone" W="$S/clone/.worktrees/T/.worktrees/fleet-t-gate"
mkdir -p "$C"
(cd "$REPO_ROOT" && git ls-files -z --cached --others --exclude-standard | tar -c --null -T - ) | tar -x -C "$C"
git init -q -b main "$C"; git -C "$C" add -A; git -C "$C" commit -qm main
git -C "$C" update-ref refs/remotes/origin/main HEAD
git -C "$C" worktree add -q -b fleet/t "$W"
mkdir "$S/shim"   # as run.sh makes it for a slot
ln -s "$BIN/lib/bwrap-shim" "$S/shim/bwrap"
printf '%s\n' "$PIN" >"$S/shim/fleet-pin"
printf '%s\n' "$C" >"$S/shim/clone"

room() {  # room <command>: a gate command as fleet runs it; sets RC and OUT
  local o
  mkdir -p "$W/.fleet-home"
  o="$(FLEET_DIR="$FLEET" FLEET_PATH="$S/shim:$PATH" WT="$W" SCRIPT="$1" node --input-type=module -e '
    import { join } from "node:path";
    import { spawnSync } from "node:child_process";
    const F = process.env.FLEET_DIR, worktree = process.env.WT, syntheticHome = join(worktree, ".fleet-home");
    const { Sandbox, SANDBOX_MODES, detectBackend } = await import(`${F}/lib/sandbox.mjs`);
    const { repoCommandEnv } = await import(`${F}/lib/env-scrub.mjs`);
    const script = process.env.SCRIPT;
    process.env.PATH = process.env.FLEET_PATH;
    let res = {};
    const sb = new Sandbox({ mode: SANDBOX_MODES.SANDBOX, backend: detectBackend(), worktree, syntheticHome, exec: async (a, opts) => {
      const r = spawnSync(a[0], a.slice(1), { cwd: worktree, env: opts.env, encoding: "utf8", timeout: 60000 });
      res = { status: r.status, out: (r.stdout ?? "") + (r.stderr ?? "") + (r.error ? String(r.error) : "") };
      return res.out;
    } });
    await sb.run(["/bin/sh", "-c", script], { env: repoCommandEnv(process.env, { syntheticHome }) });
    console.log(JSON.stringify(res));
  ')"
  RC="$(jq -r .status <<<"$o")" OUT="$(jq -r .out <<<"$o")"
}

# --- the toy: two files and a line in the index
mkdir -p "$W/workshop/hello-tank"
printf '#!/usr/bin/env bash\necho "hello from the workshop"\n' >"$W/workshop/hello-tank/hello.sh"
command cat >"$W/workshop/hello-tank/test.sh" <<'TOY'
#!/usr/bin/env bash
set -euo pipefail
here="${BASH_SOURCE[0]%/*}"
[ "$(bash "$here/hello.sh")" = "hello from the workshop" ]
echo "PASS hello-tank"
TOY
echo '- hello-tank: says hello from the workshop' >>"$W/workshop/INDEX.md"
git -C "$W" add -A; git -C "$W" commit -qm toy
room "make test"
check "the toy: \`make test\` is green in the room, by the toy's own test alone" \
  eq "$RC $(tr '\n' '|' <<<"$OUT")" "0 gate: slug hello-tank|PASS hello-tank|PASS workshop/hello-tank/test.sh|"
sed -i 's/hello from/goodbye from/' "$W/workshop/hello-tank/hello.sh"
git -C "$W" commit -qam broken
room "make test"
check "a broken toy is red, by the same test" \
  eq "$RC $(grep -cxF 'gate: slug hello-tank' <<<"$OUT") $(grep -cxF 'FAIL workshop/hello-tank/test.sh' <<<"$OUT")" "2 1 1"

# --- what the room can do
room 'echo x 2>/dev/null >/dev/null && t=$(mktemp) && echo y >$t && cat $t && echo a b | awk "{print \$2}" && ls /proc | grep -c "^[0-9]"'
check "its /dev/null, mktemp, awk and /proc work, and /proc shows the room's own processes only" \
  test "$RC" = 0 -a "$(sed -n 1,2p <<<"$OUT" | tr '\n' ' ')" = "y b " -a "$(sed -n 3p <<<"$OUT")" -lt 12
probe="$(basename "$S")"
room "echo x >/tmp/$probe-canary; echo x >/dev/shm/$probe-canary; ls -A /tmp | grep canary"
check "a file in its /tmp and /dev/shm is there for the room" eq "$OUT" "$probe-canary"
check "  and not on the computer" test ! -e "/tmp/$probe-canary" -a ! -e "/dev/shm/$probe-canary"
room "for d in /usr /usr/bin /etc/ssl /etc/alternatives /run/factory/changed-paths /etc/hosts /etc/resolv.conf; do
  if [ -d \$d ]; then p=\$d/$probe; else p=\$d; fi
  if (echo x >>\$p) 2>/dev/null; then echo WROTE \$d; else echo no; fi; done | sort | uniq -c | tr -s ' '"
check "none of the seven mounts of the computer can be written" eq "$OUT" " 7 no"
room 'chmod u+w /run/factory/changed-paths 2>&1; rm -f /run/factory/changed-paths 2>&1; mount -o remount,rw /usr 2>&1; ls /run/factory; ls -A "$HOME/.." >/dev/null && ls /home /root /mnt /var 2>&1 | grep -vc "No such"'
check "the list cannot be made writable or taken away" grep -qx changed-paths <<<"$OUT"
room 'curl -sS -m 5 https://1.1.1.1 2>&1; echo "rc $?"; ls /sys/class/net 2>/dev/null; grep -c : /proc/net/dev; (exec 3<>/dev/tcp/127.0.0.1/22) 2>&1 | head -n1'
check "the network is cut: no connection, and the loopback is the one interface" \
  test "$(sed -n 's/^rc //p' <<<"$OUT")" != 0 -a "$(grep -cx 1 <<<"$OUT")" = 1

[ "$FAILED" = 0 ] && echo "PASS test_workshop_gate_live" || echo "FAIL test_workshop_gate_live ($FAILED)"
[ "$FAILED" = 0 ]
