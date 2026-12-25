#!/usr/bin/env bash
# A test that a build wrote cannot signal a process outside its room (`make live`, never `make test`;
# ADR-0006, amendment 2026-12-25). Against the REAL bwrap and the REAL fleet that run.sh pins.
#
# The room is the one fleet runs a gate command in: `new Sandbox(...)` from fleet's own lib/sandbox.mjs
# with the settings of lib/live-deps.mjs sandboxFor, the env of repoCommandEnv, and the PATH that run.sh
# gives fleet. From inside, a script sends TERM to a process that this test started outside.
#
# This look asks for no pin. It takes the fleet version from run.sh, whatever it is, and puts the bwrap
# shim on PATH only while the shim is there; at a pin that the shim does not know, the shim adds nothing,
# so the look sees fleet's own room. It stays when the shim goes: red here means that a build's test can
# end every process of the node's user.
#
# Prints `SKIP <reason>` and exits 0 only when a tool is absent. FACTORY_FLEET_DIR names another copy of
# @adlc/fleet.
set -euo pipefail
# shellcheck source=tests/fakes/lib.sh
. "$(dirname "$0")/../fakes/lib.sh"
echo "test_room_signal_live"

[ "$(uname -s)" = Linux ] || { echo "SKIP not Linux (bubblewrap is the Linux sandbox backend)"; exit 0; }
for t in bwrap node npx npm jq; do
  command -v "$t" >/dev/null || { echo "SKIP $t not installed"; exit 0; }
done
PIN="$(sed -nE 's/.*FACTORY_FLEET:-npx -y @adlc\/cli@([^ }]+) fleet\}.*/\1/p' "$BIN/run.sh")"
check "run.sh names the fleet it pins" test -n "$PIN"
[ -n "$PIN" ] || { echo "FAIL test_room_signal_live ($FAILED)"; exit 1; }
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
PIDS=()
trap 'kill ${PIDS[@]+"${PIDS[@]}"} 2>/dev/null || true; rm -rf "$S"' EXIT
FLEET_PATH="$PATH" shim=none
if [ -f "$BIN/lib/bwrap-shim" ]; then   # as run.sh links it for a slot
  mkdir "$S/shim"
  ln -s "$BIN/lib/bwrap-shim" "$S/shim/bwrap"
  printf '%s\n' "$PIN" >"$S/shim/fleet-pin"
  FLEET_PATH="$S/shim:$PATH" shim="lib/bwrap-shim"
fi
printf '    INFO %s; @adlc/fleet %s; shim: %s\n' "$(bwrap --version 2>&1 | head -n1)" "$(jq -r .version "$FLEET/package.json")" "$shim"

target() { sleep 300 & T=$!; PIDS+=("$T"); }   # a process of this user, outside every room
alive() { if kill -0 "$1" 2>/dev/null; then echo alive; else echo gone; fi; }
# What the look runs, in a room or not. No redirection in it: the tests' room has no /dev/null, and a
# failed redirection would keep `kill` from running and look like a wall. So bash's own words are kept.
send() { printf 'LC_ALL=C; if kill -TERM %s; then echo SENT; else echo not-sent; fi' "$1"; }

# --- controls: outside a room, and in a room that has no PID namespace, the signal arrives
target
check "outside a room the signal is sent" eq "$(bash -c "$(send "$T")")" SENT
wait "$T" 2>/dev/null || true
check "  and it ends the process" eq "$(alive "$T")" gone
target
got="$(bwrap --ro-bind / / --dev /dev bash -c "$(send "$T")" 2>&1 || true)"
check "in a room without a PID namespace the signal is sent (the look can see a hole)" eq "$got" SENT
if [ "$got" = SENT ]; then wait "$T" 2>/dev/null || true; fi
check "  and it ends the process outside" eq "$(alive "$T")" gone

# --- the room of a build's tests
target
mkdir -p "$S/wt/.fleet-home"
out="$(FLEET_DIR="$FLEET" FLEET_PATH="$FLEET_PATH" WT="$S/wt" SCRIPT="$(send "$T")" node --input-type=module -e '
  import { join } from "node:path";
  import { spawnSync } from "node:child_process";
  const F = process.env.FLEET_DIR, worktree = process.env.WT, syntheticHome = join(worktree, ".fleet-home");
  const { Sandbox, SANDBOX_MODES, detectBackend } = await import(`${F}/lib/sandbox.mjs`);
  const { repoCommandEnv } = await import(`${F}/lib/env-scrub.mjs`);
  const script = process.env.SCRIPT;
  process.env.PATH = process.env.FLEET_PATH;
  const backend = detectBackend();
  let res = {};
  const sb = new Sandbox({ mode: SANDBOX_MODES.SANDBOX, backend, worktree, syntheticHome, exec: async (a, opts) => {
    const r = spawnSync(a[0], a.slice(1), { cwd: worktree, env: opts.env, encoding: "utf8", timeout: 60000 });
    res = { argv0: a[0], status: r.status, stdout: r.stdout ?? "", stderr: r.error ? String(r.error) : (r.stderr ?? "") };
    return res.stdout;
  } });
  await sb.run(["/bin/bash", "-c", script], { env: repoCommandEnv(process.env, { syntheticHome }) });
  console.log(JSON.stringify({ ...res, backend: backend?.name ?? null }));
')"
check "the room is fleet's own, on bubblewrap, and it started" eq "$(jq -r '"\(.backend) \(.argv0) \(.status)"' <<<"$out")" "bubblewrap bwrap 0"
[ "$(jq -r .status <<<"$out")" = 0 ] || printf '    INFO the room said: %s\n' "$(jq -r .stderr <<<"$out")"
check "from the tests' room the signal is not sent" eq "$(jq -r '.stdout | rtrimstr("\n")' <<<"$out")" not-sent
check "  because there is no such process in there" eq "$(jq -r '.stderr | test("No such process")' <<<"$out")" true
sleep 0.2
check "  and the process outside lives" eq "$(alive "$T")" alive

[ "$FAILED" = 0 ] && echo "PASS test_room_signal_live" || echo "FAIL test_room_signal_live ($FAILED)"
[ "$FAILED" = 0 ]
