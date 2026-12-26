#!/usr/bin/env bash
# T12: the bwrap shim (factory/bin/lib/bwrap-shim, ADR-0006). Offline: the four argv shapes
# @adlc/fleet 1.12.0 builds (tests/fixtures/bwrap-shim/*.json, captured from the real modules by
# capture.sh in that directory), three host layouts under FACTORY_SHIM_ROOT (merged usr, a classic
# /bin directory, a box with none of the paths) and a recording stand-in for the real bwrap.
# Acceptance 1 (I12 on every shape and layout), 2 (idempotence), 3 (the version gate); plus the
# exact insertions, a PID namespace for every room (ADR-0006's amendment), the real-bwrap lookup, and
# the argv the shim leaves alone.
set -euo pipefail
# shellcheck source=tests/fakes/lib.sh
. "$(dirname "$0")/fakes/lib.sh"
SHIM="$BIN/lib/bwrap-shim"
FIX="$REPO_ROOT/tests/fixtures/bwrap-shim"
SHAPES="canary repo-command bounded-model host-read"

# The I12 reading of an argv, independent of the shim's own parser: every bwrap 0.9.0 option with its
# arity (`bwrap --help`), parsed up to `--`; then the write mounts, network flags and namespace flags.
JQ_DEFS='
  def arity: {
    "--unshare-all":0, "--share-net":0, "--unshare-user":0, "--unshare-user-try":0, "--unshare-ipc":0,
    "--unshare-pid":0, "--unshare-net":0, "--unshare-uts":0, "--unshare-cgroup":0, "--unshare-cgroup-try":0,
    "--disable-userns":0, "--assert-userns-disabled":0, "--clearenv":0, "--new-session":0,
    "--die-with-parent":0, "--as-pid-1":0,
    "--argv0":1, "--userns":1, "--userns2":1, "--pidns":1, "--uid":1, "--gid":1, "--hostname":1, "--chdir":1,
    "--unsetenv":1, "--lock-file":1, "--sync-fd":1, "--remount-ro":1, "--exec-label":1, "--file-label":1,
    "--proc":1, "--dev":1, "--tmpfs":1, "--mqueue":1, "--dir":1, "--seccomp":1, "--add-seccomp-fd":1,
    "--block-fd":1, "--userns-block-fd":1, "--info-fd":1, "--json-status-fd":1, "--cap-add":1,
    "--cap-drop":1, "--perms":1, "--size":1,
    "--setenv":2, "--bind":2, "--bind-try":2, "--dev-bind":2, "--dev-bind-try":2, "--ro-bind":2,
    "--ro-bind-try":2, "--bind-fd":2, "--ro-bind-fd":2, "--file":2, "--bind-data":2, "--ro-bind-data":2,
    "--symlink":2, "--chmod":2};
  def ops: . as $a | ($a | index("--") // length) as $end
    | [foreach range(0; $end) as $i ({skip: 0, op: null};
        if .skip > 0 then .skip -= 1 | .op = null
        else (arity[$a[$i]] // error("unknown option \($a[$i])")) as $k | .skip = $k | .op = $a[$i:$i + $k + 1] end;
        .op) | select(. != null)];
  def writes: [ops[] | select(.[0] | IN("--bind", "--bind-try", "--dev-bind", "--dev-bind-try", "--bind-fd",
                 "--bind-data", "--file", "--tmpfs", "--dir", "--dev", "--mqueue", "--proc"))] | sort;
  def net: [ops[] | select(.[0] | IN("--unshare-net", "--share-net", "--unshare-all"))] | sort;
  def ns: [ops[] | select(.[0] | test("^--(unshare-|share-net$|userns|pidns|disable-userns|assert-userns-disabled)"))] | sort;
  def private: [["--dev", "/dev"], ["--proc", "/proc"], ["--tmpfs", "/tmp"]];
  def pidns: any(ops[]; .[0] | IN("--unshare-pid", "--unshare-all"));
'

roots() {  # three host layouts under $WORLD/root-*
  local r
  r="$WORLD/root-merged"
  mkdir -p "$r/usr/bin" "$r/usr/sbin" "$r/usr/lib" "$r/usr/lib64" "$r/etc/ssl/certs" "$r/run"
  ln -s usr/bin "$r/bin"; ln -s usr/sbin "$r/sbin"; ln -s usr/lib "$r/lib"; ln -s usr/lib64 "$r/lib64"
  echo 'nameserver 10.0.0.1' >"$r/run/resolv.conf"; ln -s ../run/resolv.conf "$r/etc/resolv.conf"
  echo '127.0.0.1 localhost' >"$r/etc/hosts"; mkdir "$r/etc/alternatives"
  r="$WORLD/root-classic"
  mkdir -p "$r/usr/bin" "$r/bin" "$r/sbin" "$r/lib" "$r/etc/ssl"
  echo 'nameserver 10.0.0.1' >"$r/etc/resolv.conf"; echo '127.0.0.1 localhost' >"$r/etc/hosts"
  mkdir -p "$WORLD/root-bare"
}
setup() {
  WORLD="$(mktemp -d "${TMPDIR:-/tmp}/bwrap-shim.XXXXXX")"
  # shellcheck disable=SC2064  # expand now: WORLD is per case
  trap "rm -rf '$WORLD'" EXIT
  roots
  # the stand-in for the real bwrap: records its argv, prints what it was asked to run
  mkdir -p "$WORLD/real" "$WORLD/shim"
  printf '#!/usr/bin/env bash\nfor a in "$@"; do jq -n --arg a "$a" '"'"'$a'"'"'; done | jq -sc . >>"%s/real.log"\necho real-bwrap\n' \
    "$WORLD" >"$WORLD/real/bwrap"
  chmod +x "$WORLD/real/bwrap"
  ln -s "$SHIM" "$WORLD/shim/bwrap"
  echo 1.12.0 >"$WORLD/shim/fleet-pin"
  # the tools the shim itself needs, without any bwrap
  mkdir -p "$WORLD/sys"
  local t
  for t in bash env jq readlink dirname basename cat; do ln -s "$(command -v "$t")" "$WORLD/sys/$t"; done
  : >"$WORLD/real.log"
}
args_of() { jq -c '.[1:]' "$FIX/$1.json"; }          # fleet's argv without argv[0]
shim_argv() {  # shim_argv <layout> <pin> <json args>: the shim's output, one JSON array
  local -a a=()
  while IFS= read -r -d '' x; do a+=("$x"); done < <(jq -j '.[] | . + "\u0000"' <<<"$3")
  FACTORY_SHIM_ROOT="$WORLD/root-$1" "$SHIM" argv "$2" ${a[@]+"${a[@]}"}
}
i12() {  # i12 <in> <out>: the I12 verdict, "ok" or the first broken clause
  jq -rn --argjson in "$1" --argjson out "$2" "$JQ_DEFS"'
    (($out | length) - ($in | length)) as $n
    | ($out[0:$n]) as $ins
    | (if $in | pidns then [] else [["--unshare-pid"]] end) as $pid
    | if $n < 0 or $out[$n:] != $in then "fleet argv dropped or moved"
      elif any($ins | ops[]; length != arity[.[0]] + 1) then "insertion is not whole options"
      elif any($ins | ops[]; (.[0] | IN("--ro-bind", "--symlink", "--unshare-pid")) or IN(private[]) | not) then "an insertion that is not allowed"
      elif any($ins | ops[]; .[0] == "--ro-bind" and .[1] != .[2]) then "a --ro-bind that moves a path"
      elif ([$in, $ins | ops[]] | any(private[] as $p | ([.[] | select(.[0:1] + .[-1:] == $p or (.[0] | IN("--bind", "--ro-bind", "--dev-bind")) and .[-1] == $p[1])] | length); . > 1)) then "a private folder over a mount of fleet"
      elif (($in | writes) + [$ins | ops[] | select(IN(private[]))] | sort) != ($out | writes) then "write mounts differ"
      elif ($in | net) != ($out | net) then "network flags differ"
      elif ($out | pidns | not) then "a room without a PID namespace"
      elif (($in | ns) + $pid | sort) != ($out | ns) then "namespace flags differ"
      else "ok" end'
}
inserted() { jq -c --argjson in "$1" '.[0:(length - ($in | length))]' <<<"$2"; }

# ---------------------------------------------------------------------------------------------
case_fixtures() {
  setup
  local s
  for s in $SHAPES; do
    check "fixture $s: argv[0] bwrap, parses as bwrap 0.9.0 options up to --" \
      eq "$(jq -r "$JQ_DEFS"'"\(.[0]) \(.[1:] | ops | length > 0) \(index("--") != null)"' "$FIX/$s.json")" "bwrap true true"
  done
  check "the capture command is recorded beside them" grep -q 'node --input-type=module -e' "$FIX/capture.sh"
  check "  canary: the shape bin/fleet.mjs dispatchCanary runs" \
    eq "$(jq -c '.[-3:]' "$FIX/canary.json")" '["/bin/sh","-c","echo __fleet_canary_ok__"]'
  check "  host-read: --ro-bind / /" eq "$(jq -c '.[1:] | [index("--ro-bind"), .[index("--ro-bind") + 1]]' "$FIX/host-read.json")" '[3,"/"]'
  check "  bounded-model: --unshare-net and fleet's SYSTEM_ROOTS bound" \
    eq "$(jq -c '[index("--unshare-net") != null, ([.[] | select(IN("/usr", "/lib", "/lib64", "/etc/ssl", "/etc/resolv.conf", "/etc/hosts"))] | length)]' "$FIX/bounded-model.json")" '[true,12]'
}

case_i12() {
  setup
  local s l in out v
  for l in merged classic bare; do
    for s in $SHAPES; do
      in="$(args_of "$s")"
      out="$(shim_argv "$l" 1.12.0 "$in")"
      v="$(i12 "$in" "$out")"
      check "I12 $s on a $l host: only read-only roots and a missing --unshare-pid prepended; writes, net, other namespaces equal" eq "$v" ok
    done
  done
  # the checker itself catches each broken clause
  in="$(args_of canary)"
  check "  checker: a dropped fleet argument" eq "$(i12 "$in" "$(jq -c 'del(.[0])' <<<"$in")")" "fleet argv dropped or moved"
  check "  checker: a writable bind" eq "$(i12 "$in" "$(jq -c '["--bind", "/usr", "/usr"] + .' <<<"$in")")" "an insertion that is not allowed"
  check "  checker: a network flag" eq "$(i12 "$in" "$(jq -c '["--share-net"] + .' <<<"$in")")" "an insertion that is not allowed"
  check "  checker: a private folder at another place" eq "$(i12 "$in" "$(jq -c '["--tmpfs", "/usr"] + .' <<<"$in")")" "an insertion that is not allowed"
  check "  checker: a private folder where fleet mounts one" \
    eq "$(i12 "$(args_of bounded-model)" "$(args_of bounded-model | jq -c '["--tmpfs", "/tmp"] + .')")" "a private folder over a mount of fleet"
  check "  checker: half an option" eq "$(i12 "$in" "$(jq -c '["--ro-bind", "/usr"] + .' <<<"$in")")" "insertion is not whole options"
  check "  checker: no PID namespace" eq "$(i12 "$in" "$in")" "a room without a PID namespace"
  check "  checker: a second PID flag where fleet has one" \
    eq "$(i12 "$(args_of bounded-model)" "$(args_of bounded-model | jq -c '["--unshare-pid"] + .')")" "namespace flags differ"
  check "  checker: --ro-bind that moves a path" eq "$(i12 "$in" "$(jq -c '["--ro-bind", "/", "/usr"] + .' <<<"$in")")" "a --ro-bind that moves a path"
  check "  checker: a reordered fleet argv" eq "$(i12 "$in" "$(jq -c '.[1:2] + .[0:1] + .[2:]' <<<"$in")")" "fleet argv dropped or moved"
}

case_inserts() {
  setup
  check "canary, merged usr: a PID namespace, /usr bound, /bin /sbin /lib /lib64 as symlinks, the /etc files bound, a /dev, /proc and /tmp of its own" \
    eq "$(inserted "$(args_of canary)" "$(shim_argv merged 1.12.0 "$(args_of canary)")")" \
       '["--unshare-pid","--ro-bind","/usr","/usr","--symlink","usr/bin","/bin","--symlink","usr/sbin","/sbin","--symlink","usr/lib","/lib","--symlink","usr/lib64","/lib64","--ro-bind","/etc/ssl","/etc/ssl","--ro-bind","/etc/resolv.conf","/etc/resolv.conf","--ro-bind","/etc/hosts","/etc/hosts","--ro-bind","/etc/alternatives","/etc/alternatives","--dev","/dev","--proc","/proc","--tmpfs","/tmp"]'
  check "  the symlinked /etc/resolv.conf is bound through, never re-made as a symlink" \
    eq "$(shim_argv merged 1.12.0 "$(args_of canary)" | jq -c '[index("/etc/resolv.conf"), .[index("/etc/resolv.conf") - 1]]')" '[20,"--ro-bind"]'
  check "repo-command, merged usr: the same nine paths, then the private folders" \
    eq "$(inserted "$(args_of repo-command)" "$(shim_argv merged 1.12.0 "$(args_of repo-command)")" | jq -c '.[1:-6] | [.[range(2; length; 3)]]')" \
       '["/usr","/bin","/sbin","/lib","/lib64","/etc/ssl","/etc/resolv.conf","/etc/hosts","/etc/alternatives"]'
  check "bounded-model, merged usr: only /bin, /sbin and /etc/alternatives (fleet binds its SYSTEM_ROOTS and its own /dev, /proc and /tmp)" \
    eq "$(inserted "$(args_of bounded-model)" "$(shim_argv merged 1.12.0 "$(args_of bounded-model)")")" \
       '["--symlink","usr/bin","/bin","--symlink","usr/sbin","/sbin","--ro-bind","/etc/alternatives","/etc/alternatives"]'
  check "host-read: no path (it binds / already), only the PID namespace" \
    eq "$(shim_argv merged 1.12.0 "$(args_of host-read)")" "$(args_of host-read | jq -c '["--unshare-pid"] + .')"
  check "canary, classic /bin directory: /usr, /lib and the /etc files bound; /bin /sbin are not system roots" \
    eq "$(inserted "$(args_of canary)" "$(shim_argv classic 1.12.0 "$(args_of canary)")" | jq -c '.[1:-6] | [.[range(2; length; 3)]]')" \
       '["/usr","/lib","/etc/ssl","/etc/resolv.conf","/etc/hosts"]'
  check "canary, a box with none of the paths: only the PID namespace and the private folders" \
    eq "$(shim_argv bare 1.12.0 "$(args_of canary)")" \
       "$(args_of canary | jq -c '["--unshare-pid","--dev","/dev","--proc","/proc","--tmpfs","/tmp"] + .')"
  rm "$WORLD/root-merged/run/resolv.conf"
  check "a dangling /etc/resolv.conf is skipped" \
    eq "$(shim_argv merged 1.12.0 "$(args_of canary)" | jq 'index("/etc/resolv.conf")')" null
  check "a path fleet mounts itself is skipped (trailing slash and doubled slashes are the same path)" \
    eq "$(shim_argv merged 1.12.0 '["--tmpfs", "//etc//ssl/", "--", "true"]' | jq -c '[.[] | select(test("etc"))]')" \
       '["/etc/hosts","/etc/hosts","/etc/alternatives","/etc/alternatives","//etc//ssl/"]'
  check "  so is every path when fleet binds /" eq "$(shim_argv merged 1.12.0 '["--bind", "/", "/", "true"]')" '["--unshare-pid","--bind","/","/","true"]'
  check "an argv with no -- (the command is the first non-option) still gets the flag and the binds" \
    eq "$(shim_argv merged 1.12.0 '["--unshare-net", "/bin/sh", "-c", "--tmpfs /usr"]' | jq -c '.[0:4]')" '["--unshare-pid","--ro-bind","/usr","/usr"]'
}

# A room without a PID namespace of its own can signal every process of the user outside it. Fleet gives
# one to the bounded model plane only; the shim adds it to the others (ADR-0006, amendment).
case_pid_namespace() {
  setup
  local s l n
  for l in merged classic bare; do
    for s in $SHAPES; do
      check "$s on a $l host: exactly one --unshare-pid, before the command" \
        eq "$(shim_argv "$l" 1.12.0 "$(args_of "$s")" | jq -c '.[0:index("--")] | [.[] | select(. == "--unshare-pid")] | length')" 1
    done
  done
  count() { shim_argv bare 1.12.0 "$1" | jq -c '[.[] | select(. == "--unshare-pid")] | length'; }
  for n in '["--unshare-all", "--", "true"]' '["--unshare-all", "--ro-bind", "/", "/", "true"]'; do
    check "--unshare-all holds one already, nothing added: $n" eq "$(count "$n")" 0
  done
  check "--unshare-pid behind other options is seen" eq "$(count '["--ro-bind", "/", "/", "--unshare-pid", "--", "true"]')" 1
  check "the word in the command, or as another option's value, is not the flag" \
    eq "$(count '["--", "echo", "--unshare-pid"]') $(count '["--setenv", "X", "--unshare-pid", "--", "true"]')" "2 2"
  check "--pidns joins a namespace that is there already: a new one is asked for all the same" \
    eq "$(count '["--pidns", "3", "--", "true"]')" 1
}

case_idempotent() {
  setup
  local s l once twice
  for l in merged classic bare; do
    for s in $SHAPES; do
      once="$(shim_argv "$l" 1.12.0 "$(args_of "$s")")"
      twice="$(shim_argv "$l" 1.12.0 "$once")"
      check "idempotent: $s on a $l host, shim(shim(argv)) = shim(argv)" eq "$twice" "$once"
    done
  done
}

case_version_gate() {
  setup
  local s p
  for p in 1.12.1 1.13.0 1.11.9 2.0.0 1.12.0-rc.1 v1.12.0 "1.12.0 " ""; do
    for s in $SHAPES; do
      check "pin '$p' on $s: argv unchanged" eq "$(shim_argv merged "$p" "$(args_of "$s")")" "$(args_of "$s")"
    done
  done
  check "pin 1.12.0 on canary: changed" test "$(shim_argv merged 1.12.0 "$(args_of canary)")" != "$(args_of canary)"
}

run_as_bwrap() {  # run_as_bwrap <PATH> <fixture>: the shim as fleet calls it; sets RC, OUT, ERR, GOT (the real bwrap's argv)
  local -a a=()
  while IFS= read -r -d '' x; do a+=("$x"); done < <(jq -j '.[1:][] | . + "\u0000"' "$FIX/$2.json")
  : >"$WORLD/real.log"
  RC=0
  OUT="$(PATH="$1" FACTORY_SHIM_ROOT="$WORLD/root-merged" bwrap "${a[@]}" 2>"$WORLD/err")" || RC=$?
  ERR="$(command cat "$WORLD/err")"
  GOT="$(command cat "$WORLD/real.log")"
}

case_exec() {
  setup
  local base="$WORLD/sys" want
  want="$(shim_argv merged 1.12.0 "$(args_of canary)")"
  run_as_bwrap "$WORLD/shim:$WORLD/real:$base" canary
  check "as \`bwrap\` with pin 1.12.0: execs the real bwrap with the shim's argv" eq "$RC $OUT $GOT" "0 real-bwrap $want"
  echo 1.13.0 >"$WORLD/shim/fleet-pin"
  run_as_bwrap "$WORLD/shim:$WORLD/real:$base" canary
  check "  pin 1.13.0 beside it: fleet's argv unchanged" eq "$GOT" "$(args_of canary)"
  rm "$WORLD/shim/fleet-pin"
  run_as_bwrap "$WORLD/shim:$WORLD/real:$base" canary
  check "  no pin file: fleet's argv unchanged" eq "$GOT" "$(args_of canary)"
  echo 1.12.0 >"$WORLD/shim/fleet-pin"
  # shim of shim: a second shim directory and the shim's own directory ahead of the real one
  mkdir -p "$WORLD/shim2"; ln -s "$SHIM" "$WORLD/shim2/bwrap"; echo 1.12.0 >"$WORLD/shim2/fleet-pin"
  run_as_bwrap "$WORLD/shim:$WORLD/shim2:$BIN/lib:relative/dir:$WORLD/real:$base" canary
  check "  another shim, its own directory and a relative entry ahead of the real bwrap: skipped, argv shimmed once" \
    eq "$RC $GOT" "0 $want"
  run_as_bwrap "$WORLD/shim:$WORLD/shim2:$base" canary
  check "  no real bwrap on PATH: exit 127, named" eq "$RC $ERR" "127 bwrap-shim: no real bwrap on PATH"
}

# The list of changed paths (ADR-0008): made on the host from the clone, mounted read-only, and only for
# a room that opens in a worktree of that clone.
case_changed_list() {
  setup
  local c="$WORLD/clone" base="$WORLD/shim:$WORLD/real:$PATH" list t
  # the computer's own lint tools stay out of it: a script is never bound (case lint-tools)
  for t in shellcheck actionlint; do printf '#!/bin/sh\n' >"$WORLD/real/$t"; chmod +x "$WORLD/real/$t"; done
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  room() {  # room <folder> [bwrap args...]: a repo-command room that opens there; sets GOT
    local d="$1"; shift
    : >"$WORLD/real.log"
    PATH="$base" FACTORY_SHIM_ROOT="$WORLD/root-merged" bwrap --unshare-net "$@" --chdir "$d" --bind "$d" "$d" -- true >/dev/null 2>"$WORLD/err"
    GOT="$(command cat "$WORLD/real.log")"
  }
  at() { jq -r 'index("/run/factory/changed-paths") as $i | if $i == null then "none" else "\(.[$i - 2]) \(.[$i - 1])" end' <<<"$GOT"; }
  git init -q -b main "$c"
  mkdir -p "$c/old"; echo a >"$c/old/a"; echo b >"$c/b"
  git -C "$c" add -A; git -C "$c" commit -qm base
  git -C "$c" update-ref refs/remotes/origin/main HEAD
  git -C "$c" worktree add -q -b fleet/t "$c/.worktrees/T/.worktrees/fleet-t-gate"
  local w="$c/.worktrees/T/.worktrees/fleet-t-gate"
  mkdir -p "$w/workshop/toy"; echo x >"$w/workshop/toy/run.sh"; chmod +x "$w/workshop/toy/run.sh"
  ln -s /etc/passwd "$w/workshop/toy/link"; git -C "$w" mv old/a a
  git -C "$w" add -A; git -C "$w" commit -qm change
  room "$w"
  check "no clone named beside the link: no list" eq "$(at)" none
  echo "$c" >"$WORLD/shim/clone"
  room "$w"
  list="$WORLD/shim/changed-$(git -C "$w" rev-parse HEAD)"
  check "a room that opens in a worktree of the clone: the list, read-only" eq "$(at)" "--ro-bind $list"
  check "  it names both commits, each path with its mode (a moved file under both names), and its own end" \
    eq "$(command cat "$list")" "factory-changed-paths 1 $(git -C "$c" rev-parse main) $(git -C "$w" rev-parse HEAD)
100644 a
000000 old/a
120000 workshop/toy/link
100755 workshop/toy/run.sh
end 4"
  check "  every other argument is as without it" \
    eq "$(jq -c 'index("/run/factory/changed-paths") as $i | .[0:$i - 2] + .[$i + 1:]' <<<"$GOT")" \
       "$(FACTORY_SHIM_ROOT="$WORLD/root-merged" "$SHIM" argv 1.12.0 --unshare-net --chdir "$w" --bind "$w" "$w" -- true)"
  check "  nothing is left beside it" eq "$(cd "$WORLD/shim" && ls | sed 's/^changed-.*/changed/' | tr '\n' ' ')" "bwrap changed clone fleet-pin "
  printf '%s' "$c" >"$WORLD/shim/clone"; room "$w"
  check "a clone file that is cut off: no list, and the room starts" eq "$(at) $(jq 'length > 20' <<<"$GOT")" "none true"
  : >"$WORLD/shim/clone"; room "$w"
  check "an empty clone file: the same" eq "$(at) $(jq 'length > 20' <<<"$GOT")" "none true"
  echo "$c" >"$WORLD/shim/clone"
  git -C "$c" worktree add -q -b gone "$c/.worktrees/a/gone"; rm -r "$c/.worktrees/a"; room "$w"
  check "a worktree beside it whose folder is gone: the list all the same" eq "$(at)" "--ro-bind $list"
  mkdir -p "$w/../other"; git -C "$w/../other" init -q
  room "$w/../other"
  check "a folder that is no worktree of the clone (the model's is cut from the mirror): no list" eq "$(at)" none
  echo "gitdir: $w/../other/.git" >"$w/.git"
  room "$w"
  check "a .git that a build's test wrote again changes nothing: the clone says what the worktree holds" eq "$(at)" "--ro-bind $list"
  room "$w" --tmpfs /run
  check "a /run of fleet's own: no list" eq "$(at)" none
  echo 1.13.0 >"$WORLD/shim/fleet-pin"; room "$w"
  check "another pin: no list" eq "$(at)" none
  echo 1.12.0 >"$WORLD/shim/fleet-pin"
  git -C "$c" update-ref -d refs/remotes/origin/main; room "$w"
  check "a clone with no origin/main: no list, and the room starts" eq "$(at) $(jq 'length > 20' <<<"$GOT")" "none true"
  git -C "$c" update-ref refs/remotes/origin/main main
  git -C "$c" worktree add -q -b odd "$c/.worktrees/odd"; echo x >"$c/.worktrees/odd/$(printf 'a\n100644 b')"
  git -C "$c/.worktrees/odd" add -A; git -C "$c/.worktrees/odd" commit -qm odd; room "$c/.worktrees/odd"
  check "a path with a newline in it could forge a line: no list" eq "$(at)" none
}

case_left_alone() {
  setup
  local a
  for a in '["--version"]' '["--help"]' '["--args", "3", "--", "true"]' '["--overlay-src", "/x", "--", "true"]' \
           '["--unshare-net", "--bind", "/tmp"]'; do
    check "left alone: $a" eq "$(shim_argv merged 1.12.0 "$a" 2>/dev/null)" "$(jq -c . <<<"$a")"
  done
  check "  an option bwrap 0.9.0 lacks is named on stderr" \
    eq "$(shim_argv merged 1.12.0 '["--overlay-src", "/x", "--", "true"]' 2>&1 >/dev/null)" \
       "bwrap-shim: unknown bwrap option --overlay-src; argv passed through unchanged"
  check "no argument: the flag and the binds alone (the real bwrap then prints its usage)" \
    eq "$(shim_argv merged 1.12.0 '[]' | jq length)" 34
}

# `make lint` needs two tools; on a computer without root they lie outside the system roots.
case_lint_tools() {
  setup
  local loc="$WORLD/home/.local/bin" lib="$WORLD/home/lib" usr="$WORLD/root-merged/usr/bin" t
  mkdir -p "$loc" "$lib"
  elf() { printf '\177ELF made up\n' >"$1"; chmod +x "$1"; }
  got() {  # got [bwrap args...]: what a room called by fleet gets of the two, as "source place" lines
    : >"$WORLD/real.log"
    PATH="$WORLD/shim:$loc:$usr:$WORLD/real:$WORLD/sys" FACTORY_SHIM_ROOT="$WORLD/root-merged" bwrap --unshare-net "$@" -- true >/dev/null 2>&1
    jq -r '. as $a | range(length) | select($a[.] | test("(shellcheck|actionlint)$")) | select($a[. - 2] == "--ro-bind") | "\($a[. - 1]) \($a[.])"' "$WORLD/real.log"
  }
  tool() { PATH="$loc:$usr:$WORLD/sys" FACTORY_SHIM_ROOT="$WORLD/root-merged" "$SHIM" tool "$@" || echo none; }
  check "none on PATH: no bind" eq "$(got)" ""
  elf "$lib/sc"; ln -s "$lib/sc" "$loc/shellcheck"; elf "$loc/actionlint"
  check "two programs outside the system roots: each bound read-only, from its real file to the place on PATH" \
    eq "$(got)" "$lib/sc $loc/shellcheck
$loc/actionlint $loc/actionlint"
  check "  tool names the place" eq "$(tool 1.12.0 shellcheck) $(tool 1.12.0 actionlint)" "$loc/shellcheck $loc/actionlint"
  check "  tool: another pin, another name: none" eq "$(tool 1.13.0 shellcheck) $(tool 1.12.0 bash)" "none none"
  check "a room where fleet binds /: nothing" eq "$(got --ro-bind / /)" ""
  check "a room with a folder of fleet's own above it (the model's HOME): nothing" eq "$(got --tmpfs "$WORLD/home/")" ""
  check "called as bwrap-shim argv: nothing (no room of fleet's)" \
    eq "$(PATH="$loc:$PATH" shim_argv merged 1.12.0 '["--unshare-net","--","true"]' | jq '[.[] | select(test("shellcheck|actionlint"))] | length')" 0
  echo 1.13.0 >"$WORLD/shim/fleet-pin"
  check "another pin: nothing" eq "$(got)" ""
  echo 1.12.0 >"$WORLD/shim/fleet-pin"
  elf "$usr/actionlint"
  check "one in the system roots too: the room sees that one, no bind" eq "$(got)" "$lib/sc $loc/shellcheck"
  printf '#!/bin/sh\n' >"$lib/sc"
  check "a script is not bound: its interpreter's files would be missing" eq "$(got) $(tool 1.12.0 shellcheck)" " none"
  rm "$loc/shellcheck"; elf "$lib/sc"; ln -s "$lib/sc" "$usr/shellcheck"
  check "a link inside the system roots to a file outside: no bind" eq "$(got) $(tool 1.12.0 shellcheck)" " none"
}

case_probe() {
  setup
  local p
  p="$(PATH="$WORLD/real:$WORLD/sys" FACTORY_SHIM_ROOT="$WORLD/root-merged" "$SHIM" probe)"
  check "probe, merged usr: the real bwrap, merged_usr, ready" \
    eq "$(jq -c '[.fleet_pin, .bwrap, .merged_usr, .ready]' <<<"$p")" "[\"1.12.0\",\"$WORLD/real/bwrap\",true,true]"
  check "  each path with what the shim inserts" \
    eq "$(jq -c '[.paths[] | "\(.path):\(.host):\(.insert)\(if .target then ":" + .target else "" end)"]' <<<"$p")" \
       '["/usr:directory:ro-bind","/bin:symlink:symlink:usr/bin","/sbin:symlink:symlink:usr/sbin","/lib:symlink:symlink:usr/lib","/lib64:symlink:symlink:usr/lib64","/etc/ssl:directory:ro-bind","/etc/resolv.conf:symlink:ro-bind","/etc/hosts:file:ro-bind","/etc/alternatives:directory:ro-bind"]'
  p="$(PATH="$WORLD/real:$WORLD/sys" FACTORY_SHIM_ROOT="$WORLD/root-classic" "$SHIM" probe)"
  check "probe, classic /bin: not merged usr, still ready; /bin is not a system root" \
    eq "$(jq -c '[.merged_usr, .ready, (.paths[] | select(.path == "/bin") | .why)]' <<<"$p")" '[false,true,"not-a-system-root"]'
  p="$(PATH="$WORLD/shim:$WORLD/sys" FACTORY_SHIM_ROOT="$WORLD/root-bare" "$SHIM" probe)"
  check "probe, no real bwrap and no /usr: not ready" eq "$(jq -c '[.bwrap, .ready, .paths[0].why]' <<<"$p")" '[null,false,"absent"]'
}

cd "$REPO_ROOT"
for c in fixtures i12 inserts pid-namespace idempotent version-gate exec changed-list lint-tools left-alone probe; do
  run_case "$c"
done
[ "$FAILED" = 0 ]
