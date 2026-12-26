#!/usr/bin/env bash
# The adlc that post-merge.sh, janitor.sh and mirror.sh start comes from factory/adlc/package-lock.json
# (factory/bin/lib/adlc-pin.sh). Real npm, no network: a registry on this
# computer answers with a tarball of the case.
# What must hold: the package whose hash is the lockfile's starts; one with another hash, or a lockfile
# without a hash, does not; no install script runs; the janitor hands its adlc on to the mirror.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tests/fakes/lib.sh
. tests/fakes/lib.sh

pin_setup() {  # a factory root of its own whose lockfile names a made-up adlc that leaves a mark when it starts
  fakegh_setup
  unset FACTORY_ADLC
  check "npm and node are on PATH" eval 'command -v npm >/dev/null && command -v node >/dev/null' || return 1
  export npm_config_update_notifier=false npm_config_userconfig="$WORLD/npmrc" npm_config_cache="$WORLD/npm-cache"
  export npm_config_fetch_retries=0 ADLC_STARTED="$WORLD/started" ADLC_INSTALLED="$WORLD/installed"
  # The registry: it answers every address with the tarball that lies there now.
  node -e '
    const s = require("http").createServer((q, r) => r.end(require("fs").readFileSync(process.argv[1])));
    s.listen(0, "127.0.0.1", () => require("fs").writeFileSync(process.argv[2], String(s.address().port)));' \
    "$WORLD/adlc.tgz" "$WORLD/port" &
  # shellcheck disable=SC2064  # expand now: both are per case
  trap "kill $!; rm -rf '$WORLD'" EXIT
  local i
  for i in {1..100}; do [ "$i" = 100 ] || [ -s "$WORLD/port" ] || sleep 0.05; done
  npm_config_registry="http://127.0.0.1:$(command cat "$WORLD/port")/"; export npm_config_registry
  R="$WORLD/root"
  factory_root "$R" someone
  mkdir -p "$R/factory/adlc"
  tarball one
  jq -n '{name: "factory-adlc", private: true, dependencies: {"@adlc/cli": "1.12.0"}}' >"$R/factory/adlc/package.json"
  jq -n --arg i "sha512-$(node -e 'process.stdout.write(require("crypto").createHash("sha512").update(require("fs").readFileSync(process.argv[1])).digest("base64"))' "$WORLD/adlc.tgz")" '
    {name: "factory-adlc", lockfileVersion: 3, requires: true, packages: {
      "": {name: "factory-adlc", dependencies: {"@adlc/cli": "1.12.0"}},
      "node_modules/@adlc/cli": {version: "1.12.0", resolved: "https://registry.npmjs.org/@adlc/cli/-/cli-1.12.0.tgz",
                                 integrity: $i, hasInstallScript: true, bin: {adlc: "adlc.sh"}}}}' >"$R/factory/adlc/package-lock.json"
}
tarball() {  # tarball <word>: write $WORLD/adlc.tgz, whose bytes depend on <word>
  mkdir -p "$WORLD/package"
  printf '%s\n' '{"name": "@adlc/cli", "version": "1.12.0", "bin": {"adlc": "adlc.sh"}, "scripts": {"install": "touch \"$ADLC_INSTALLED\""}}' >"$WORLD/package/package.json"
  printf '%s\n' '#!/usr/bin/env bash' "# $1" 'echo "$*" >>"$ADLC_STARTED"' 'echo "[]"' >"$WORLD/package/adlc.sh"
  chmod +x "$WORLD/package/adlc.sh"
  tar -C "$WORLD" -czf "$WORLD/adlc.tgz" package
}
pinned() {  # call adlc_pinned as a script does and start what it gives; sets RC, OUT, ERR
  RC=0
  rm -rf "$WORLD/work"; mkdir "$WORLD/work"
  # shellcheck disable=SC2034  # OUT is read inside the eval strings passed to check
  OUT="$(bash -c 'set -euo pipefail; PROG=t; . "$1/factory/bin/lib/common.sh"; . "$1/factory/bin/lib/adlc-pin.sh"
    adlc_pinned "$2"; "${ADLC[@]}" hello; bash -c "echo handed-on=\${FACTORY_ADLC:-none}"' _ "$R" "$WORLD/work" 2>"$WORLD/err")" || RC=$?
  # shellcheck disable=SC2034  # ERR is read inside the eval strings passed to check
  ERR="$(command cat "$WORLD/err")"
}

case_hash_decides() {
  pin_setup || return 0
  pinned
  check "the lockfile's own package starts" eq "$RC:$(command cat "$ADLC_STARTED" 2>&1)" "0:hello"
  check "... from the caller's folder, and FACTORY_ADLC is handed on" \
    eval '[[ "$OUT" == *"handed-on=$WORLD/work/adlc/node_modules/.bin/adlc" ]]'
  check "... and no install script ran" eval '[ ! -e "$ADLC_INSTALLED" ]'
  rm -rf "$ADLC_STARTED" "$npm_config_cache"
  tarball "two"
  pinned
  check "a package with another hash: exit 1" eq "$RC" 1
  check "... it was not started" eval '[ ! -e "$ADLC_STARTED" ]'
  check "... and stderr says so" eval '[[ "$ERR" == *"adlc is not started: npm ci"*EINTEGRITY* ]]'
}

case_every_script() {  # the three scripts themselves, with the hash wrong
  pin_setup || return 0
  git clone -q -b main "$FAKE_GH_GIT" "$WORLD/clone"
  tarball "two"
  local s rc
  for s in post-merge janitor mirror; do
    check "$s.sh calls no npx" eval '! grep -q npx "$BIN/$s.sh"'
    rc=0
    (cd "$WORLD/clone" && "$R/factory/bin/$s.sh" --dry-run) >"$WORLD/out" 2>"$WORLD/err" || rc=$?
    check "$s.sh stops with exit 1 before it starts such an adlc" \
      eval '[ "$rc" = 1 ] && grep -q "^$s: adlc is not started: npm ci" "$WORLD/err" && [ ! -e "$ADLC_STARTED" ]'
  done
}

case_lockfile_without_a_hash() {
  pin_setup || return 0
  local l="$R/factory/adlc/package-lock.json"
  jq 'del(.packages["node_modules/@adlc/cli"].integrity)' "$l" >"$WORLD/l" && command cp "$WORLD/l" "$l"
  pinned
  check "an entry without a hash: exit 1, nothing started" eval '[ "$RC" = 1 ] && [ ! -e "$ADLC_STARTED" ]'
  check "... named" eval '[[ "$ERR" == *"has no sha512"*"for node_modules/@adlc/cli" ]]'
  pin_setup || return 0
  l="$R/factory/adlc/package-lock.json"
  jq --arg f "file:$WORLD/adlc.tgz" '.packages["node_modules/@adlc/cli"].resolved = $f' "$l" >"$WORLD/l" && command cp "$WORLD/l" "$l"
  pinned
  check "an entry that is a local file, whose hash npm does not compare: exit 1, nothing started" \
    eval '[ "$RC" = 1 ] && [ ! -e "$ADLC_STARTED" ] && [[ "$ERR" == *"another source than the npm registry"* ]]'
}

case_given_adlc_is_taken() {
  pin_setup || return 0
  FACTORY_ADLC="echo given" pinned
  check "FACTORY_ADLC that is set is used, and nothing is installed" \
    eval '[ "$RC" = 0 ] && [[ "$OUT" == "given hello"* ]] && [ ! -e "$WORLD/work/adlc" ]'
}

case_the_committed_lockfile() {
  local l=factory/adlc/package-lock.json pin
  check "every package has a sha512 and comes from npm's registry" \
    eq "$(jq -c '[.packages | to_entries[] | select(.key != "") | .value
                  | select(((.integrity // "") | startswith("sha512-") | not) or ((.resolved // "") | startswith("https://registry.npmjs.org/") | not))]' "$l")" '[]'
  check "no package has an install script" eq "$(jq '[.packages[] | select(.hasInstallScript)] | length' "$l")" 0
  pin="$(sed -nE 's/.*FACTORY_FLEET:-npx -y @adlc\/cli@([^ }]+) fleet\}.*/\1/p' factory/bin/run.sh)"
  check "adlc is the version the nodes run" \
    eq "$(jq -r '.packages["node_modules/@adlc/cli"].version' "$l"):$(jq -r '.dependencies["@adlc/cli"]' factory/adlc/package.json)" "$pin:$pin"
}

echo "test_adlc_pin"
for c in hash-decides every-script lockfile-without-a-hash given-adlc-is-taken the-committed-lockfile; do run_case "$c"; done
exit "$FAILED"
