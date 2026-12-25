# ADR-0009: Nothing secret leaves with a build

- Status: accepted 2026-12-25
- Date: 2026-12-25
- Deciders: the owner, by the go of 2026-12-24 for the plan that names this search (K43).

## Context

The model that writes a build runs in a room, and the login of its program lies in that room, because the program
needs it. A command that the model may use can read it. The repo is public, and the node pushes before a person has
read anything: a finished build, and also the partial branch of a paused or ended claim. So a model that was
talked into it, or that is only careless, could publish the login of the member whose computer it runs on.

## Decision

1. **`factory/bin/secret-scan.sh` searches all that a push would make public, before the push.** Every commit of
   `origin/main..<head>`: its message and authors, the names of its paths, and the contents. Not only the last
   state, because a push sends the older commits too.
   - **Exact values:** each value of the Claude login, of the account record and of the node's GitHub key; plain, in
     base64, in hex, URL-encoded, reversed, and with white space or signs between the letters.
   - **Known forms** of keys and tokens. This also finds a login that was renewed during the run.
   - **Long random strings,** 32 letters or more. Hashes in hex, UUIDs and integrity hashes pass.
   - **Files that nobody can read well:** binaries, symlinks, submodules, files over 100 KB.
2. **Both push functions of `run.sh` call it,** so no push goes round it. A hit stops the push, and the ticket goes to
   the desk with a code such as `secret-login-base64`. The code names the kind of the hit. The value and the path
   are in no comment and in no log; the node's log names the git object, for its owner. A paused claim ends there.
3. **When it cannot look, nothing is pushed** (`secret-scan-error`) and the slot stops: a login that cannot be read is
   no reason to go on without the comparison.
4. **CI looks for the known forms only,** inside the job `build-test`, from the base's copy. The runner has no login to
   compare with. This is for a pull request that no node made.
5. **What was public before does not count:** a known form or a random string that the same file held at the
   parent commit, and a value of the account inside the names of the repo and the node (`--known`).
6. **The texts beside the commit** (comments, the pull request, the gate manifest) are made of ids, codes, counts and
   hashes. One string of fleet went into comments after a look at its letters only, so an account's UUID could
   have passed. Now only fleet's own closed list of reasons passes (`run_code`).

## Consequences

- **A clever code gets through.** Each letter as a decimal number is not found, and `tests/test_secret_scan.sh` shows
  that on purpose. The search stops accidents and simple tricks. What holds beyond it is that a person reads a
  build before it is merged, and by then it is already public.
- Some ordinary builds are stopped and need a person: an image or another binary, a page with a long embedded
  random string. Measured: 5 of 567 ordinary files hold something that looks random. About 4 in 100 random strings
  of 32 letters are missed, and about 1 in 100 with 43 letters. A random string in plain hex passes when it has
  the length of a hash.
- A value under 8 characters is not looked for, except a name of 4 to 7 letters, as a whole word.
- A re-pin of fleet reads its list of reasons again.
