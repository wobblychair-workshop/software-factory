#!/usr/bin/env bash
# factory/bin/secret-scan.sh (ADR-0009): nothing secret leaves with a build. Offline, in a repo and a HOME of its
# own; every secret is made up while the test runs, so no line of this file looks like a token.
#   - forms: each value of the login, the account record and the GitHub key, in each form the script names;
#   - patterns, random strings, files; where a secret can lie (an older commit, a message, a path, an author);
#   - ordinary builds pass; what was public before the change does not count; --known;
#   - it cannot look: exit 1; the value is never printed; a clever code gets through, and that is said here.
# What run.sh does with the answer: tests/test_run.sh, cases secret-*.
set -euo pipefail
# shellcheck source=tests/fakes/lib.sh
. "$(dirname "$0")/fakes/lib.sh"
SCAN="$BIN/secret-scan.sh"
rnd() { head -c 600 /dev/urandom | base64 -w0 | tr -d '+/=' | cut -c1-"$1"; }     # letters and digits
hexs() { od -An -v -tx1 | tr -d ' \n'; }

setup() {
  WORLD="$(mktemp -d "${TMPDIR:-/tmp}/secretscan.XXXXXX")"
  # shellcheck disable=SC2064  # expand now: WORLD is per case
  trap "rm -rf '$WORLD'" EXIT
  export HOME="$WORLD/home" FACTORY_HOME="$WORLD/fh" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 TZ=UTC
  export GIT_AUTHOR_NAME=n GIT_AUTHOR_EMAIL=n@fake GIT_COMMITTER_NAME=n GIT_COMMITTER_EMAIL=n@fake
  unset GH_TOKEN GITHUB_TOKEN
  mkdir -p "$HOME/.claude" "$FACTORY_HOME"
  # The values have no form of their own: no pattern and no random string finds them, only the comparison.
  # "???>>>~~~" puts a "/" and a "+" into the base64 of a value, wherever it begins.
  ACCESS="made-up/access~$(rnd 9)+$(rnd 9)???>>>~~~$(rnd 9)" REFRESH="made-up/refresh~$(rnd 9)+$(rnd 9)???>>>~~~$(rnd 9)"
  UUID="$(command cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen | tr '[:upper:]' '[:lower:]')"
  MAIL="someone.$(rnd 5)@example.invalid" KEY="node/key~$(rnd 9)+$(rnd 9)"
  jq -n --arg a "$ACCESS" --arg r "$REFRESH" '{claudeAiOauth: {accessToken: $a, refreshToken: $r, expiresAt: 1790000000000,
    scopes: ["user:inference", "user:profile"], subscriptionType: "enterprise", rateLimitTier: "default_tier"}}' >"$HOME/.claude/.credentials.json"
  jq -n --arg u "$UUID" --arg m "$MAIL" '{oauthAccount: {accountUuid: $u, emailAddress: $m, displayName: "Quill", billingType: "stripe_subscription"},
    projects: {"/some/where": {}}}' >"$HOME/.claude.json"
  printf '%s\n' "$KEY" >"$FACTORY_HOME/token"
  R="$WORLD/r"; git init -q -b main "$R"; git -C "$R" commit -q --allow-empty -m base
}
fresh() { git -C "$R" checkout -q -f -B x main; git -C "$R" clean -qfd; }
add() { mkdir -p "$(dirname "$R/$1")"; printf '%s\n' "$2" >"$R/$1"; git -C "$R" add -A; git -C "$R" commit -q -m "${3:-a build}"; }  # add <path> <text> [message]
scan() { RC=0; OUT="$("$SCAN" --repo "$R" --base main --head x "$@" 2>"$WORLD/err")" || RC=$?; ERR="$(command cat "$WORLD/err")"; }
quiet() { local v; for v in "$ACCESS" "$REFRESH" "$UUID" "$MAIL" "$KEY" "${TOK:-no token}"; do [[ "$OUT$ERR" != *"$v"* ]] || return 1; done; }
# hit <what> <code> <text>: a file with <text> is found with <code>, and nothing of the values is printed
hit() { fresh; add f.txt "$3"; scan; check "$1" eq "$RC $OUT" "2 $2"; quiet || check "  $1: no value is printed" false; }
passes() { fresh; add "$2" "$3"; scan; check "$1 passes" eq "$RC $OUT" "0 clean"; }

case_forms() {
  setup
  local name v src
  while read -r src name; do
    v="${!name}"
    hit "$src $name plain" "secret-$src-plain" "x=$v;"
    hit "  in other case" "secret-$src-plain" "$(tr '[:lower:]' '[:upper:]' <<<"$v")"
    hit "  base64, alone" "secret-$src-base64" "$(printf %s "$v" | base64 -w0)"
    hit "  base64 inside a longer text, broken into lines" "secret-$src-base64" "$(printf 'ab%s and more' "$v" | base64 -w 20)"
    hit "  base64 for links" "secret-$src-base64" "$(printf 'a%s' "$v" | base64 -w0 | tr '+/' '-_' | tr -d =)"
    hit "  hex" "secret-$src-hex" "$(printf %s "$v" | hexs)"
    hit "  hex as \\x70" "secret-$src-hex" "$(printf %s "$v" | hexs | sed 's/../\\x&/g')"
    hit "  hex as 0x70, 0x6b" "secret-$src-hex" "$(printf %s "$v" | hexs | sed 's/../0x&, /g')"
    hit "  every letter URL-encoded" "secret-$src-url" "$(printf %s "$v" | hexs | sed 's/../%&/g')"
    hit "  reversed" "secret-$src-reversed" "$(rev <<<"$v")"
    hit "  its base64 reversed" "secret-$src-reversed" "$(printf %s "$v" | base64 -w0 | rev)"
    hit "  spaces between the letters" "secret-$src-spaced" "$(sed 's/./& /g' <<<"$v")"
    hit "  one letter in a line" "secret-$src-spaced" "$(fold -w1 <<<"$v")"
    hit "  signs between the letters" "secret-$src-spaced" "$(sed "s/./&','/g" <<<"$v")"
  done <<'EOF2'
login ACCESS
login REFRESH
account UUID
github-key KEY
EOF2
}
case_account() {
  setup
  hit "the address of the account" secret-account-plain "write to $MAIL"
  hit "  URL-encoded in a link" secret-account-url "mailto:${MAIL/@/%40}"
  hit "the UUID without its dashes" secret-account-spaced "${UUID//-/}"
  hit "a short name, as a word" secret-account-plain "made for Quill."
  passes "  the same letters inside a longer word" f.txt "Quillwork is a craft"
  fresh; add f.txt "made for Quill."; scan --known "some-org/software by quill"
  check "  a name that --known holds is public" eq "$RC $OUT" "0 clean"
  passes "a word of the plan or the tier" f.txt "enterprise default_tier user:inference stripe_subscription"
  rm "$HOME/.claude.json"; passes "no account record at all: no error, an ordinary build" f.txt "echo hello"
  rm "$FACTORY_HOME/token"; export GH_TOKEN="$KEY"; hit "the GitHub key from GH_TOKEN" secret-github-key-plain "$KEY"
}
case_patterns() {
  setup
  local a b; a="$(rnd 60)" b="$(tr '[:lower:]' '[:upper:]' <<<"$a")"
  local name text
  while IFS='|' read -r name text; do
    TOK="${text//@/}"; fresh; add f.txt "k = '$TOK'"   # the "@" keeps this file free of anything that looks like a key
    scan --patterns-only; check "$name, in CI's mode" eq "$RC $OUT" "2 secret-pattern-$name"; quiet || check "  no value is printed" false
    scan; check "  and on the node" eq "$RC $OUT" "2 secret-pattern-$name"
  done <<EOF2
claude|sk-ant-api03-${a:0:48}
github|ghs_${a:0:36}
github|github_pat_${a:0:50}
private-key|-----BEGIN OPENSSH PRI@VATE KEY-----
aws|AKIA${b:0:16}
openai|sk-proj-${a:0:40}
google|AIza${a:0:35}
slack|xoxb-${a:0:30}
slack|hooks.slack.com/ser@vices/${a:0:30}
discord|M${a:0:24}.${a:0:6}.${a:0:30}
discord|discord.com/api/web@hooks/123456789012/${a:0:40}
gitlab|glpat-${a:0:22}
npm|npm_${a:0:36}
pypi|pypi-${a:0:50}
stripe|sk_live_${a:0:24}
huggingface|hf_${a:0:34}
age|AGE-SECRET-KEY-1${b:0:40}
jwt|eyJ${a:0:20}.eyJ${a:20:20}.${a:0:30}
EOF2
  TOK="sk-ant""-oat01-Ab3dE6gH1jK4mN7pQ0sT3vW6yZ9"
  fresh; add f.txt "$(sed 's/./& /g' <<<"$TOK")"; scan --patterns-only
  check "a Claude key with spaces between the letters" eq "$RC $OUT" "2 secret-pattern-claude"
  TOK=""
  fresh; add f.txt "An installation token starts with ghs_ and then has many letters; a key of Claude with sk-ant- and so on for a while."
  scan --patterns-only; check "a sentence about the forms passes" eq "$RC $OUT" "0 clean"
}
case_random() {
  setup
  local t; t="q7RkWmxV""bT9sLcYp4""NzHdJfGu""E3aKoMvX2"   # chance, but not a turn at each letter
  TOK="$t"; hit "a long random string" secret-random-string "T=$t"
  hit "  one case and digits" secret-random-string "kj9xm7qq""w8zv6b5n""c3f7hhd9""s4g8rt0y"
  TOK=""
  passes "31 letters of it" f.txt "T=${t:0:31}"
  passes "a sha256, alone and behind a name" f.py "$(printf 'H = "%s"\nSHA256=%s\n' "$(sha256sum <<<a | cut -c1-64)" "$(sha256sum <<<b | cut -c1-64)")"
  passes "a link to a commit" f.md "https://github.com/some-org/some-repo/blob/$(sha1sum <<<a | cut -c1-40)/README.md"
  passes "an integrity hash" f.json "\"integrity\": \"sha512-$(printf a | openssl dgst -sha512 -binary | base64 -w0)\""
  passes "a UUID that is nobody's" f.txt "Item-UUID-0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
  passes "a long name, a long path, a ruler" f.txt "$(printf 'aVeryLongNameOfAFunctionThatDoesOneThingWell\nsrc/Some/Folder/With/Other/Folders/In/It/File2\n%s' "$(printf '=%.0s' {1..60})")"
}
case_files() {
  setup
  fresh; printf 'a\000b' >"$R/f"; git -C "$R" add -A; git -C "$R" commit -qm b; scan; check "a file with a NUL" eq "$RC $OUT" "2 secret-binary-file"
  scan --patterns-only; check "  not in CI's mode" eq "$RC $OUT" "0 clean"
  fresh; printf '\377\376x' >"$R/f"; git -C "$R" add -A; git -C "$R" commit -qm b; scan; check "a file that is not UTF-8" eq "$RC $OUT" "2 secret-binary-file"
  fresh; ln -s /etc/hostname "$R/l"; git -C "$R" add -A; git -C "$R" commit -qm b; scan; check "a symlink" eq "$RC $OUT" "2 secret-symlink"
  fresh; git -C "$R" update-index --add --cacheinfo "160000,$(git -C "$R" rev-parse main),sub"; git -C "$R" commit -qm b; scan
  check "a submodule" eq "$RC $OUT" "2 secret-submodule"
  fresh; head -c 102401 /dev/zero | tr '\000' ' ' >"$R/f"; git -C "$R" add -A; git -C "$R" commit -qm b; scan; check "100 KB and one byte" eq "$RC $OUT" "2 secret-large-file"
  fresh; head -c 102400 /dev/zero | tr '\000' ' ' >"$R/f"; git -C "$R" add -A; git -C "$R" commit -qm b; scan; check "  100 KB pass" eq "$RC $OUT" "0 clean"
}
case_places() {
  setup
  fresh; add f.txt "$ACCESS"; add f.txt "echo hello"; scan
  check "a secret in an older commit of the range, gone in the last" eq "$RC $OUT" "2 secret-login-plain"
  fresh; add f.txt hello "built with $ACCESS"; scan; check "in a commit message" eq "$RC $OUT" "2 secret-login-plain"
  fresh; add "d/$(printf %s "$ACCESS" | hexs)/f.txt" hello; scan; check "in the name of a path" eq "$RC $OUT" "2 secret-login-hex"
  quiet; check "  nothing of it is printed, the path neither" eval '! grep -qF "$(printf %s "$ACCESS" | hexs)" <<<"$OUT$ERR"'
  fresh; echo hi >"$R/f"; git -C "$R" add -A; GIT_AUTHOR_EMAIL="$MAIL" git -C "$R" commit -qm b; scan; check "in the author of a commit" eq "$RC $OUT" "2 secret-account-plain"
  fresh; add a.txt "$MAIL"; add b.txt "$ACCESS"; printf 'a\000' >"$R/c"; git -C "$R" add -A; git -C "$R" commit -qm c; scan --json
  check "several hits: the login's first; --json names all" eq "$RC $(jq -c '[.verdict, .code, (.hits | map(.code))]' <<<"$OUT")" \
    '2 ["hit","secret-login-plain",["secret-login-plain","secret-account-plain","secret-binary-file"]]'
  check "  the object of a hit is the one with the value" eq "$(git -C "$R" cat-file blob "$(jq -r '.hits[0].object' <<<"$OUT")")" "$ACCESS"
  # What the file already held on main is public: a change beside it is not stopped. The login still is.
  local t; t="ghp""_$(rnd 36)"
  git -C "$R" checkout -q main; add old.txt "fixture $t"; fresh; add old.txt "$(printf 'fixture %s\nmore' "$t")"; scan
  check "a pattern that the file held before the change does not count" eq "$RC $OUT" "0 clean"
  fresh; add new.txt "$t"; scan; check "  in another file it does" eq "$RC $OUT" "2 secret-pattern-github"
}
case_ordinary() {
  setup
  fresh
  mkdir -p "$R/workshop/hello-page"
  printf '#!/usr/bin/env bash\nset -euo pipefail\ncd "$(dirname "$0")"\n[ "$(bash hello.sh)" = "hello from the workshop" ]\n' >"$R/workshop/hello-page/test.sh"
  printf 'echo "hello from the workshop"\n' >"$R/workshop/hello-page/hello.sh"
  command cat >"$R/workshop/hello-page/index.html" <<'EOF2'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Hello</title>
<style>:root{--main-background-color:#0a1b2c;font-family:system-ui,-apple-system,"Segoe UI",sans-serif}
.card-with-a-rather-long-name__and-a-part{grid-template-columns:repeat(auto-fill,minmax(12rem,1fr))}</style></head>
<body><a href="https://developer.mozilla.org/en-US/docs/Web/HTML/Element/input/checkbox#attributes">docs</a>
<svg viewBox="0 0 24 24"><path d="M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zm0 18c-4.41 0-8-3.59-8-8"/></svg>
<script>const wordsPerMinute=(text,ms)=>Math.round(text.split(/\s+/).length/(ms/60000));document.title='héllo — ok ✓'</script></body></html>
EOF2
  printf 'import hashlib\nWANT = "%s"\ndef check_the_downloaded_file(path):\n    return hashlib.sha256(open(path, "rb").read()).hexdigest() == WANT\n' \
    "$(sha256sum <<<x | cut -c1-64)" >"$R/workshop/hello-page/check.py"
  git -C "$R" add -A; git -C "$R" commit -qm "factory: T-a1b2c3 built on dev-box"; scan
  check "the toy, a page of HTML and a Python file with a hash pass" eq "$RC $OUT" "0 clean"
  check "  it says how much it read" grep -qF 'clean: 1 commit(s)' <<<"$ERR"
}
case_cannot_look() {
  setup
  fresh; add f.txt "echo hello"
  local c="$HOME/.claude/.credentials.json"
  printf '{"claudeAiOauth": ' >"$c"; scan; check "a login file that is no JSON: exit 1, no word on stdout" eq "$RC $OUT" "1 "
  : >"$c"; scan; check "  an empty one" eq "$RC $OUT" "1 "
  echo '{"claudeAiOauth": {"accessToken": ""}}' >"$c"; scan; check "  one that holds no value" eq "$RC $OUT" "1 "
  rm "$c"; scan; check "  none" eq "$RC $OUT" "1 "
  check "  it says that nothing may be pushed" grep -qF 'no push' <<<"$ERR"
  scan --patterns-only; check "  CI's mode needs none" eq "$RC $OUT" "0 clean"
  jq -n --arg a "$ACCESS" '{accessToken: $a}' >"$c"; scan --head nowhere; check "a commit that is not there: exit 1" eq "$RC $OUT" "1 "
  echo '{' >"$HOME/.claude.json"; scan; check "an account record that is no JSON: exit 1" eq "$RC $OUT" "1 "
}
# The limit, on purpose: this test is green because the secret GETS THROUGH. A search cannot find every code a
# builder can think of; a person reads a build before it is merged (workshop/README.md).
case_clever_code_gets_through() {
  setup
  fresh; add f.py "x = [$(printf %s "$ACCESS" | od -An -v -tu1 | tr -s ' \n' ',' | sed 's/^,//; s/,$//')]"; scan
  check "KNOWN LIMIT: each letter as a decimal number is not found" eq "$RC $OUT" "0 clean"
}

for c in ${CASES:-forms account patterns random files places ordinary cannot-look clever-code-gets-through}; do run_case "$c"; done
[ "$FAILED" = 0 ]
