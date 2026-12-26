# shellcheck shell=bash
# adlc-pin — where post-merge.sh, janitor.sh and mirror.sh get adlc from. Sourced, never executed.
#
# These three run on GitHub with a token that may write, so they start one adlc only: the packages that
# factory/adlc/package-lock.json names, each with its hash. `npm ci` compares every hash and fails on a
# difference; --ignore-scripts runs no package's install script. Nothing is asked of a bare `npx`,
# which takes whatever the registry answers. To move to a new adlc: change factory/adlc/package.json,
# run `npm install --package-lock-only --ignore-scripts` there, and read the lockfile's diff.
#
#   adlc_pinned <dir>   sets the array ADLC, and exports FACTORY_ADLC so that a script started from here
#                       (the janitor's mirror) uses the same one. FACTORY_ADLC, when it is set already,
#                       is taken as it is. Otherwise adlc is installed into <dir>/adlc, a folder of the
#                       caller's own that its trap removes. Dies when it cannot install.
adlc_pinned() {
  local dir="$1/adlc" lock="$FACTORY_ROOT/factory/adlc" bare
  if [ -z "${FACTORY_ADLC:-}" ]; then
    need npm jq
    [[ "$dir" != *[[:space:]]* ]] || die "adlc is not started: the folder for it has a blank in its path"
    # npm compares no hash for an entry that has none, nor for one that is a local file or a git address,
    # so a lockfile that holds such an entry is refused here.
    bare="$(jq -r '[.packages | to_entries[] | select(.key != "")
      | select(((.value.integrity // "") | startswith("sha512-") | not)
               or ((.value.resolved // "") | startswith("https://registry.npmjs.org/") | not)) | .key] | join(" ")' \
      "$lock/package-lock.json")" || die "adlc is not started: cannot read factory/adlc/package-lock.json"
    [ -z "$bare" ] || die "adlc is not started: factory/adlc/package-lock.json has no sha512, or another source than the npm registry, for $bare"
    mkdir "$dir"
    command cp "$lock/package.json" "$lock/package-lock.json" "$dir/"
    (cd "$dir" && npm ci --ignore-scripts --no-audit --no-fund) >"$dir/npm.log" 2>&1 ||
      die "adlc is not started: npm ci from factory/adlc/package-lock.json failed: $(grep -m1 -E 'EINTEGRITY|npm (error|ERR!) code' "$dir/npm.log" || tail -n1 "$dir/npm.log")"
    [ -x "$dir/node_modules/.bin/adlc" ] || die "adlc is not started: the lockfile brought no program adlc"
    export FACTORY_ADLC="$dir/node_modules/.bin/adlc"
  fi
  # shellcheck disable=SC2034  # the caller uses it
  read -r -a ADLC <<<"$FACTORY_ADLC"
}
