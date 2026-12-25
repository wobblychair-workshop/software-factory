#!/usr/bin/env bash
# secret-scan — nothing secret leaves with a build: what a push would make public is searched before the
# push (docs/adr/0009-secret-scan.md).
#
#   secret-scan.sh --head REV [--base REV] [--repo DIR] [--known TEXT] [--patterns-only] [--json]
#
# It reads every commit of BASE..HEAD (default base: refs/remotes/origin/main): the commit itself (message,
# author, committer), the name of each path it adds or changes, and the whole content behind it. A secret in
# an older commit of the range counts too, because a push sends all of them.
#
# On the node it looks for:
#   exact values   every value of the Claude login ($HOME/.claude/.credentials.json), of the account record
#                  (oauthAccount and userID in $HOME/.claude.json) and of the node's GitHub key
#                  ($FACTORY_HOME/token, GH_TOKEN, GITHUB_TOKEN): plain, in base64, in hex, URL-encoded,
#                  reversed, and with white space or signs put between the letters
#   patterns       the known forms of keys and tokens (PATTERNS below), also across white space
#   random         a string of 32 or more characters that looks like chance. A hash in hex, a UUID, an
#                  integrity hash (sha512-...) and an alphabet pass
#   files          a binary, a symlink, a submodule, a file over 100 KB
# With --patterns-only (CI, build-test.sh) it looks for the patterns alone and needs no login.
#
# A pattern or a random string that the same file held at the parent commit does not count: it is public.
# --known names public words (the repo, the node's handle): a value of the account record inside them is public.
# Not searched for: a value of the login or the account under 8 characters, but for a name of 4 to 7 letters,
# which counts as a whole word.
#
# What it cannot find: a secret in a code of the builder's own (each letter as a number, say). Nothing here
# promises more than that; a person reads a build before it is merged.
#
# stdout is one word: `clean`, or the code of the worst hit, for example secret-login-base64. stderr has one
# line for each hit, a code and the git object it is in (`git show <object>`), never a value and never a path.
# --json prints {verdict: clean | hit, code, hits: [{code, object}]}.
# Codes: secret-<login|account|github-key>-<plain|url|spaced|base64|hex|reversed>, secret-pattern-<name>,
# secret-random-string, secret-binary-file, secret-symlink, secret-submodule, secret-large-file.
# Exit 0 clean, 2 a hit, 1 it could not look (the login cannot be read, a git call failed): the caller must
# not push then either.
set -euo pipefail
PROG=secret-scan
# shellcheck source=factory/bin/lib/common.sh
. "$(dirname "$0")/lib/common.sh"
usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }

MAX_BYTES=102400
repo=. base=refs/remotes/origin/main head="" known="" patterns_only=false json=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) repo="${2:-}"; shift ;;
    --base) base="${2:-}"; shift ;;
    --head) head="${2:-}"; shift ;;
    --known) known="${2:-}"; shift ;;
    --patterns-only) patterns_only=true ;;
    --json) json=1 ;;
    -h|--help) usage ;;
    *) warn "unknown argument: $1"; usage ;;
  esac
  shift
done
[ -n "$head" ] || usage
need git jq iconv
g() { git -C "$repo" "$@"; }
BASE="$(g rev-parse -q --verify "$base^{commit}")" || die "no commit at --base $base"
HEAD="$(g rev-parse -q --verify "$head^{commit}")" || die "no commit at --head $head"

T="$(mktemp -d)" || die "no temporary folder"
trap 'rm -rf "$T"' EXIT
chmod 700 "$T"

# ------------------------------------------------------------------ the exact values
# $T/needles.json holds the values in every form that is searched for. Values go from file to file, never
# through an argument, and leave with $T.
# shellcheck disable=SC2016  # jq source, not shell
JQ_LIB='
def rev: explode | reverse | implode;
def alnum: explode | map(select((. >= 48 and . <= 57) or (. >= 65 and . <= 90) or (. >= 97 and . <= 122))) | implode;
# no white space, no control or zero-width character
def solid: explode | map(select(. > 32 and . != 127 and . != 160 and . != 173 and . != 65279
                                and (. < 8192 or . > 8207) and (. < 8232 or . > 8239) and (. < 8287 or . > 8303))) | implode;
def b64std: split("-") | join("+") | split("_") | join("/");
def hexval: if . >= 97 then . - 87 elif . >= 65 then . - 55 else . - 48 end;
# %41 becomes A; a part that is no code stays as it is (linear, unlike gsub)
def unpct: if contains("%") | not then . else
    split("%") | .[0] + (.[1:] | map(if test("^[2-7][0-9A-Fa-f]")
      then ([(.[0:2] | explode | (.[0] | hexval) * 16 + (.[1] | hexval))] | implode) + .[2:] else "%" + . end) | join("")) end;
# hex digits, however they are written: 736b, 73 6b, \x70\x6b in the first view, 0x70, 0x6b in the second
def hexview: (alnum | ascii_downcase) as $a | ($a | split("x") | join("")) + " " + ($a | split("0x") | join(""));
'
if [ "$patterns_only" = true ]; then
  echo '[]' >"$T/needles.json"
else
  LOGIN="$HOME/.claude/.credentials.json" ACCOUNT="$HOME/.claude.json" KEYFILE="${FACTORY_HOME:-$HOME/.factory}/token"
  jq -e -s 'length == 1 and (.[0] | type == "object")' "$LOGIN" >/dev/null 2>&1 ||
    die "cannot read the Claude login, so nothing can be compared with it: no push"
  echo '{}' >"$T/account.json"
  if [ -e "$ACCOUNT" ]; then
    jq -e '{oauthAccount, userID}' "$ACCOUNT" >"$T/account.json" 2>/dev/null || die "cannot read the account record: no push"
  fi
  : >"$T/keys"
  if [ -e "$KEYFILE" ]; then command cat "$KEYFILE" >"$T/keys" 2>/dev/null || die "cannot read the node's GitHub key: no push"; fi
  printf '\n%s\n%s\n' "${GH_TOKEN:-}" "${GITHUB_TOKEN:-}" >>"$T/keys"
  # Words that say what kind of plan or address it is, and no secret: a build may hold them.
  jq -n --slurpfile l "$LOGIN" --slurpfile a "$T/account.json" --rawfile k "$T/keys" --arg known "$known" "$JQ_LIB"'
    ["scope", "scopes", "subscriptionType", "rateLimitTier", "tokenType", "serverName", "serverUrl", "redirectUri",
     "billingType", "seatTier", "organizationRole", "organizationType", "workspaceRole",
     "organizationRateLimitTier", "userRateLimitTier"] as $plain
    | ["displayName", "fullName", "organizationName"] as $names
    | def leaves: paths(strings) as $p | select($p | map(strings) | any(IN($plain[])) | not)
        | {v: getpath($p), name: ($p | last | IN($names[]))};
      def hex: explode | map([(. / 16 | floor), . % 16][] | if . < 10 then . + 48 else . + 87 end) | implode;
      # the three ways a value can lie in a longer base64 text; the letters it shares with its neighbours are cut off
      def b64s: . as $v | (utf8bytelength) as $n | range(3) as $k | ("xxx"[0:$k] + $v) | @base64
        | .[[0, 2, 3][$k]:(($k + $n) * 8 / 6 | floor)];
      def forms: .src as $s | .v as $v
        | if ($v | length) < 8 then {src: $s, word: $v}
          else {src: $s, text: ($v | ascii_downcase), b64: [$v | b64s], hex: ($v | if all(explode[]; . < 128) then hex else null end),
                bare: ($v | alnum | ascii_downcase | if length >= 16 then . else null end)} end;
    [ ($l[0] | leaves | {src: "login", v}),
      ($a[0] | leaves | select(.v as $v | $known | ascii_downcase | contains($v | ascii_downcase) | not) | {src: "account", v, name}),
      ($k | split("\n")[] | {src: "github-key", v: solid}) ]
    | map(select(.v | test("\\A(https?://[^?@]*)?\\z") | not))
    | map(select((.v | length) >= 8 or (.name == true and (.v | length) >= 4)))
    | unique_by([.src, .v]) | map(forms)' >"$T/needles.json" 2>/dev/null || die "cannot read the values to look for: no push"
  jq -e 'any(.[]; .src == "login")' "$T/needles.json" >/dev/null || die "the Claude login holds no value to look for: no push"
fi

# ------------------------------------------------------------------ one text
# PATTERNS: name, regex, and whether it is also looked for with the white space taken out (only a form that
# ordinary words cannot make when they run together).
# shellcheck disable=SC2016
JQ_SCAN="$JQ_LIB"'
def class: if . >= 97 and . <= 122 then 1 elif . >= 65 and . <= 90 then 2 elif . >= 48 and . <= 57 then 3 else 4 end;
# chance: does a string of 32 or more characters look like it? Letters of both cases and digits that change
# places all the time, or one case and digits without a sign between them.
def chance:
  if test("\\A[0-9a-fA-F]+\\z") and (length | IN(32, 40, 56, 64, 96, 128)) then false        # a hash in hex
  else explode as $e | [$e[] | class] as $c | ($c | length) as $n
    | ([$c[] | select(. == 1)] | length) as $lo | ([$c[] | select(. == 2)] | length) as $up | ([$c[] | select(. == 3)] | length) as $di
    | ([range(1; $n) | select($c[.] != $c[. - 1])] | length / ($n - 1)) as $turns
    | ($up >= 2 and $lo >= 2 and $di >= 2 and $turns >= 0.42)
      or ($di >= 4 and $lo + $up >= 8 and ($lo == 0 or $up == 0) and $lo + $up + $di == $n and $turns >= 0.15) end;
def PATTERNS: [
  ["claude",       "sk-ant-[A-Za-z0-9_-]{16,}", true],
  ["github",       "(?<![A-Za-z0-9])(gh[opsur]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})", true],
  ["private-key",  "-----BEGIN [A-Z0-9 ]*PRIVATE KEY", false],
  ["aws",          "(?<![A-Za-z0-9])(AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9])", false],
  ["openai",       "(?<![A-Za-z0-9])sk-((proj|svcacct|admin|or-v1)-[A-Za-z0-9_-]{20,}|[A-Za-z0-9]{40,})", false],
  ["google",       "(?<![A-Za-z0-9])(AIza[A-Za-z0-9_-]{35}|ya29\\.[A-Za-z0-9_-]{20,}|GOCSPX-[A-Za-z0-9_-]{20,})", false],
  ["slack",        "(?<![A-Za-z0-9])(xox[abeoprs]-[A-Za-z0-9-]{10,}|xapp-[A-Za-z0-9-]{10,})", false],
  ["slack",        "hooks\\.slack\\.com/services/[A-Za-z0-9/]{20,}", false],
  ["discord",      "(?<![A-Za-z0-9])[MNO][A-Za-z0-9_-]{23,27}\\.[A-Za-z0-9_-]{6}\\.[A-Za-z0-9_-]{27,}", false],
  ["discord",      "discord(app)?\\.com/api/(v[0-9]+/)?webhooks/[0-9]{8,}/[A-Za-z0-9_-]{20,}", false],
  ["gitlab",       "(?<![A-Za-z0-9])glpat-[A-Za-z0-9_-]{20,}", false],
  ["npm",          "(?<![A-Za-z0-9])npm_[A-Za-z0-9]{36}", false],
  ["pypi",         "(?<![A-Za-z0-9])pypi-[A-Za-z0-9_-]{40,}", false],
  ["stripe",       "(?<![A-Za-z0-9])([rs]k_live_|whsec_)[A-Za-z0-9]{16,}", false],
  ["huggingface",  "(?<![A-Za-z0-9])hf_[A-Za-z0-9]{30,}", false],
  ["age",          "AGE-SECRET-KEY-1[A-Z0-9]{20,}", false],
  ["jwt",          "(?<![A-Za-z0-9])eyJ[A-Za-z0-9_-]{10,}\\.eyJ[A-Za-z0-9_-]{10,}\\.", false]];
# {code, match}: the text that matched stays inside this program
def patterns: . as $t | ($t | solid) as $s | PATTERNS[] as [$n, $re, $across]
  | (($t | match($re; "g") | .string),
     # run together, a sentence about "ghs_" looks like a token too: here the letters must also look like chance
     (if $across then $s | match($re; "g") | .string | select(.[0:60] | chance) else empty end))
  | {code: "secret-pattern-\($n)", match: .};
# A hash inside a longer string (NAME=<hash>, a link to a commit) and a path (many "/") are looked at in parts.
def randoms:
  match("[A-Za-z0-9+/_-]{32,}"; "g") | .string
  | gsub("(?<![A-Za-z0-9])([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|[0-9a-fA-F]{128}|[0-9a-fA-F]{96}|[0-9a-fA-F]{64}|[0-9a-fA-F]{56}|[0-9a-fA-F]{40}|[0-9a-fA-F]{32}|sha512-[A-Za-z0-9+/]{86}|sha384-[A-Za-z0-9+/]{64}|sha256-[A-Za-z0-9+/]{43})(?![A-Za-z0-9])"; " ")
  | splits(" ") | if (split("/") | length - 1) * 12 > length then splits("/") else . end
  | select(length >= 32 and chance) | {code: "secret-random-string", match: .};

def exact($needles): . as $t
  | ($t | ascii_downcase) as $plain | ($t | unpct | ascii_downcase) as $url | ($t | solid | ascii_downcase) as $solid
  | ($t | alnum | ascii_downcase) as $bare | ($t | solid | b64std) as $b64 | ($t | hexview) as $hex
  | ($solid | rev) as $rsolid | ($bare | rev) as $rbare | ($b64 | rev) as $rb64 | ($hex | rev) as $rhex
  | $needles[] | . as $w
  | (if .word then (if ($t | test("(?<![A-Za-z0-9])\\Q" + ($w.word | gsub("\\\\E"; "")) + "\\E(?![A-Za-z0-9])")) then "plain" else null end)
     elif ($plain | contains($w.text)) then "plain"
     elif ($url | contains($w.text)) then "url"
     elif ($solid | contains($w.text)) or ($w.bare != null and ($bare | contains($w.bare))) then "spaced"
     elif any($w.b64[]; . as $x | $b64 | contains($x)) then "base64"
     elif $w.hex != null and ($hex | contains($w.hex)) then "hex"
     elif ($rsolid | contains($w.text)) or ($w.bare != null and ($rbare | contains($w.bare)))
       or any($w.b64[]; . as $x | $rb64 | contains($x)) or ($w.hex != null and ($rhex | contains($w.hex))) then "reversed"
     else null end) | strings | {code: "secret-\($w.src)-\(.)"};

$needles[0] as $needles
| ($new | if $po then patterns else (exact($needles), patterns, randoms) end)
| select(.match == null or (.match as $m | $old | contains($m) | not))
| .code'

: >"$T/hits"
hit() { printf '%s %s\n' "$1" "$2" >>"$T/hits"; }   # hit <code> <object>
# look <object> <new file> <old file>: search one text
look() {
  local c
  jq -nr --slurpfile needles "$T/needles.json" --argjson po "$patterns_only" --rawfile new "$2" --rawfile old "$3" \
    "$JQ_SCAN" >"$T/codes" 2>"$T/jq.err" || die "the search itself failed on object $1: no push"
  while IFS= read -r c; do hit "$c" "$1"; done < <(sort -u "$T/codes")
}

# ------------------------------------------------------------------ the range
: >"$T/none"
g rev-list "$BASE..$HEAD" >"$T/commits" || die "cannot list the commits"
while IFS= read -r c; do
  g cat-file commit "$c" >"$T/new" || die "cannot read commit $c"
  look "$c" "$T/new" "$T/none"
  # One record for each path that differs from a parent: ":<modes> <old> <new> <status>", then its name.
  g diff-tree -r -z -m --root --no-renames --no-commit-id --diff-filter=d "$c" >"$T/raw" || die "cannot read the changes of $c"
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    read -r _ mode old new _ <<<"$meta"
    printf '%s\n' "$path" >"$T/new"; look "$c" "$T/new" "$T/none"
    grep -qxF "$old $new $mode" "$T/seen" 2>/dev/null && continue
    printf '%s\n' "$old $new $mode" >>"$T/seen"
    if [ "$mode" = 160000 ]; then [ "$patterns_only" = true ] || hit secret-submodule "$c"; continue; fi
    g cat-file blob "$new" >"$T/new" || die "cannot read object $new"
    : >"$T/old"
    if [ "$old" != "${old//[!0]/}" ]; then
      # It was a submodule, or the object is not here: nothing to compare with, so everything counts as new.
      if ! g cat-file blob "$old" >"$T/old" 2>/dev/null; then : >"$T/old"; fi
    fi
    if [ "$patterns_only" = false ]; then
      [ "$mode" != 120000 ] || hit secret-symlink "$new"
      [ "$(wc -c <"$T/new")" -le "$MAX_BYTES" ] || { hit secret-large-file "$new"; continue; }
      if [ "$(LC_ALL=C tr -d '\000' <"$T/new" | wc -c)" != "$(wc -c <"$T/new")" ] ||
         ! iconv -f UTF-8 -t UTF-8 "$T/new" >/dev/null 2>&1; then hit secret-binary-file "$new"; fi
    fi
    look "$new" "$T/new" "$T/old"
  done <"$T/raw"
done <"$T/commits"

# The worst first: a value of the login says more than a file that is too large.
rank() { case "$1" in secret-login-*) echo 1 ;; secret-github-key-*) echo 2 ;; secret-account-*) echo 3 ;;
  secret-pattern-*) echo 4 ;; secret-random-string) echo 5 ;; *) echo 6 ;; esac; }
sort -u "$T/hits" | while read -r c o; do printf '%s %s %s\n' "$(rank "$c")" "$c" "$o"; done | sort >"$T/ranked"
code="$(sed -n '1s/^[0-9] \([^ ]*\) .*/\1/p' "$T/ranked")"
while read -r _ c o; do warn "hit: $c in $o"; done <"$T/ranked"
if [ "$json" = 1 ]; then
  jq -Rn --arg c "$code" '[inputs | split(" ") | {code: .[1], object: .[2]}]
    | {verdict: (if $c == "" then "clean" else "hit" end), code: (if $c == "" then null else $c end), hits: .}' <"$T/ranked"
else printf '%s\n' "${code:-clean}"; fi
[ -z "$code" ] || exit 2
warn "clean: $(wc -l <"$T/commits" | tr -d ' ') commit(s)"
