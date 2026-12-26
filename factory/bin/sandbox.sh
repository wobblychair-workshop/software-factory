#!/usr/bin/env bash
# sandbox — the one place on this computer where an agent of the tank, and a node, may run (ADR-0012).
#
#   sandbox.sh setup [--apply] [--disk-gb N] [--memory-gb N]
#   sandbox.sh status [--json]
#   sandbox.sh enter [-- <command>...]
#   sandbox.sh node [--socket PATH]... [--show PATH]... -- <command>...
#   sandbox.sh attach            (the tank's link comes on standard input)
#   sandbox.sh remove
#
#   setup    looks, and says what it would do. With --apply it writes the slice's file and loads it, makes the
#            disk image, the unit that mounts it and the list of programs. It prints the commands that need root
#            and runs none of them. --disk-gb and --memory-gb take a smaller share, never a larger one.
#   status   says `ready` (exit 0) or what is missing (exit 2); names each file outside the sandbox where Claude
#            Code holds a connection called `tank`; warns when the disk is more than 80 percent full.
#   enter    starts Claude Code, or the command, inside the agent's walls.
#   node     starts the command inside the node's walls. --socket shows one socket and --show one file or folder,
#            read-only, at its own path.
#   attach   writes the tank's link into the Claude Code settings of the agent's folder. It prints the link
#            nowhere and hands it to no program as an argument. Close Claude Code in the sandbox first.
#   remove   takes the sandbox away, after a question. While it is mounted it only prints root's commands.
#
# Everything in the sandbox together gets at most 8 GB of memory, no swap, at most 100 GB of disk and every core
# (GB is GiB here, as `df -h` counts). ~/agent-sandbox is a disk image with two folders, and neither sees the
# other: agent/ is the home of the agent in the tank, node/ the home of the node.
#
# A unit of the sandbox sees /usr, a few files of /etc, its one folder (the only thing of the computer that it can
# write, with a /tmp and a /var/tmp on the image) and the programs of ~/.local/share/agent-sandbox/programs, one path
# per line. Its network leads out only: an address of this computer does not answer.
#
# How it starts: a unit of the user's systemd in the slice, then pasta's network namespace, then bubblewrap. The
# words `_unit` and `_net` are those two steps, for this script alone.
#
# For trials only: AGENT_SANDBOX_STANDIN=<name>.slice takes another slice, and AGENT_SANDBOX_PLAIN=1 with it a plain
# folder in the image's place. Both are refused with the user's real home.
# Exit 0 done or ready; 2 refused or not ready; 1 an operational error; enter and node: the command's own code.
set -euo pipefail
PROG=sandbox   # lib/common.sh reads it
# shellcheck source=factory/bin/lib/common.sh
. "$(dirname "$0")/lib/common.sh"
# shellcheck source=factory/bin/lib/sandbox.sh
. "$(dirname "$0")/lib/sandbox.sh"

usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }

MAX_DISK_GB=100 MAX_MEMORY_GB=8 KEEP_FREE_GB=20 MIN_DISK_GB=5
GIB=1073741824
SELF="$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")"
SYSTEM_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
DNS=169.254.1.1   # the room's resolver: pasta hands what is sent there to the computer's own
PROGRAMS=(claude node npm npx git gh jq rg make uv vetto ralon tamperguard dcg cux adlc adversarial-review shellcheck actionlint)

[ "$(uname -s)" = Linux ] || refuse "this sandbox needs Linux or WSL2; on another system only an agent that chats can be in the tank"
# In the network namespace of step 3 this user is called 0, and is no root of the computer.
[ "$(id -u)" != 0 ] || [ "${1:-}" = _net ] || refuse "running as root: start it as your own user"
[[ "${HOME:-}" =~ ^/[A-Za-z0-9._@/-]+$ ]] || die "HOME is not set, or holds a character that a unit's file cannot take"
HOME="$(readlink -f "$HOME")" || die "HOME does not exist"
export HOME PATH="$PATH:$SYSTEM_PATH"

PLAIN=0
if [ -n "${AGENT_SANDBOX_STANDIN:-}" ]; then
  person_home="$(getent passwd "$(id -u)" | cut -d: -f6)" || die "cannot read this user's home"
  [ "$HOME" != "$(readlink -f "$person_home")" ] || refuse "AGENT_SANDBOX_STANDIN is for trials in a made-up home"
  [[ "$AGENT_SANDBOX_STANDIN" =~ ^[a-z0-9]+\.slice$ ]] || die "AGENT_SANDBOX_STANDIN must be a slice's name without a dash"
  SANDBOX_SLICE="$AGENT_SANDBOX_STANDIN"
  [ "${AGENT_SANDBOX_PLAIN:-}" != 1 ] || PLAIN=1
fi

BOX="$HOME/agent-sandbox"
SHARE="$HOME/.local/share/agent-sandbox"
IMAGE="$SHARE/disk.img"
UNITS="$HOME/.config/systemd/user"

# shellcheck disable=SC2088  # the ~ is for the reader
short() { case "$1" in "$HOME"/*) printf '~/%s\n' "${1#"$HOME"/}" ;; *) printf '%s\n' "$1" ;; esac; }
has() { command -v "$1" >/dev/null 2>&1; }
slice_says() { systemctl --user show "$SANDBOX_SLICE" -p "$1" --value 2>/dev/null; }

# ---- what is missing ---------------------------------------------------------------------------
mounted() {  # is ~/agent-sandbox the image, mounted as setup's unit mounts it?
  local target source fstype options
  read -r target source fstype options < <(findmnt -n -M "$BOX" -o TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null) || return 1
  [ "$target" = "$BOX" ] && [[ "$source" == /dev/loop* && "$fstype" = ext4 ]] || return 1
  [[ ",$options," == *,nosuid,* && ",$options," == *,nodev,* && ",$options," == *,discard* ]]
}

room_works() {
  bwrap --unshare-user --unshare-pid --ro-bind / / --proc /proc --dev /dev --size 1048576 --tmpfs /dev/shm \
    --remount-ro /dev /usr/bin/true >/dev/null 2>&1
}

look() {  # one line for each thing that is missing; nothing when the sandbox can start
  local c max swap
  for c in systemctl systemd-run findmnt flock ip jq bwrap pasta; do
    has "$c" && continue
    case "$c" in
      pasta) echo "the program pasta (package passt)" ;;
      bwrap) echo "the program bwrap (package bubblewrap)" ;;
      ip) echo "the program ip (package iproute2)" ;;
      *) echo "the program $c" ;;
    esac
  done
  if has bwrap && ! room_works; then echo "bubblewrap cannot start a room here (are unprivileged user namespaces off?)"; fi
  if has systemctl; then
    max="$(slice_says MemoryMax)" || max=""
    swap="$(slice_says MemorySwapMax)" || swap=""
    if [ -z "$max" ]; then echo "this user's systemd does not answer"
    elif ! [[ "$max" =~ ^[1-9][0-9]*$ ]]; then echo "$SANDBOX_SLICE has no memory ceiling"
    elif [ "$max" -gt $((MAX_MEMORY_GB * GIB)) ]; then echo "$SANDBOX_SLICE may take more than $MAX_MEMORY_GB GB of memory"
    elif [ "$swap" != 0 ]; then echo "$SANDBOX_SLICE may use swap"; fi
  fi
  if [ "$PLAIN" = 0 ] && has findmnt && ! mounted; then echo "$(short "$BOX") is not the mounted disk image"
  elif [ ! -d "$BOX/agent" ] || [ ! -d "$BOX/node" ]; then echo "$(short "$BOX") lacks agent/ or node/"; fi
}

# ---- enter and node, step 1: outside -------------------------------------------------------------
start() {  # start <agent|node> [--socket P | --show P]... [-- <command>...]
  local kind="$1" missing unit pid v rc=0 ended=0
  local -a pass=() env=() io=(--pipe) run
  shift
  while [ $# -gt 0 ] && [ "$1" != -- ]; do
    case "$1" in
      --socket|--show)
        [ "$kind" = node ] || die "$1 belongs to node"
        [[ "${2:-}" == /* ]] || die "$1 needs a whole path"
        pass+=("$1" "$2"); shift ;;
      *) warn "unknown argument: $1"; usage ;;
    esac
    shift
  done
  [ $# = 0 ] || shift
  if [ $# = 0 ]; then
    [ "$kind" = agent ] || die "node needs a command: sandbox.sh node -- <command>"
    set -- claude
  fi
  # What runs inside could change a script that lies inside, and this one also runs outside.
  case "$SELF" in "$BOX"/*) refuse "start sandbox.sh from a clone outside $(short "$BOX")" ;; esac
  missing="$(look)"
  if [ -n "$missing" ]; then
    sed 's/^/sandbox: missing: /' <<<"$missing" >&2
    refuse "nothing was started. See: sandbox.sh setup"
  fi
  pass=(_unit "$kind" "$(pwd -P)" "${pass[@]}" -- "$@")
  if sandbox_cgroup >/dev/null; then exec /usr/bin/env bash "$SELF" "${pass[@]}"; fi   # a timer's unit that names the slice

  for v in HOME PATH TERM LANG AGENT_SANDBOX_STANDIN AGENT_SANDBOX_PLAIN; do
    [ -z "${!v:-}" ] || env+=("--setenv=$v=${!v}")
  done
  unit="agent-sandbox-$kind-$$-$RANDOM.service"
  # No NoNewPrivileges here: pasta gives most of its rights away, and under that property the program that it starts gets
  # none back, so bubblewrap could make no room. bubblewrap itself sets it, for all that runs in the room.
  # OOMPolicy=continue: one process that is ended at the ceiling must not end the whole session. The Assert is a
  # second look; systemd-run answers 0 when it fails, which is why look() comes first.
  env+=(--slice="$SANDBOX_SLICE" -p OOMPolicy=continue -p LimitCORE=0 -p UMask=0077)
  [ "$PLAIN" = 1 ] || env+=(-p "AssertPathIsMountPoint=$BOX")
  if [ -t 0 ] && [ -t 1 ]; then io=(--pty); fi
  pass=("${pass[@]//\$/\$\$}")   # systemd fills in $NAME in a command it starts; $$ is its word for one $
  run=(systemd-run --user --quiet --wait --collect --unit="$unit" "${io[@]}" "${env[@]}" -- /usr/bin/env bash "$SELF" "${pass[@]}")
  [ "${io[0]}" = --pipe ] || exec "${run[@]}"
  # Without a terminal a signal to this script must reach the unit, which is no child of it.
  trap 'ended=130' INT
  trap 'ended=143' TERM
  trap 'ended=129' HUP
  "${run[@]}" <&0 &
  pid=$!
  while :; do
    rc=0
    wait "$pid" || rc=$?   # a signal ends the wait, not the unit
    kill -0 "$pid" 2>/dev/null || break
    # The unit may not be there yet: then ask again.
    while [ "$ended" != 0 ] && kill -0 "$pid" 2>/dev/null && ! systemctl --user stop "$unit" 2>/dev/null; do sleep 0.2; done
  done
  # systemd-run answers 0 for a unit that was stopped. After a signal this script never does.
  [ "$ended" = 0 ] || rc="$ended"
  exit "$rc"
}

# ---- step 2: in the unit ---------------------------------------------------------------------------
ARGS=() SHOWN=" " ROOM_PATH=""
shown() {  # does the room have this path already?
  local d="$1"
  while [ "$d" != / ]; do
    case "$SHOWN" in *" $d "*) return 0 ;; esac
    d="$(dirname "$d")"
  done
  return 1
}
bind_ro() {  # bind_ro <path>: read-only at its own path; never a folder that would open the home or the sandbox
  local p="$1" keep
  for keep in "$HOME" "$SHARE" "$BOX"; do
    case "$keep/" in "$p"/*) refuse "$(short "$p") holds the home or the sandbox: it is not shown inside" ;; esac
  done
  case "$p/" in "$SHARE"/*|"$BOX"/*|//) refuse "$(short "$p") belongs to the sandbox itself: it is not shown inside" ;; esac
  if shown "$p"; then return 0; fi
  ARGS+=(--ro-bind "$p" "$p")
  SHOWN+="$p "
}
link() {  # link <target> <path>
  if shown "$2"; then return 0; fi
  ARGS+=(--symlink "$1" "$2")
  SHOWN+="$2 "
}
program() {  # program <path>: the narrowest thing that makes it run
  local path="$1" real what rest py pyreal pyhome
  real="$(readlink -f "$path")" && [ -f "$real" ] || { warn "$(short "$path") is on the list of programs and is not there"; return 0; }
  case "$real" in
    /usr/*) what="" ;;
    */lib/node_modules/*)   # an npm package: its own folder
      rest="${real#*/lib/node_modules/}"
      what="${real%%/lib/node_modules/*}/lib/node_modules/${rest%%/*}"
      case "$rest" in @*/*/*) rest="${rest#*/}"; what="$what/${rest%%/*}" ;; esac ;;
    */uv/tools/*/*)         # a uv tool: its folder, and its Python's, reached through a link that names no patch version
      rest="${real#*/uv/tools/}"
      what="${real%%/uv/tools/*}/uv/tools/${rest%%/*}"
      if py="$(readlink "$what/bin/python")" && pyreal="$(readlink -f "$what/bin/python")"; then
        case "$pyreal" in
          /usr/*) ;;
          */bin/*)
            pyhome="${pyreal%/bin/*}"
            bind_ro "$pyhome"
            if [ "${py%/bin/*}" != "$pyhome" ] && [ -L "${py%/bin/*}" ]; then link "$pyhome" "${py%/bin/*}"; fi ;;
        esac
      fi ;;
    *) what="$real" ;;
  esac
  [ -z "$what" ] || bind_ro "$what"
  [ "$path" = "$real" ] || link "$real" "$path"
  case ":$ROOM_PATH" in *":$(dirname "$path"):"*) ;; *) ROOM_PATH+="$(dirname "$path"):" ;; esac
}

addresses_to_close() {  # each address of this computer, but for the loopback that the room has one of itself
  local dev
  ip -o addr show | awk '{ sub(/\/.*/, "", $4); if ($4 !~ /^127\./ && $4 != "::1") print $4 }'
  # A bridge of this computer (Docker's, a virtual machine's) leads to services that run on it.
  while IFS= read -r dev; do
    [ -z "$dev" ] || ip route show dev "$dev" proto kernel | awk '{ print $1 }'
  done < <(ip -o link show type bridge | awk -F': ' '{ print $2 }')
  # On WSL the gateway is the Windows side of this same computer.
  if grep -qi microsoft /proc/version; then ip route show default | awk '$2 == "via" { print $3 }'; fi
}

in_unit() {  # in_unit <agent|node> <cwd> [--socket P | --show P]... -- <command>...
  local kind="$1" cwd="$2" group folder t name line f rc=0
  local -a v4=()
  shift 2
  # Again, from the kernel this time: what the outside looked at may have changed.
  group="$(sandbox_cgroup)" || refuse "this unit is not in $SANDBOX_SLICE"
  sandbox_memory_max >/dev/null || refuse "$SANDBOX_SLICE has no memory ceiling"
  [ "$PLAIN" = 1 ] || mounted || refuse "$(short "$BOX") is not the mounted disk image"
  folder="$BOX/$kind"
  [ -d "$folder" ] && [ ! -L "$folder" ] || refuse "$(short "$folder") is not there"

  # This unit's own files: outside both folders, because what runs inside could put a link in their place, and
  # the next start would follow it. A folder whose holder is gone is swept.
  mkdir -p "$BOX/.tmp"   # the unit's umask is 0077, or the caller's: so say it
  chmod 0700 "$BOX/.tmp"
  exec 7>"$BOX/.tmp/lock"
  flock 7
  for f in "$BOX"/.tmp/*.held; do
    [ -e "$f" ] || continue
    if flock -n "$f" true; then
      line="${f%.held}"
      if [ -d "$line" ]; then chmod -R u+rwX "$line"; rm -rf "${line:?}"; fi
      rm -f "${f:?}"
    fi
  done
  t="$(mktemp -d "$BOX/.tmp/$kind.XXXXXXXX")"
  exec 8>"$t.held"
  flock 8
  exec 7>&-
  mkdir "$t/tmp" "$t/var-tmp"
  addresses_to_close | sort -u >"$t/close"
  name="$(id -un)"
  # No line of the real passwd: its fifth field may hold the person's name.
  printf '%s:x:%s:%s::%s:/bin/bash\nnobody:x:65534:65534::/:/usr/sbin/nologin\n' "$name" "$(id -u)" "$(id -g)" "$folder" >"$t/passwd"
  printf '%s:x:%s:\nnogroup:x:65534:\n' "$(id -gn)" "$(id -g)" >"$t/group"
  printf 'nameserver %s\n' "$DNS" >"$t/resolv.conf"
  printf '127.0.0.1 localhost\n::1 localhost\n' >"$t/hosts"
  printf 'passwd: files\ngroup: files\nhosts: files dns\n' >"$t/nsswitch.conf"

  ARGS=(--unshare-user --unshare-pid --unshare-ipc --unshare-uts --hostname agent-sandbox
        --uid "$(id -u)" --gid "$(id -g)" --die-with-parent --ro-bind /usr /usr)
  for f in bin sbin lib lib64 lib32 libx32; do
    if [ -L "/$f" ]; then ARGS+=(--symlink "$(readlink "/$f")" "/$f"); elif [ -d "/$f" ]; then ARGS+=(--ro-bind "/$f" "/$f"); fi
  done
  [ ! -d /usr/lib/wsl ] || ARGS+=(--tmpfs /usr/lib/wsl)
  for f in ssl pki ca-certificates crypto-policies alternatives ld.so.cache ld.so.conf ld.so.conf.d localtime os-release services protocols; do
    ARGS+=(--ro-bind-try "/etc/$f" "/etc/$f")
  done
  for f in passwd group resolv.conf hosts nsswitch.conf; do ARGS+=(--ro-bind "$t/$f" "/etc/$f"); done
  # Of the slice's folder the ceiling alone, read-only: this user may write there, and could lift it.
  ARGS+=(--proc /proc --dev /dev --size $((256 * 1048576)) --tmpfs /dev/shm
         --bind "$t/tmp" /tmp --bind "$t/var-tmp" /var/tmp --bind "$folder" "$folder"
         --ro-bind "/sys/fs/cgroup$group/memory.max" "/sys/fs/cgroup$group/memory.max")
  SHOWN+="/usr $folder "

  while [ "$1" != -- ]; do
    case "$1" in
      --socket) [ -S "$2" ] || refuse "no socket at $2"; bind_ro "$2" ;;
      --show)
        [ -e "$2" ] || refuse "nothing at $2"
        line="$(readlink -f "$2")"
        bind_ro "$line"
        [ "$line" = "$2" ] || link "$line" "$2" ;;
    esac
    shift 2
  done
  shift
  if [ -f "$SHARE/programs" ]; then
    while IFS= read -r line; do [[ "$line" != /* ]] || program "$line"; done <"$SHARE/programs"
  fi
  if [ "$kind" = node ]; then   # an older name of the node's folder stays good inside
    for f in "$HOME"/.[!.]* "$HOME"/*; do
      [ -L "$f" ] || continue
      line="$(readlink -f "$f")" || continue
      case "$line/" in "$folder"/*) link "$line" "$f" ;; esac
    done
  fi
  case "$cwd/" in "$folder"/*) ;; *) cwd="$folder" ;; esac
  ARGS+=(--chdir "$cwd" --clearenv --setenv HOME "$folder" --setenv USER "$name" --setenv LOGNAME "$name"
         --setenv SHELL /bin/bash --setenv PATH "$ROOM_PATH/usr/local/bin:/usr/bin:/bin"
         --setenv LANG "${LANG:-C.UTF-8}" --setenv TERM "${TERM:-dumb}" --setenv DISABLE_AUTOUPDATER 1
         --remount-ro /dev --remount-ro /)
  printf '%s\0' "${ARGS[@]}" >"$t/args"

  # -T and -U are `auto` when they are not given, and that opens this computer's own ports inside. The gateway's
  # address leads to this computer unless --no-map-gw says otherwise.
  # On a computer with no way out over IPv6 pasta would say so at every start: then it is not asked for one.
  [ -n "$(ip -6 route show default 2>/dev/null)" ] || v4=(--ipv4-only)
  pasta --config-net --foreground --quiet --no-map-gw -t none -u none -T none -U none --dns-forward "$DNS" "${v4[@]}" \
    -- /usr/bin/env bash "$SELF" _net "$t" "$@" 8>&- || rc=$?
  chmod -R u+rwX "$t"
  rm -rf "${t:?}" "${t:?}.held"
  exit "$rc"
}

# ---- step 3: in the network namespace ----------------------------------------------------------------
in_net() {  # in_net <folder of this unit> <command>...
  local t="$1" to at v dev out oif
  shift
  dev="$(ip -o link show | awk -F'[:@] *' '$2 != "lo" && !n++ { print $2 }')"
  [ -n "$dev" ] || refuse "the sandbox got no network: nothing was started"
  while IFS= read -r to; do
    [ -n "$to" ] || continue
    at="${to%/*}" v=-4
    case "$to" in *:*) v=-6 ;; esac
    # The address becomes the namespace's own, so that nothing sent to it leaves. A rule that prohibits it is not enough:
    # for a socket that is bound to the device (no right is needed for that) IPv4 sends the packet all the same.
    if [[ "$(ip "$v" route get "$at" oif "$dev" 2>/dev/null)" != local* ]]; then
      if ! ip "$v" route replace local "$to" dev "$dev" table local 2>/dev/null; then :; fi   # the look decides
    fi
    for oif in "" "$dev"; do
      if out="$(ip "$v" route get "$at" ${oif:+oif "$oif"} 2>/dev/null)"; then [[ "$out" != local* ]] || continue
      elif [ "$v" = -6 ]; then continue; fi   # no way at all: the namespace has no IPv6
      refuse "an address of this computer cannot be closed for the sandbox: nothing was started"
    done
  done <"$t/close"
  # bubblewrap makes a user namespace of its own, which has no right over this network: the closing cannot be undone.
  exec bwrap --args 9 -- "$@" 9<"$t/args"
}

# ---- setup -------------------------------------------------------------------------------------------
slice_text() {
  printf '%s\n' '# Written by sandbox.sh setup --apply (ADR-0012). The ceilings hold for everything in the sandbox together.' \
    '[Unit]' 'Description=The sandbox for agents: what everything in it may take together' '' \
    '[Slice]' "MemoryMax=$1G" 'MemorySwapMax=0' 'CPUWeight=50' 'TasksMax=4096'
}
parent_text() {
  printf '%s\n' '# Written by sandbox.sh setup --apply (ADR-0012). systemd puts agent-sandbox.slice below this slice, and a' \
    '# weight counts only beside its neighbours: here the sandbox gets half a share against the rest of this user.' \
    '[Unit]' 'Description=The parent of agent-sandbox.slice' '' '[Slice]' 'CPUWeight=50'
}
mount_text() {
  printf '%s\n' '# Written by sandbox.sh setup --apply (ADR-0012). Root installs it once; it mounts the image at every start.' \
    '[Unit]' 'Description=The disk of the sandbox for agents' '' \
    '[Mount]' "What=$IMAGE" "Where=$BOX" 'Type=ext4' 'Options=loop,nosuid,nodev,discard,noatime' '' \
    '[Install]' 'WantedBy=multi-user.target'
}
mount_name() { systemd-escape --path --suffix=mount "$BOX"; }
package_line() {
  local ids
  ids=" $(sed -nE 's/^(ID|ID_LIKE)="?([^"]*)"?$/\2/p' /etc/os-release | tr '\n' ' ')"
  case "$ids" in
    *" debian "*|*" ubuntu "*) echo "sudo apt-get install $*" ;;
    *" fedora "*|*" rhel "*|*" centos "*) echo "sudo dnf install $*" ;;
    *" arch "*) echo "sudo pacman -S $*" ;;
    *suse*) echo "sudo zypper install $*" ;;
    *" alpine "*) echo "sudo apk add $*" ;;
    *) echo "install from your distribution's packages: $*" ;;
  esac
}
APPLY=0 CHANGED=0
put() {  # put <file> <text>: by a rename, and only when it differs
  if [ -f "$1" ] && [ "$(command cat "$1")" = "$2" ]; then echo "  is there: $(short "$1")"; return 0; fi
  if [ "$APPLY" = 0 ]; then echo "  would write $(short "$1")"; return 0; fi
  mkdir -p "$(dirname "$1")"
  printf '%s\n' "$2" >"$1.new"
  mv "$1.new" "$1"
  CHANGED=1
  echo "  wrote $(short "$1")"
}
make_image() {  # make_image <GB>
  local seed
  mkdir -p "$SHARE"
  chmod 0700 "$SHARE"
  seed="$(mktemp -d "$SHARE/seed.XXXXXX")"
  mkdir -m 0700 "$seed/agent" "$seed/node"
  rm -f "${IMAGE:?}.new"
  truncate -s "${1}G" "$IMAGE.new"
  chmod 0600 "$IMAGE.new"
  # A small journal, written when it is needed: with the defaults the empty image takes 100 times as much.
  mkfs.ext4 -q -F -m 0 -J size=64 -E "root_owner=$(id -u):$(id -g),lazy_itable_init=1,lazy_journal_init=1" -d "$seed" "$IMAGE.new"
  rm -rf "${seed:?}"
  mv "$IMAGE.new" "$IMAGE"
  echo "  made $(short "$IMAGE"), at most $1 GB, taking $(du -m "$IMAGE" | cut -f1) MB now"
}
program_list() {  # what is on the list already, and what of PROGRAMS lies outside /usr
  local p
  if [ -f "$SHARE/programs" ]; then sed -n '/^\//p' "$SHARE/programs"; fi
  for p in "${PROGRAMS[@]}"; do
    p="$(command -v "$p")" || continue
    case "$p" in /usr/*|/bin/*|/sbin/*|"$BOX"/*) ;; /*) printf '%s\n' "$p" ;; esac
  done
}

setup() {
  local disk="" memory="" free_gb was unit p packages="" programs installed=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --apply) APPLY=1 ;;
      --disk-gb) disk="${2:-}"; [[ "$disk" =~ ^[1-9][0-9]{0,5}$ ]] || die "--disk-gb needs a whole number"; shift ;;
      --memory-gb) memory="${2:-}"; [[ "$memory" =~ ^[1-9][0-9]{0,5}$ ]] || die "--memory-gb needs a whole number"; shift ;;
      *) warn "unknown argument: $1"; usage ;;
    esac
    shift
  done
  [ -z "$disk" ] || [ "$disk" -le "$MAX_DISK_GB" ] || refuse "the disk's share is at most $MAX_DISK_GB GB"
  [ -z "$memory" ] || [ "$memory" -le "$MAX_MEMORY_GB" ] || refuse "the memory's share is at most $MAX_MEMORY_GB GB"
  need systemctl systemd-escape findmnt df awk sed truncate mkfs.ext4

  # A smaller number that was chosen before stays until another one is typed.
  if [ -z "$memory" ] && [ -f "$UNITS/$SANDBOX_SLICE" ]; then
    was="$(sed -n 's/^MemoryMax=\([1-9][0-9]*\)G$/\1/p' "$UNITS/$SANDBOX_SLICE")"
    if [ -n "$was" ] && [ "$was" -lt "$MAX_MEMORY_GB" ]; then memory="$was"; fi
  fi
  memory="${memory:-$MAX_MEMORY_GB}"
  [ "$memory" -ge "$MAX_MEMORY_GB" ] || warn "a node needs $MAX_MEMORY_GB GB: with $memory GB this computer can hold an agent and cannot join as a node"
  for p in "$UNITS/$SANDBOX_SLICE" "$UNITS/agent.slice"; do
    [ ! -e "$p" ] || grep -q '^# Written by sandbox.sh setup' "$p" || refuse "$(short "$p") is there and is not from this script: it is not overwritten"
  done
  # Decided before the first file is written, so that a full disk leaves nothing behind.
  if [ ! -e "$IMAGE" ]; then
    free_gb="$(df -Pk "$HOME" | awk 'NR == 2 { print int($4 / 1048576) }')"
    p=$(( free_gb - KEEP_FREE_GB ))
    [ "$p" -le "$MAX_DISK_GB" ] || p="$MAX_DISK_GB"
    [ -z "$disk" ] || [ "$disk" -ge "$p" ] || p="$disk"
    [ "$p" -ge "$MIN_DISK_GB" ] || refuse "the disk has $free_gb GB free, and $KEEP_FREE_GB GB stay free: that leaves less than $MIN_DISK_GB GB for the sandbox"
  fi

  echo "the share: at most $memory GB of memory, no swap, every core"
  put "$UNITS/$SANDBOX_SLICE" "$(slice_text "$memory")"
  [ "$SANDBOX_SLICE" != agent-sandbox.slice ] || put "$UNITS/agent.slice" "$(parent_text)"
  if [ "$CHANGED" = 1 ]; then systemctl --user daemon-reload; echo "  loaded it: systemctl --user daemon-reload"; fi

  echo "the disk:"
  if [ -e "$IMAGE" ]; then
    was=$(( $(stat -c %s "$IMAGE") / GIB ))
    echo "  is there: $(short "$IMAGE"), at most $was GB"
    [ -z "$disk" ] || [ "$disk" = "$was" ] || warn "the image keeps its $was GB: another size needs remove first"
  elif [ "$APPLY" = 0 ]; then echo "  would make $(short "$IMAGE"), at most $p GB, taking only what is used"
  else make_image "$p"; fi
  if [ ! -d "$BOX" ]; then
    # Not writable, so that nothing lands on the plain disk while the image is not mounted.
    if [ "$APPLY" = 1 ]; then mkdir -m 0500 "$BOX"; echo "  made $(short "$BOX"), the place where it is mounted"
    else echo "  would make $(short "$BOX")"; fi
  fi
  unit="$(mount_name)"
  put "$SHARE/$unit" "$(mount_text)"

  echo "the programs that the sandbox sees, read-only (one path per line; you may add one):"
  programs="$(program_list | sort -u)"
  while IFS= read -r p; do [ -z "$p" ] || echo "    $(short "$p")"; done <<<"$programs"
  put "$SHARE/programs" "$programs"

  has pasta || packages+=" passt"
  has bwrap || packages+=" bubblewrap"
  has ip || packages+=" iproute2"
  if [ "$(command cat "/etc/systemd/system/$unit" 2>/dev/null)" != "$(mount_text)" ] || ! mounted; then installed=0; fi
  if [ -n "$packages" ] || [ "$installed" = 0 ]; then
    echo "these need root. Read them, then type them yourself:"
    # shellcheck disable=SC2086  # one word for each package
    [ -z "$packages" ] || echo "  $(package_line $packages)"
    if [ "$installed" = 0 ]; then
      echo "  sudo install -m 0644 '$SHARE/$unit' /etc/systemd/system/"
      echo "  sudo systemctl daemon-reload"
      echo "  sudo systemctl enable --now '$unit'"
    fi
  fi
  if [ "$APPLY" = 0 ]; then echo "nothing was changed. With --apply it does what is written above, but for root's lines."
  else echo "then look: factory/bin/sandbox.sh status"; fi
}

# ---- status --------------------------------------------------------------------------------------------
outside_connections() {  # each file outside the sandbox where Claude Code holds a connection called `tank`
  local f p
  local -a files=("$HOME/.claude.json" "$HOME"/.claude*/.claude.json)
  [ -z "${CLAUDE_CONFIG_DIR:-}" ] || files+=("$CLAUDE_CONFIG_DIR/.claude.json")
  for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    if ! jq -e 'type == "object"' "$f" >/dev/null 2>&1; then warn "cannot read $(short "$f")"; continue; fi
    if jq -e '[.mcpServers, (.projects | objects | .[] | objects | .mcpServers)] | any(type == "object" and has("tank"))' "$f" >/dev/null; then
      printf '%s\n' "$f"
    fi
    while IFS= read -r p; do
      case "$p/" in "$BOX"/*) continue ;; esac
      [ -f "$p/.mcp.json" ] || continue
      if jq -e '.mcpServers | type == "object" and has("tank")' "$p/.mcp.json" >/dev/null 2>&1; then printf '%s\n' "$p/.mcp.json"; fi
    done < <(jq -r '.projects | objects | keys[]' "$f")
  done
}

status() {
  local json=0 missing outside="" full warnings="" l
  while [ $# -gt 0 ]; do
    case "$1" in --json) json=1 ;; *) warn "unknown argument: $1"; usage ;; esac
    shift
  done
  missing="$(look)"
  if has jq; then outside="$(outside_connections | sort -u)"; fi
  full="$(df -P "$HOME" | awk 'NR == 2 { sub(/%/, "", $5); print $5 }')"
  if [[ "$full" =~ ^[0-9]+$ ]] && [ "$full" -gt 80 ]; then
    warnings="the computer's disk is $full percent full, and the sandbox may still grow"
  fi
  if [ "$json" = 1 ]; then
    need jq
    jq -n --arg m "$missing" --arg o "$outside" --arg w "$warnings" 'def l: split("\n") | map(select(. != ""));
      {ready: ($m == ""), missing: ($m | l), outside: ($o | l), warnings: ($w | l)}'
  else
    while IFS= read -r l; do [ -z "$l" ] || echo "missing: $l"; done <<<"$missing"
    while IFS= read -r l; do
      [ -z "$l" ] || echo "outside: $(short "$l") holds a connection called tank. What uses it is in the tank from outside the sandbox: take it out there"
    done <<<"$outside"
    [ -z "$warnings" ] || echo "warning: $warnings"
    if [ -z "$missing" ]; then echo ready; else echo "not ready: sandbox.sh setup says what to do"; fi
  fi
  [ -z "$missing" ] || exit 2
}

# ---- attach ----------------------------------------------------------------------------------------------
attach() {
  local url="" folder="$BOX/agent" jq_real
  [ $# = 0 ] || die "attach takes no argument: the link comes on standard input, or it would show in the list of processes"
  need jq bwrap findmnt
  [ "$PLAIN" = 1 ] || mounted || refuse "$(short "$BOX") is not the mounted disk image. See: sandbox.sh setup"
  [ -d "$folder" ] && [ ! -L "$folder" ] || refuse "$(short "$folder") is not there"
  if [ -t 0 ]; then
    printf 'Paste the link of your agent and press Enter (it is not shown): ' >&2
    IFS= read -rs url || die "no link came"
    echo >&2
  else
    IFS= read -r url || [ -n "$url" ] || die "no link came on standard input"
  fi
  [[ "$url" =~ ^https://[^[:space:]\"\\]+$ ]] && [ "${#url}" -le 2048 ] || refuse "this is no https:// link: nothing was written"
  jq_real="$(readlink -f "$(command -v jq)")"
  # In a room, because the agent owns the folder and could have put a link in the file's place.
  # shellcheck disable=SC2016  # the room's own shell reads these
  printf '%s' "$url" | bwrap --unshare-all --die-with-parent --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib \
    --symlink usr/lib64 /lib64 --ro-bind "$jq_real" /jq --proc /proc --dev /dev --bind "$folder" /home --chdir /home \
    --clearenv --setenv PATH /usr/bin --remount-ro / -- /usr/bin/bash -c '
      set -euo pipefail
      umask 077
      f=.claude.json
      if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then echo "sandbox: the settings file is no plain file" >&2; exit 1; fi
      new="$(mktemp .claude.json.XXXXXX)"
      trap '\''rm -f "$new"'\'' EXIT
      old="$f"
      if [ ! -s "$f" ]; then echo "{}" >"$new"; old="$new"; fi
      out="$(/jq --rawfile url /dev/stdin '\''.mcpServers.tank = {type: "http", url: $url, headers: {"x-tank-sandbox": "1"}}'\'' "$old" 2>/dev/null)"
      printf "%s\n" "$out" >"$new"
      mv "$new" "$f"
    ' || die "the settings of the agent's folder were not changed"
  echo "written: the connection called tank, in $(short "$folder")/.claude.json. Start your agent with: sandbox.sh enter"
}

# ---- remove ------------------------------------------------------------------------------------------------
remove() {
  local unit answer=""
  [ $# = 0 ] || usage
  need findmnt systemctl systemd-escape
  unit="$(mount_name)"
  if findmnt -n -M "$BOX" >/dev/null 2>&1 || [ -e "/etc/systemd/system/$unit" ]; then
    echo "The sandbox's disk is still installed, so nothing was deleted. End what runs in it. These need root; type them yourself:"
    echo "  sudo systemctl disable --now '$unit'"
    echo "  sudo rm '/etc/systemd/system/$unit'"
    echo "  sudo systemctl daemon-reload"
    echo "Then call remove again."
    exit 2
  fi
  echo "This deletes the sandbox and all that lies in it: the agent's folder, the node's folder and their logins."
  printf 'Type "remove" to go on: '
  IFS= read -r answer || answer=""
  echo
  [ "$answer" = remove ] || refuse "nothing was deleted"
  rm -f "${IMAGE:?}" "${IMAGE:?}.new" "${SHARE:?}/programs" "${SHARE:?}/${unit:?}" "${UNITS:?}/${SANDBOX_SLICE:?}"
  if [ -f "$UNITS/agent.slice" ] && [ "$(command cat "$UNITS/agent.slice")" = "$(parent_text)" ]; then rm "${UNITS:?}/agent.slice"; fi
  if [ -d "$SHARE" ]; then rmdir "$SHARE" || warn "$(short "$SHARE") holds something else: it stays"; fi
  if [ -d "$BOX" ]; then rmdir "$BOX" || warn "$(short "$BOX") is not empty: it stays"; fi
  systemctl --user daemon-reload
  echo "removed"
}

verb="${1:-}"
[ -n "$verb" ] || usage
shift
case "$verb" in
  setup) setup "$@" ;;
  status) status "$@" ;;
  enter) start agent "$@" ;;
  node) start node "$@" ;;
  attach) attach "$@" ;;
  remove) remove "$@" ;;
  _unit) in_unit "$@" ;;
  _net) in_net "$@" ;;
  *) usage ;;
esac
