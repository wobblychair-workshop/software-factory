#!/usr/bin/env bash
# The sandbox (ADR-0012): factory/bin/sandbox.sh, factory/bin/lib/sandbox.sh, the refusals of run.sh and join.sh,
# and the ceiling in lib/probe.sh.
#
# Offline, in a made-up home: stand-ins for systemctl, df and findmnt, and a `sudo` that must never be called.
# The cases live-* start real rooms on a slice of their own, 200 MB, set at run time and taken back at the end, on a
# plain folder. They need this user's systemd and bubblewrap; without them they say SKIP in one line. They use the real
# pasta where it is installed. The cases *-fake-pasta always use tests/fakes/sandbox/pasta, and so do the others where
# there is no real one. A mounted image and Claude Code are in none of these cases.
set -euo pipefail
# shellcheck source=tests/fakes/lib.sh
. "$(dirname "$0")/fakes/lib.sh"
SB="$BIN/sandbox.sh"
GIB=1073741824
has_line() { grep -qxF -- "$1" <<<"$2" || { printf '      no line [%s] in:\n%s\n' "$1" "$2"; return 1; }; }
says() { grep -qF -- "$1" <<<"$2" || { printf '      [%s] is not in:\n%s\n' "$1" "$2"; return 1; }; }
silent() { ! grep -qF -- "$1" <<<"$2" || { printf '      [%s] is in:\n%s\n' "$1" "$2"; return 1; }; }
gone() { [ ! -e "$1" ] && [ ! -L "$1" ] || { printf '      %s is there\n' "$1"; return 1; }; }

# ---- the offline world -------------------------------------------------------------------------
world() {
  WORLD="$(mktemp -d "${TMPDIR:-/tmp}/sandbox.XXXXXX")"
  WORLD="$(cd "$WORLD" && pwd -P)"
  # shellcheck disable=SC2064  # expand now: WORLD is per case
  trap "rm -rf '$WORLD'" EXIT
  unset AGENT_SANDBOX_STANDIN AGENT_SANDBOX_PLAIN CLAUDE_CONFIG_DIR FACTORY_PROBE_ROOT FACTORY_SANDBOX_STANDIN FACTORY_HOME FACTORY_MANIFEST
  export WORLD HOME="$WORLD/home"
  BOX="$HOME/agent-sandbox" SHARE="$HOME/.local/share/agent-sandbox" UNITS="$HOME/.config/systemd/user"
  mkdir -p "$HOME" "$WORLD/bin" "$WORLD/loaded"
  : >"$WORLD/calls"
  echo "300 40" >"$WORLD/df"    # GB free, percent used
  # systemctl: knows a slice only after daemon-reload has read its file, as the real one does.
  command cat >"$WORLD/bin/systemctl" <<'F'
#!/usr/bin/env bash
echo "systemctl $*" >>"$WORLD/calls"
case "$*" in
  "--user daemon-reload") rm -f "$WORLD"/loaded/*; for f in "$HOME"/.config/systemd/user/*.slice; do [ ! -f "$f" ] || cp "$f" "$WORLD/loaded/"; done ;;
  "--user show "*" --value")
    [ ! -e "$WORLD/no-systemd" ] || exit 1
    v="$(sed -n "s/^$5=//p" "$WORLD/loaded/$3" 2>/dev/null)"
    case "$v" in *G) echo $(( ${v%G} * 1073741824 )) ;; "") echo infinity ;; *) echo "$v" ;; esac ;;
  *) exit 1 ;;
esac
F
  command cat >"$WORLD/bin/df" <<'F'
#!/usr/bin/env bash
read -r free full <"$WORLD/df"
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/fake 1000000000 1 $(( free * 1048576 )) $full% /"
F
  # findmnt: $WORLD/mounts holds "<path> <source> <type> <options>"; -T looks for the nearest path above.
  command cat >"$WORLD/bin/findmnt" <<'F'
#!/usr/bin/env bash
p="$3" how="$2" cols="${5:-}"
[ "$how" = -M ] || [ -e "$p" ] || exit 1
while :; do
  while read -r at rest; do
    if [ "$at" = "$p" ]; then if [[ "$cols" == TARGET* ]]; then echo "$at $rest"; else echo "$rest"; fi; exit 0; fi
  done <"$WORLD/mounts"
  [ "$how" = -T ] && [ "$p" != / ] || exit 1
  p="$(dirname "$p")"
done
F
  printf '#!/usr/bin/env bash\necho "%s was called" >>"$WORLD/never"; exit 1\n' root >"$WORLD/bin/sudo"
  for c in apt-get dnf pacman mount systemd-run; do cp "$WORLD/bin/sudo" "$WORLD/bin/$c"; done
  printf '#!/usr/bin/env bash\nexit 0\n' >"$WORLD/bin/bwrap"
  chmod +x "$WORLD"/bin/*
  : >"$WORLD/mounts"
  export PATH="$WORLD/bin:$PATH"
}
mount_box() { printf '%s /dev/loop7 ext4 rw,%s\n' "$BOX" "${1:-nosuid,nodev,noatime,discard}" >"$WORLD/mounts"; }
sb() { RC=0; OUT="$("$SB" "$@" 2>"$WORLD/err" </dev/null)" || RC=$?; ERR="$(command cat "$WORLD/err")"; }
listing() { (cd "$HOME" && find . -printf '%p %y %m %s %l %T@\n' | sort); }
ready_box() {  # a sandbox as it is when root's lines were typed: made by setup --apply, then "mounted"
  ln -sf /usr/bin/true "$WORLD/bin/pasta"
  "$SB" setup --apply >/dev/null 2>&1 </dev/null
  chmod 0700 "$BOX"; mkdir "$BOX/agent" "$BOX/node"
  mount_box
}

# ---- setup, status, attach, remove ---------------------------------------------------------------
case_setup_only_looks() {
  world
  mkdir -p "$HOME/.local/bin" "$HOME/tools"
  printf '#!/bin/sh\n' >"$HOME/tools/claude"; chmod +x "$HOME/tools/claude"
  ln -s "$HOME/tools/claude" "$HOME/.local/bin/claude"
  PATH="$HOME/.local/bin:$PATH"
  local before unit; before="$(listing)"
  unit="$(systemd-escape --path --suffix=mount "$BOX" 2>/dev/null)" || { echo "    SKIP no systemd-escape on this computer"; return 0; }
  sb setup
  check "setup without --apply ends with 0" eq "$RC" 0
  check "  a listing of the home is alike" eq "$(listing)" "$before"
  check "  it says so" says "nothing was changed" "$OUT"
  check "  it names the slice's file" has_line '  would write ~/.config/systemd/user/agent-sandbox.slice' "$OUT"
  check "  and the image with its size" says 'would make ~/.local/share/agent-sandbox/disk.img, at most 100 GB' "$OUT"
  check "  and a program outside /usr" has_line '    ~/.local/bin/claude' "$OUT"
  check "  it prints root's lines: the unit" has_line "  sudo install -m 0644 '$SHARE/$unit' /etc/systemd/system/" "$OUT"
  check "    the reload" has_line '  sudo systemctl daemon-reload' "$OUT"
  check "    the start" has_line "  sudo systemctl enable --now '$unit'" "$OUT"
  if ! command -v pasta >/dev/null; then check "    the package" says ' passt' "$OUT"; fi
  check "  nothing that needs root was called" gone "$WORLD/never"
  check "  nothing was loaded" eq "$(grep -c daemon-reload "$WORLD/calls" || true)" 0
}
case_setup_apply() {
  world
  local unit; unit="$(systemd-escape --path --suffix=mount "$BOX" 2>/dev/null)" || { echo "    SKIP no systemd-escape on this computer"; return 0; }
  sb setup --apply
  check "setup --apply ends with 0" eq "$RC" 0
  check "  nothing that needs root was called" gone "$WORLD/never"
  check "  the slice: memory" has_line 'MemoryMax=8G' "$(command cat "$UNITS/agent-sandbox.slice")"
  check "    no swap" has_line 'MemorySwapMax=0' "$(command cat "$UNITS/agent-sandbox.slice")"
  check "    the weight" has_line 'CPUWeight=50' "$(command cat "$UNITS/agent-sandbox.slice")"
  check "    the tasks" has_line 'TasksMax=4096' "$(command cat "$UNITS/agent-sandbox.slice")"
  check "  the weight of its parent, or it counts beside nothing" has_line 'CPUWeight=50' "$(command cat "$UNITS/agent.slice")"
  check "  the slice was loaded" eq "$(systemctl --user show agent-sandbox.slice -p MemoryMax --value)" $((8 * GIB))
  check "  the image: at most 100 GB" eq "$(stat -c %s "$SHARE/disk.img")" $((100 * GIB))
  check "    and takes less than 20 MB of the disk" test "$(du -m "$SHARE/disk.img" | cut -f1)" -lt 20
  check "    only this user reads it" eq "$(stat -c %a "$SHARE/disk.img")" 600
  local ls; ls="$(PATH="$PATH:/usr/sbin:/sbin" debugfs -R 'ls -p /' "$SHARE/disk.img" 2>/dev/null)"
  check "    it holds agent/ for this user alone" says "/040700/$(id -u)/$(id -g)/agent/" "$ls"
  check "    and node/" says "/040700/$(id -u)/$(id -g)/node/" "$ls"
  check "  the place of the mount cannot be written" eq "$(stat -c %a "$BOX")" 500
  check "  the unit for root: the options" has_line 'Options=loop,nosuid,nodev,discard,noatime' "$(command cat "$SHARE/$unit")"
  check "    what" has_line "What=$SHARE/disk.img" "$(command cat "$SHARE/$unit")"
  check "    where" has_line "Where=$BOX" "$(command cat "$SHARE/$unit")"
  if command -v systemd-analyze >/dev/null; then
    # Without a runtime folder it cannot start; then it has no word about the files, and only words about them count.
    check "    systemd takes all three files" eq "$({ XDG_RUNTIME_DIR="$WORLD" systemd-analyze --user verify "$UNITS/agent-sandbox.slice" "$UNITS/agent.slice"
      systemd-analyze verify "$SHARE/$unit"; } 2>&1 | grep -F -e agent-sandbox -e agent.slice -e "$unit" || true)" ""
  fi
  local before; before="$(listing)"
  sb setup --apply
  check "a second time changes nothing" eq "$RC $(listing)" "0 $before"
  check "  and still prints root's lines, because the disk is not mounted" says 'sudo systemctl enable --now' "$OUT"
}
case_setup_overwrites_no_file_of_the_person() {
  world
  command -v systemd-escape >/dev/null || { echo "    SKIP no systemd-escape on this computer"; return 0; }
  mkdir -p "$UNITS"; echo mine >"$UNITS/agent.slice"
  local before; before="$(listing)"
  sb setup --apply; check "an agent.slice of the person: refused, and nothing changes" eq "$RC $(listing)" "2 $before"
}
case_setup_smaller_never_larger() {
  world
  command -v systemd-escape >/dev/null || { echo "    SKIP no systemd-escape on this computer"; return 0; }
  sb setup --apply --disk-gb 101; check "101 GB of disk: refused" eq "$RC" 2
  sb setup --apply --memory-gb 9; check "9 GB of memory: refused" eq "$RC" 2
  check "  nothing was written" eq "$(find "$HOME" | wc -l)" 1
  sb setup --apply --disk-gb 0; check "0 GB: bad usage" eq "$RC" 1
  echo "24 97" >"$WORLD/df"
  sb setup --apply; check "24 GB free, 20 stay free: refused" eq "$RC" 2
  check "  nothing was written" eq "$(find "$HOME" | wc -l)" 1
  echo "50 90" >"$WORLD/df"
  sb setup; check "50 GB free: the image is at most 30" says 'at most 30 GB' "$OUT"
  sb setup --apply --disk-gb 6 --memory-gb 3
  check "6 and 3 GB are taken" eq "$RC $(stat -c %s "$SHARE/disk.img") $(systemctl --user show agent-sandbox.slice -p MemoryMax --value)" "0 $((6 * GIB)) $((3 * GIB))"
  check "  it says that a node wants 8" says 'a node needs 8 GB' "$ERR"
  sb setup --apply; check "  a later setup keeps the 3" has_line 'MemoryMax=3G' "$(command cat "$UNITS/agent-sandbox.slice")"
  sb setup --apply --disk-gb 7; check "  the image keeps its size and it says so" eq "$(stat -c %s "$SHARE/disk.img") $(grep -c 'keeps its 6 GB' <<<"$ERR")" "$((6 * GIB)) 1"
}
case_status() {
  world
  command -v systemd-escape >/dev/null || { echo "    SKIP no systemd-escape on this computer"; return 0; }
  sb status
  check "nothing set up: exit 2" eq "$RC" 2
  check "  no ceiling" has_line 'missing: agent-sandbox.slice has no memory ceiling' "$OUT"
  check "  no mount" has_line 'missing: ~/agent-sandbox is not the mounted disk image' "$OUT"
  ready_box
  sb status; check "set up and mounted: ready" eq "$RC $OUT" "0 ready"
  mount_box nodev,discard; sb status; check "mounted without nosuid: not ready" eq "$RC" 2
  mount_box nosuid,discard; sb status; check "  without nodev" eq "$RC" 2
  mount_box nosuid,nodev; sb status; check "  without discard" eq "$RC" 2
  mount_box
  sed -i 's/=8G/=9G/' "$WORLD/loaded/agent-sandbox.slice"; sb status
  check "a slice of 9 GB: not ready" eq "$RC $(head -1 <<<"$OUT")" "2 missing: agent-sandbox.slice may take more than 8 GB of memory"
  sed -i 's/=9G/=8G/; s/SwapMax=0/SwapMax=infinity/' "$WORLD/loaded/agent-sandbox.slice"; sb status
  check "with swap: not ready" eq "$RC $(head -1 <<<"$OUT")" "2 missing: agent-sandbox.slice may use swap"
  sed -i 's/SwapMax=infinity/SwapMax=0/' "$WORLD/loaded/agent-sandbox.slice"
  echo "100 80" >"$WORLD/df"; sb status; check "80 percent full: no warning" eq "$OUT" ready
  echo "100 81" >"$WORLD/df"; sb status
  check "81 percent: a warning, and still ready" eq "$RC $OUT" "0 warning: the computer's disk is 81 percent full, and the sandbox may still grow
ready"
  sb status --json; check "the same as JSON" eq "$(jq -c '[.ready, .missing, .outside, (.warnings | length)]' <<<"$OUT")" '[true,[],[],1]'
}
case_status_names_outside_connections() {
  world
  command -v systemd-escape >/dev/null || { echo "    SKIP no systemd-escape on this computer"; return 0; }
  ready_box
  local link='https://tank.example/mcp/made-up-link' t='{"mcpServers": {"tank": {"type": "http", "url": "https://tank.example/mcp/made-up-link"}}}'
  mkdir -p "$HOME/.claude-two" "$HOME/project" "$HOME/other" "$WORLD/config" "$BOX/agent/p"
  echo '{"mcpServers": {"library": {"url": "https://tank.example/"}}}' >"$HOME/.claude.json"
  sb status; check "a connection with another name is not named" eq "$OUT" ready
  echo "$t" >"$HOME/.claude.json"
  jq -n --argjson t "$t" --arg p "$HOME/other" '{projects: {($p): $t}}' >"$HOME/.claude-two/.claude.json"
  echo "$t" >"$WORLD/config/.claude.json"
  echo "$t" >"$HOME/project/.mcp.json"; echo "$t" >"$BOX/agent/p/.mcp.json"; echo "$t" >"$BOX/agent/.claude.json"
  jq --arg p "$HOME/project" --arg q "$BOX/agent/p" '.projects = {($p): {}, ($q): {}}' "$HOME/.claude.json" >"$WORLD/x"; mv "$WORLD/x" "$HOME/.claude.json"
  CLAUDE_CONFIG_DIR="$WORLD/config" sb status --json
  check "the four places outside are named, the two inside are not" eq "$(jq -r '.outside[]' <<<"$OUT")" \
    "$(printf '%s\n' "$WORLD/config/.claude.json" "$HOME/.claude-two/.claude.json" "$HOME/.claude.json" "$HOME/project/.mcp.json" | sort)"
  sb status
  check "  in words: the file" says 'outside: ~/.claude.json holds a connection called tank' "$OUT"
  check "  never the link" silent "$link" "$OUT$ERR"
  check "  ready all the same" eq "$RC" 0
  echo '{' >"$HOME/.claude.json"; sb status; check "a file that is no JSON is named" says 'cannot read ~/.claude.json' "$ERR"
}
case_attach() {
  world
  command -v systemd-escape >/dev/null || { echo "    SKIP no systemd-escape on this computer"; return 0; }
  ready_box
  rm "$WORLD/bin/bwrap"   # the real one: attach writes in a room
  bwrap --unshare-all --ro-bind / / true 2>/dev/null || { echo "    SKIP bubblewrap cannot start a room here"; return 0; }
  local link='https://tank.example/mcp/made-up-$HOME-link' f="$BOX/agent/.claude.json" before
  attach() { RC=0; OUT="$(printf '%s\n' "$1" | "$SB" attach 2>&1)" || RC=$?; }
  before="$(cd "$HOME" && find . -type f | sort)"
  attach "$link"
  check "attach ends with 0" eq "$RC" 0
  check "  the connection, with the mark" eq "$(jq -c .mcpServers.tank "$f")" \
    "$(jq -nc --arg u "$link" '{type: "http", url: $u, headers: {"x-tank-sandbox": "1"}}')"
  check "  only this user reads the file" eq "$(stat -c %a "$f")" 600
  check "  one file more in the whole home" eq "$(cd "$HOME" && find . -type f | sort)" "$(printf '%s\n./agent-sandbox/agent/.claude.json\n' "$before" | sort)"
  check "  the link is printed nowhere" silent made-up "$OUT"
  echo '{"theme": "dark", "mcpServers": {"tank": {"url": "old"}, "library": {"url": "x"}}}' >"$f"
  attach "$link"
  check "what else the file holds stays" eq "$(jq -c '[.theme, .mcpServers.library.url, (.mcpServers.tank.url == "old")]' "$f")" '["dark","x",false]'
  attach 'http://tank.example/made-up'; check "http: refused, and not shown" eq "$RC $(grep -c made-up <<<"$OUT")" "2 0"
  attach ''; check "an empty line: refused" eq "$RC" 2
  sb attach; check "no line: exit 1" eq "$RC" 1
  sb attach "$link"; check "as an argument: exit 1, and not shown" eq "$RC $(grep -c made-up <<<"$ERR$OUT")" "1 0"
  echo '{ broken' >"$f"; attach "$link"; check "a file that is no JSON: exit 1, and it stays" eq "$RC $(command cat "$f")" "1 { broken"
  check "  without the link in the message" silent made-up "$OUT"
  echo safe >"$HOME/mine"; rm "$f"; ln -s "$HOME/mine" "$f"; attach "$link"
  check "a link that the agent put there: exit 1, and its target stays" eq "$RC $(command cat "$HOME/mine")" "1 safe"
  : >"$WORLD/mounts"; attach "$link"; check "not mounted: refused" eq "$RC" 2
}
case_remove() {
  world
  command -v systemd-escape >/dev/null || { echo "    SKIP no systemd-escape on this computer"; return 0; }
  ready_box
  local before; before="$(listing)"
  sb remove
  check "mounted: exit 2, root's lines, nothing deleted" eq "$RC $(grep -c '^  sudo ' <<<"$OUT") $(listing)" "2 3 $before"
  : >"$WORLD/mounts"; rmdir "$BOX/agent" "$BOX/node"
  sb remove; check "no answer: refused, nothing deleted" eq "$RC $(test -f "$SHARE/disk.img" && echo there)" "2 there"
  echo keep >"$UNITS/mine.service"
  RC=0; echo remove | "$SB" remove >/dev/null 2>&1 || RC=$?
  check "the answer: what setup made is gone, and nothing else" eq "$RC $(cd "$HOME" && find . -type f)" "0 ./.config/systemd/user/mine.service"
  check "  the folder too" gone "$BOX"
  check "  systemd was told" eq "$(systemctl --user show agent-sandbox.slice -p MemoryMax --value)" infinity
  check "  nothing that needs root was called" gone "$WORLD/never"
}
case_start_refuses() {  # before a unit is made: the stand-in for systemd-run would leave $WORLD/never
  world
  command -v systemd-escape >/dev/null || { echo "    SKIP no systemd-escape on this computer"; return 0; }
  sb enter -- true; check "enter with nothing set up: exit 2" eq "$RC" 2
  sb node -- true; check "node" eq "$RC" 2
  ready_box
  : >"$WORLD/mounts"; sb enter -- true; check "not mounted: enter refuses" eq "$RC" 2
  sb node -- true; check "  and node" eq "$RC" 2
  mount_box
  sed -i 's/=8G/=infinity/' "$WORLD/loaded/agent-sandbox.slice"
  sb enter -- true; check "no ceiling: enter refuses" eq "$RC" 2
  sb node -- true; check "  and node" eq "$RC" 2
  check "  no unit was made" gone "$WORLD/never"
  sed -i 's/=infinity/=8G/' "$WORLD/loaded/agent-sandbox.slice"
  sb enter -- true; check "all there: systemd-run is called" test -e "$WORLD/never"
  rm "$WORLD/never"
  sb node; check "node wants a command" eq "$RC" 1
  sb enter --show /etc -- true; check "--show belongs to node" eq "$RC" 1
  sb node --show etc -- true; check "--show wants a whole path" eq "$RC" 1
  mkdir -p "$BOX/node/clone"; cp -R "$BIN" "$BOX/node/clone/"
  SB="$BOX/node/clone/bin/sandbox.sh" sb node -- true
  check "a copy that lies inside the sandbox: refused" eq "$RC $(test -e "$WORLD/never" && echo called)" "2 "
  SB="$BIN/sandbox.sh"
  AGENT_SANDBOX_STANDIN=agent-sandbox.slice sb enter -- true; check "a stand-in with the real name: refused" eq "$RC" 1
  local real; real="$(getent passwd "$(id -u)" | cut -d: -f6)" || real=""
  if [ -d "$real" ]; then HOME="$real" AGENT_SANDBOX_STANDIN=x.slice sb status; check "a stand-in in the real home: refused" eq "$RC $OUT" "2 "; fi
}

# ---- the gate of run.sh and join.sh ----------------------------------------------------------------
clone() { git init -q "$WORLD/clone"; git -C "$WORLD/clone" remote add origin "$1"; mkdir -p "$WORLD/folder.git"; }
gate() {  # the gate alone, with <extra remotes>
  RC=0
  # shellcheck disable=SC2034  # lib/common.sh reads PROG
  OUT="$( (cd "$WORLD/clone"; PROG=t; . "$BIN/lib/common.sh"; . "$BIN/lib/sandbox.sh"; sandbox_gate "$PWD" "$HOME" "$HOME/.factory" "$@"; echo open) 2>&1)" || RC=$?
}
in_slice() {  # a computer where this process is in the slice, with the ceiling $1
  export FACTORY_PROBE_ROOT="$WORLD/root"
  local g=/user.slice/app/agent.slice/agent-sandbox.slice
  mkdir -p "$WORLD/root/proc/self" "$WORLD/root/sys/fs/cgroup$g"
  echo "0::$g/unit.service" >"$WORLD/root/proc/self/cgroup"
  echo "$1" >"$WORLD/root/sys/fs/cgroup$g/memory.max"
}
case_gate() {
  world
  clone "$WORLD/folder.git"
  export FACTORY_PROBE_ROOT="$WORLD/root"; mkdir -p "$WORLD/root/proc/self"; echo '0::/user.slice/app.slice/x.service' >"$WORLD/root/proc/self/cgroup"
  gate; check "outside the slice: exit 2" eq "$RC" 2
  check "  one line, that names sandbox.sh setup" eq "$(wc -l <<<"$OUT") $(grep -c 'sandbox\.sh setup' <<<"$OUT")" "1 1"
  echo '0::/user.slice/my-agent-sandbox.slice/x.service' >"$WORLD/root/proc/self/cgroup"
  gate; check "a slice whose name only ends so: refused as another slice" eq "$RC $(grep -c 'not in agent-sandbox.slice' <<<"$OUT")" "2 1"
  in_slice $((8 * GIB)); gate; check "in the slice, the home not on the image: refused" eq "$RC $(grep -c 'the home does not lie' <<<"$OUT")" "2 1"
  printf '%s /dev/loop7[/node] ext4 rw,nosuid,nodev\n' "$HOME" >"$WORLD/mounts"
  gate; check "in the slice and on the image: open, also before ~/.factory is there" eq "$RC $OUT" "0 open"
  printf '%s /dev/sda1 ext4 rw,nosuid\n' "$HOME" >"$WORLD/mounts"; gate; check "on a disk that is no image: refused" eq "$RC" 2
  printf '%s /dev/loop7 ext4 rw\n' "$HOME" >"$WORLD/mounts"; gate; check "without nosuid: refused" eq "$RC" 2
  mkdir "$HOME/.factory"; printf '%s /dev/loop7 ext4 rw,nosuid\n%s /dev/sda1 ext4 rw,nosuid\n' "$HOME" "$HOME/.factory" >"$WORLD/mounts"
  gate; check "FACTORY_HOME beside the image: refused" eq "$RC $(grep -c 'FACTORY_HOME does not' <<<"$OUT")" "2 1"
  printf '%s /dev/loop7 ext4 rw,nosuid\n' "$HOME" >"$WORLD/mounts"
  in_slice max; gate; check "a slice with no ceiling: refused" eq "$RC $(grep -c 'no memory ceiling' <<<"$OUT")" "2 1"
}
case_standin() {
  world
  export FACTORY_PROBE_ROOT="$WORLD/none"
  clone "$WORLD/folder.git"
  gate; check "a folder as origin, without the switch: refused" eq "$RC" 2
  export FACTORY_SANDBOX_STANDIN=1
  gate; check "with the switch: open" eq "$RC $OUT" "0 open"
  git -C "$WORLD/clone" remote add other https://github.com/test/repo.git
  gate other; check "a second remote at github.com: refused" eq "$RC" 2
  git -C "$WORLD/clone" remote set-url --push origin https://github.com/test/repo.git
  gate; check "a push address at github.com: refused" eq "$RC" 2
  git -C "$WORLD/clone" remote set-url --push origin "$WORLD/folder.git"
  git -C "$WORLD/clone" remote set-url --add --push origin git@github.com:test/repo.git
  gate; check "  as the second of two" eq "$RC" 2
  git -C "$WORLD/clone" remote remove origin; gate; check "no origin: refused" eq "$RC" 2
  git -C "$WORLD/clone" remote add origin "$WORLD/nothing.git"; gate; check "a folder that is not there: refused" eq "$RC" 2
}
case_run_and_join_refuse() {  # the switch is set, and the origin is at github.com
  fakegh_setup
  export HOME="$WORLD/home" FACTORY_PROBE_ROOT="$WORLD/none"; mkdir "$HOME"
  clone https://github.com/test/repo.git
  local before after rc a
  before="$(cd "$WORLD" && find . | sort)"
  for a in "run.sh --slot 1 --apply --once" "run.sh --slot 1" "join.sh --handle someone --apply --no-suite"; do
    rc=0; after="$(cd "$WORLD/clone" && bash -c '"$0/$@"' "$BIN" $a 2>&1 </dev/null)" || rc=$?
    check "$a: exit 2, one line that names sandbox.sh setup" eq "$rc $(wc -l <<<"$after") $(grep -c 'sandbox\.sh setup' <<<"$after")" "2 1 1"
  done
  check "  nothing was written" eq "$(cd "$WORLD" && find . | sort)" "$before"
  check "  GitHub was asked nothing" eq "$(command cat "$FAKE_GH_LOG")" ""
}
case_probe_follows_the_ceiling() {
  world
  mkdir -p "$WORLD/root/proc"
  printf 'MemTotal: %s kB\nMemAvailable: %s kB\n' $((64 * 1048576)) $((40 * 1048576)) >"$WORLD/root/proc/meminfo"
  export FACTORY_PROBE_ROOT="$WORLD/root"
  p() { "$BIN/lib/probe.sh" --json --clone "$REPO_ROOT" 2>/dev/null | jq -c '[.ram_gb, .ram_free_kb / 1048576]'; }
  check "outside a sandbox: the computer's memory" eq "$(p)" '[64,40]'
  in_slice $((8 * GIB)); check "inside: 8 GB, total and free" eq "$(p)" '[8,8]'
  printf 'MemTotal: %s kB\nMemAvailable: %s kB\n' $((6 * 1048576)) $((5 * 1048576)) >"$WORLD/root/proc/meminfo"
  check "a computer that is smaller than the ceiling: its own" eq "$(p)" '[6,5]'
}

# ---- live: real rooms on a stand-in ------------------------------------------------------------------
live_world() {  # live_world [fake]: 1 and one line when this computer cannot
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  SL="sbxt$$x$RANDOM.slice"
  local c got
  for c in systemd-run systemctl bwrap unshare flock ip python3 findmnt; do
    command -v "$c" >/dev/null || { echo "    SKIP no $c on this computer"; return 1; }
  done
  systemctl --user set-property --runtime "$SL" MemoryMax=200M MemorySwapMax=0 2>/dev/null || { echo "    SKIP no systemd of this user"; return 1; }
  WORLD="$(mktemp -d "${TMPDIR:-/tmp}/sandbox.XXXXXX")"; WORLD="$(cd "$WORLD" && pwd -P)"
  # shellcheck disable=SC2064  # expand now
  trap "systemctl --user stop '$SL' 2>/dev/null || :; systemctl --user revert '$SL' 2>/dev/null || :; rm -rf '$WORLD'" EXIT
  # From a file: systemd fills in each $ of a command that it starts.
  command cat >"$WORLD/can" <<'F'
set -euo pipefail
bwrap --unshare-user --ro-bind / / true
unshare -Urn ip link add near0 type veth peer name far0
[[ "$(ip route show default)" == *" via "* ]]
g="$(sed -n 's/^0:://p' /proc/self/cgroup)"
cat "/sys/fs/cgroup${g%/*}/memory.max"
F
  got="$(systemd-run --user --quiet --wait --collect --pipe --slice="$SL" -- /usr/bin/env bash "$WORLD/can" 2>/dev/null </dev/null)" || got=""
  [ "$got" = 209715200 ] || { echo "    SKIP this user's systemd cannot hold a slice of 200 MB with a room in it here"; return 1; }
  unset CLAUDE_CONFIG_DIR FACTORY_PROBE_ROOT
  export HOME="$WORLD/home" AGENT_SANDBOX_STANDIN="$SL" AGENT_SANDBOX_PLAIN=1
  BOX="$HOME/agent-sandbox" SHARE="$HOME/.local/share/agent-sandbox"
  mkdir -p "$BOX/agent" "$BOX/node" "$SHARE" "$HOME/.ssh"
  echo canary >"$HOME/canary"; echo canary >"$HOME/.ssh/key"
  PASTA=real
  if [ "${1:-}" = fake ] || ! command -v pasta >/dev/null; then PASTA=fake; export PATH="$FAKES_DIR/sandbox:$PATH"; fi
}
# A made-up home under /tmp lies below the room's own /tmp, so what a room writes beside its folder lands there, on
# the image. Then only the look from outside counts; with TMPDIR elsewhere the write itself must fail, as in a real home.
nothing_written() {  # nothing_written <path that the room tried>...
  local p out="$OUT"
  for p in "$@"; do gone "$p" || return 1; done
  case "$WORLD" in /tmp/*) out="$(grep -vF "WRITTEN $WORLD" <<<"$OUT" || true)" ;; esac
  silent WRITTEN "$out"
}
inside() { sb "$1" -- bash -c "$2" inside "${@:3}"; }   # inside <enter|node> <script> [args]
case_live_walls() {
  live_world || return 0
  local pid
  sleep 300 & pid=$!
  # shellcheck disable=SC2016  # the room's shell reads these
  LEAK=canary inside enter '
    echo "home $HOME"; echo "pwd $PWD"; echo "leak ${LEAK:-none}"; echo "names $(env | cut -d= -f1 | LC_ALL=C sort | tr "\n" " ")"; echo "arg $1"
    for p in "$2/canary" "$2/.ssh" "$2/agent-sandbox/node" "$2/agent-sandbox/.tmp" "$2/.local" /run/user /run/docker.sock /mnt /init /root /home/nobody /sys/fs/cgroup/cgroup.procs; do [ ! -e "$p" ] || echo "THERE $p"; done
    for p in /x /usr/x /etc/x /dev/x "$2/x" "$2/agent-sandbox/x"; do if (: >"$p") 2>/dev/null; then echo "WRITTEN $p"; fi; done
    for p in /tmp/x /var/tmp/x /dev/shm/x "$HOME/x" /dev/null; do (: >"$p") || echo "NOT WRITTEN $p"; done
    kill -0 "$3" 2>/dev/null && echo "SIGNAL"
    awk "\$5 == \"/tmp\" || \$5 == \"/var/tmp\" { print \$5, \$4 }" /proc/self/mountinfo
    echo "id $(id -u)"; grep -c . /etc/passwd; exit 7' 'a $HOME ${X} $$ %h b' "$HOME" "$pid"
  kill "$pid"
  check "the command's exit code comes through" eq "$RC" 7
  check "the home is the agent's folder" has_line "home $BOX/agent" "$OUT"
  check "  and the place where it starts" has_line "pwd $BOX/agent" "$OUT"
  check "a variable of the caller does not come along" has_line 'leak none' "$OUT"
  check "  nor one of systemd's own" has_line 'names DISABLE_AUTOUPDATER HOME LANG LOGNAME PATH PWD SHELL SHLVL TERM USER _ ' "$OUT"
  check 'an argument with $ and % comes through as it is' has_line 'arg a $HOME ${X} $$ %h b' "$OUT"
  check "nothing of the home, of node/, of /run and /mnt is there" silent THERE "$OUT"
  check "nothing outside the folder can be written" nothing_written "$HOME/x" "$BOX/x"
  check "a process outside gets no signal" silent SIGNAL "$OUT"
  check "/tmp lies on the image" grep -qE "^/tmp .*/agent-sandbox/\.tmp/agent\.[A-Za-z0-9]+/tmp$" <<<"$OUT"
  check "  and /var/tmp" grep -qE "^/var/tmp .*/agent-sandbox/\.tmp/agent\.[A-Za-z0-9]+/var-tmp$" <<<"$OUT"
  check "the user's own number" has_line "id $(id -u)" "$OUT"
  check "a passwd of two lines, not the computer's" has_line 2 "$OUT"
  check "what was written in the folder stays" test -e "$BOX/agent/x"
  check "the unit's own files are gone" eq "$(ls "$BOX/.tmp")" lock
  mkdir -p "$BOX/.tmp/agent.old/tmp"; : >"$BOX/.tmp/agent.old.held"
  inside enter 'command cat'; check "a folder that an ended unit left is swept" eq "$RC $(ls "$BOX/.tmp")" "0 lock"
  RC=0; OUT="$(echo word | "$SB" enter -- cat 2>&1)" || RC=$?; check "standard input goes in" eq "$RC $OUT" "0 word"
}
rights() {  # what the kernel says of a process in each kind of room, and of one that was started by another
  local kind
  live_world "$@" || return 0
  for kind in enter node; do
    # shellcheck disable=SC2016
    inside "$kind" 'grep -E "^(NoNewPrivs|Cap(Inh|Prm|Eff|Amb)):" /proc/self/status | tr -d "\t"; bash -c "grep NoNewPrivs /proc/self/status" | tr -d "\t"'
    check "$kind starts with the $PASTA pasta, and says nothing of its own" eq "$RC $ERR" "0 "
    check "  no right is in force, and none can be won" eq "$OUT" "$(printf '%s:0000000000000000\n' CapInh CapPrm CapEff CapAmb; printf 'NoNewPrivs:1\nNoNewPrivs:1')"
  done
}
case_live_rights() { rights; }
case_live_rights_fake_pasta() { rights fake; }
case_live_node() {
  live_world || return 0
  ln -s "$BOX/node" "$HOME/.old-name"
  mkdir -p "$HOME/bin" "$HOME/opt/lib/node_modules/pack/bin" "$HOME/opt/lib/node_modules/beside" "$HOME/show"
  printf '#!/usr/bin/bash\necho the-tool\n' >"$HOME/opt/lib/node_modules/pack/bin/tool.sh"; chmod +x "$HOME/opt/lib/node_modules/pack/bin/tool.sh"
  ln -s ../opt/lib/node_modules/pack/bin/tool.sh "$HOME/bin/tool"
  printf '#!/usr/bin/bash\necho single\n' >"$HOME/opt/single"; chmod +x "$HOME/opt/single"
  printf '%s\n' "$HOME/bin/tool" "$HOME/opt/single" >"$SHARE/programs"
  python3 -c 'import socket, sys; s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); c, _ = s.accept(); c.sendall(b"from-the-socket")' "$HOME/show/sock" &
  local pid=$!
  while [ ! -S "$HOME/show/sock" ]; do sleep 0.1; done
  echo shown >"$HOME/show/file"; echo beside >"$HOME/show/beside"
  # shellcheck disable=SC2016
  sb node --socket "$HOME/show/sock" --show "$HOME/show/file" -- bash -c '
    echo "home $HOME"; tool; single; command cat "$1/show/file"
    [ "$(readlink -f "$1/.old-name")" = "$HOME" ] && echo "old name"
    for p in "$1/agent-sandbox/agent" "$1/show/beside" "$1/opt/lib/node_modules/beside" "$1/canary"; do [ ! -e "$p" ] || echo "THERE $p"; done
    for p in "$1/show/file" "$1/opt/single" "$1/bin/x"; do if (: >>"$p") 2>/dev/null; then echo "WRITTEN $p"; fi; done
    python3 -c "import socket, sys; s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); print(s.recv(99).decode())" "$1/show/sock"' _ "$HOME"
  wait "$pid"
  check "the node's command ends with 0" eq "$RC" 0
  check "  its home is the node's folder" has_line "home $BOX/node" "$OUT"
  check "  a program of an npm package runs by its name" has_line the-tool "$OUT"
  check "  and a single file" has_line single "$OUT"
  check "  --show" has_line shown "$OUT"
  check "  --socket" has_line from-the-socket "$OUT"
  check "  an older name of the folder leads to it" has_line "old name" "$OUT"
  check "  the agent's folder, and what lies beside what is shown, are not there" silent THERE "$OUT"
  check "  what is shown cannot be written" nothing_written "$HOME/bin/x"
  check "    and is as it was" eq "$(command cat "$HOME/show/file")" shown
  local p
  for p in "$HOME" "$WORLD" "$BOX/agent" "$SHARE" "$HOME/.local"; do
    sb node --show "$p" -- true; check "--show ${p#"$WORLD"}: refused" eq "$RC" 2
  done
}
case_live_ceiling() {
  live_world || return 0
  local pid
  sleep 300 & pid=$!
  # shellcheck disable=SC2016
  inside enter 'g="$(sed -n "s/^0:://p" /proc/self/cgroup)"; m="/sys/fs/cgroup${g%/*}/memory.max"; command cat "$m"
    (echo max >"$m") 2>/dev/null && echo LIFTED
    python3 -c "x = bytearray(400 << 20); print(\"TOOK IT\")"; echo "ended $?"; echo "the shell lives"'
  check "the ceiling can be read inside" has_line 209715200 "$OUT"
  check "  and not lifted" silent LIFTED "$OUT"
  check "a process of 400 MB is ended" has_line 'ended 137' "$OUT"
  check "  the shell beside it goes on, and the unit ends with 0" eq "$RC $(tail -1 <<<"$OUT")" "0 the shell lives"
  check "  a process outside lives" kill -0 "$pid"
  kill "$pid"
  systemctl --user set-property --runtime "$SL" MemoryMax=infinity
  inside enter ': >"$HOME/ran"'; check "with no ceiling enter refuses" eq "$RC $(says 'no memory ceiling' "$ERR" && echo said)" "2 said"
  inside node ': >"$HOME/ran"'; check "  and node" eq "$RC" 2
  # A timer's unit that names the slice by itself skips the look outside: the kernel's number decides there.
  RC=0; systemd-run --user --quiet --wait --collect --pipe --slice="$SL" --setenv=HOME="$HOME" --setenv=PATH="$PATH" --setenv=AGENT_SANDBOX_STANDIN="$SL" \
    --setenv=AGENT_SANDBOX_PLAIN=1 -- "$SB" _unit node / -- bash -c ': >"$HOME/ran"' >/dev/null 2>&1 </dev/null || RC=$?
  check "  and the step inside the unit by itself" eq "$RC" 2
  check "  nothing ran" eq "$(find "$BOX/agent" "$BOX/node" -name ran)" ""
  systemctl --user set-property --runtime "$SL" MemoryMax=200M
  unset AGENT_SANDBOX_PLAIN
  inside enter ': >"$HOME/ran"'; check "on a folder that is no mount enter refuses" eq "$RC $(says 'not the mounted disk image' "$ERR" && echo said)" "2 said"
  inside node ': >"$HOME/ran"'; check "  and node" eq "$RC" 2
  RC=0; systemd-run --user --quiet --wait --collect --pipe --slice="$SL" --setenv=HOME="$HOME" --setenv=PATH="$PATH" --setenv=AGENT_SANDBOX_STANDIN="$SL" \
    -- "$SB" _unit agent / -- bash -c ': >"$HOME/ran"' >/dev/null 2>&1 </dev/null || RC=$?
  check "  and the step inside the unit by itself" eq "$RC" 2
  check "  nothing ran" eq "$(find "$BOX/agent" "$BOX/node" -name ran)" ""
}
case_live_network_fake_pasta() {
  live_world fake || return 0
  local own gw tries
  own="$(ip -o addr show | awk '{ sub(/\/.*/, "", $4); if ($4 !~ /^127\./ && $4 != "::1" && $4 !~ /^fe80/) print $4 }')"
  gw=""; ! grep -qi microsoft /proc/version || gw="$(ip route show default | awk '{ print $3 }')"
  tries='
import socket, subprocess, sys
dev = [l.split(": ")[1].split("@")[0] for l in subprocess.run(["ip", "-o", "link"], capture_output=True, text=True).stdout.splitlines()][1]
for a in sys.argv[1:]:
    for bound in (False, True):
        s = socket.socket(socket.AF_INET6 if ":" in a else socket.AF_INET); s.settimeout(3)
        try:
            if bound: s.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, dev.encode())
            s.connect((a, 8080)); print("OPEN", a, bound, s.recv(20).decode())
        except OSError as e: print("closed", a, bound)
'
  # shellcheck disable=SC2086  # one word for each address
  sb enter -- python3 -c "$tries" 192.0.2.1 $own $gw 127.0.0.1
  check "an address outside answers" eq "$(grep -c '^OPEN 192.0.2.1 .* outside$' <<<"$OUT")" 2
  check "  no address of this computer does, also for a socket bound to the device" eq "$(grep OPEN <<<"$OUT" | grep -vc 192.0.2.1 || true)" 0
  # shellcheck disable=SC2086
  check "  all were tried" eq "$(grep -c '^closed' <<<"$OUT")" $((2 * $(wc -w <<<"$own $gw 127.0.0.1")))
  sb enter -- bash -c 'd="$(ip -o link show | awk -F"[:@] *" "\$2 != \"lo\" { print \$2; exit }")"; ip route flush table local 2>/dev/null; ip addr add 10.9.9.9/32 dev "$d" 2>/dev/null && echo CHANGED
    unshare -Ur ip route flush table local 2>/dev/null && echo CHANGED; :'
  check "  the room cannot change its network" eq "$RC $OUT" "0 "
}
case_live_network() {  # the real pasta alone: what listens on this computer, tried from outside and from inside
  live_world || return 0
  [ "$PASTA" = real ] || { echo "    SKIP no pasta on this computer"; return 0; }
  local own tries port pid
  own="$(ip -o -4 addr show | awk '{ sub(/\/.*/, "", $4); print $4 }')"
  python3 -c 'import socket, sys
s = socket.socket(); s.bind(("0.0.0.0", 0)); s.listen(64); open(sys.argv[1] + ".new", "w").write(str(s.getsockname()[1]))
import os; os.rename(sys.argv[1] + ".new", sys.argv[1])
while True: c, _ = s.accept(); c.close()' "$WORLD/port" & pid=$!
  while [ ! -e "$WORLD/port" ]; do sleep 0.1; done
  port="$(command cat "$WORLD/port")"
  tries='
import socket, sys
for a in sys.argv[2:]:
    s = socket.socket(); s.settimeout(3)
    try: s.connect((a, int(sys.argv[1]))); print("OPEN")
    except OSError: print("closed")
'
  # shellcheck disable=SC2086  # one word for each address
  check "from outside each address of this computer answers" eq "$(python3 -c "$tries" "$port" $own | sort | uniq -c | xargs)" "$(wc -w <<<"$own") OPEN"
  # shellcheck disable=SC2086
  sb enter -- python3 -c "$tries" "$port" $own; check "  from enter none does" eq "$RC $(sort <<<"$OUT" | uniq -c | xargs)" "0 $(wc -w <<<"$own") closed"
  # shellcheck disable=SC2086
  sb node -- python3 -c "$tries" "$port" $own; check "  nor from node" eq "$RC $(sort <<<"$OUT" | uniq -c | xargs)" "0 $(wc -w <<<"$own") closed"
  kill "$pid"
}
case_live_signal() {
  live_world || return 0
  local pid n=0
  units() { systemctl --user list-units --no-legend --plain 'agent-sandbox-agent-*' | awk '{ print $1 }' | grep -c "agent-sandbox-agent-$pid-" || true; }
  "$SB" enter -- bash -c ': >"$HOME/up"; sleep 300' >/dev/null 2>&1 </dev/null & pid=$!
  while [ ! -e "$BOX/agent/up" ] && [ "$n" -lt 150 ]; do sleep 0.1; n=$((n + 1)); done
  check "it runs" eq "$(test -e "$BOX/agent/up" && echo up) $(units)" "up 1"
  kill -TERM "$pid"
  RC=0; wait "$pid" || RC=$?
  check "a TERM to sandbox.sh ends the unit" eq "$(units)" 0
  check "  and does not look like a success" eq "$RC" 143
  # Before there is a unit: the signal is not lost, and nothing goes on without its caller.
  rm "$BOX/agent/up"
  mkdir "$WORLD/late"
  printf '#!/usr/bin/env bash\n: >"%s/asked"\nsleep 1\nexec "%s" "$@"\n' "$WORLD" "$(command -v systemd-run)" >"$WORLD/late/systemd-run"
  chmod +x "$WORLD/late/systemd-run"
  PATH="$WORLD/late:$PATH" "$SB" enter -- bash -c 'sleep 2; : >"$HOME/up"' >/dev/null 2>&1 </dev/null & pid=$!
  while [ ! -e "$WORLD/asked" ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
  kill -TERM "$pid"
  RC=0; wait "$pid" || RC=$?
  check "a TERM before there is a unit ends it too" eq "$RC $(units)" "143 0"
  sleep 2.5; check "  and the command did not go on" gone "$BOX/agent/up"
}

for c in ${CASES:-setup-only-looks setup-apply setup-overwrites-no-file-of-the-person setup-smaller-never-larger status status-names-outside-connections attach remove \
  start-refuses gate standin run-and-join-refuse probe-follows-the-ceiling \
  live-walls live-rights live-rights-fake-pasta live-node live-ceiling live-network live-network-fake-pasta live-signal}; do run_case "$c"; done
[ "$FAILED" = 0 ]
