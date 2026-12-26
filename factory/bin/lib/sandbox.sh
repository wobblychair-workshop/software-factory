# shellcheck shell=bash
# The sandbox of this computer (ADR-0012), as the other scripts see it. Sourced, never executed, after
# lib/common.sh. factory/bin/sandbox.sh builds the sandbox; the functions here only look.
#
#   sandbox_cgroup            the slice's folder below /sys/fs/cgroup, when this process runs in the slice; else 1
#   sandbox_memory_max        the slice's ceiling in bytes; 1 when this process is outside, or there is no ceiling
#   sandbox_on_image <path>   does <path> lie on the sandbox's disk image?
#   sandbox_standin <clone> [remote...]
#                             the tests' way in: FACTORY_SANDBOX_STANDIN=1, and every address of `origin` and of
#                             each remote named, to fetch and to push, is a folder of this computer
#   sandbox_gate <clone> <home> <factory-home> [remote...]
#                             return, or end with exit 2 and one line that names `sandbox.sh setup`
#
# The stand-in stops a mistake and not a person: whoever sets it with a clone of GitHub is refused all the same.
# FACTORY_PROBE_ROOT (tests only) is prefixed to the paths under /proc and /sys, as in lib/probe.sh.

SANDBOX_SLICE=agent-sandbox.slice   # not from the environment; sandbox.sh sets another one for its own trials

sandbox_cgroup() {
  local root="${FACTORY_PROBE_ROOT:-}" line path
  [ -r "$root/proc/self/cgroup" ] || return 1
  while IFS= read -r line; do
    case "$line" in
      0::*"/$SANDBOX_SLICE/"*)
        path="${line#0::}"
        printf '%s/%s\n' "${path%%"/$SANDBOX_SLICE/"*}" "$SANDBOX_SLICE"
        return 0 ;;
    esac
  done <"$root/proc/self/cgroup"
  return 1
}

sandbox_memory_max() {
  local root="${FACTORY_PROBE_ROOT:-}" group max=""
  group="$(sandbox_cgroup)" || return 1
  [ -r "$root/sys/fs/cgroup$group/memory.max" ] || return 1
  read -r max <"$root/sys/fs/cgroup$group/memory.max" || return 1
  [[ "$max" =~ ^[1-9][0-9]*$ ]] || return 1   # "max" is the kernel's word for no ceiling
  printf '%s\n' "$max"
}

sandbox_on_image() {
  local path="$1" source fstype options
  command -v findmnt >/dev/null || return 1
  # findmnt has no answer for a path that is not there yet (FACTORY_HOME before the first join): ask for its parent.
  while [ ! -e "$path" ] && [ ! -L "$path" ] && [ "$path" != / ]; do path="$(dirname "$path")"; done
  read -r source fstype options < <(findmnt -n -T "$path" -o SOURCE,FSTYPE,OPTIONS 2>/dev/null) || return 1
  [[ "$source" == /dev/loop* && "$fstype" = ext4 && ",$options," == *,nosuid,* ]]
}

sandbox_standin() {
  local clone="$1" remote urls url
  shift
  [ "${FACTORY_SANDBOX_STANDIN:-}" = 1 ] || return 1
  for remote in origin "$@"; do
    # get-url applies insteadOf, so this is where a fetch or a push really goes.
    urls="$(git -C "$clone" remote get-url --all "$remote" 2>/dev/null \
            && git -C "$clone" remote get-url --push --all "$remote" 2>/dev/null)" || return 1
    while IFS= read -r url; do
      url="${url#file://}"
      [[ "$url" == /* ]] && [ -d "$url" ] || return 1
    done <<<"$urls"
  done
}

sandbox_gate() {
  local clone="$1" home="$2" factory_home="$3" why=""
  shift 3
  if sandbox_standin "$clone" "$@"; then return 0; fi
  if ! sandbox_cgroup >/dev/null; then why="this process is not in $SANDBOX_SLICE"
  elif ! sandbox_memory_max >/dev/null; then why="$SANDBOX_SLICE has no memory ceiling"
  elif ! sandbox_on_image "$home"; then why="the home does not lie on the sandbox's disk"
  elif ! sandbox_on_image "$factory_home"; then why="FACTORY_HOME does not lie on the sandbox's disk"
  else return 0; fi
  refuse "outside the sandbox ($why): nothing is claimed, joined or pushed here. Make the sandbox with factory/bin/sandbox.sh setup, then start this through factory/bin/sandbox.sh node"
}
