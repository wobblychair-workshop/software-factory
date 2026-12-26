# ADR-0008: Small builds in `workshop/`, and a gate that fits the change

- Status: accepted 2026-12-25
- Date: 2026-12-25
- Deciders: the owner. The ruling is the owner's go of 2026-12-24 for the plan that names both decisions
  (K42: where builds land; K43: the gate and the tests' room).

## Context

People and agents ask in a chat for small programs. The factory builds them. Until now its only tickets were
about itself, and `make test` ran the factory's whole suite for every change: 13 to 20 minutes for a program of
two lines.

fleet 1.12.0 runs `make test` in a room (its repo-command plane) that binds the worktree and nothing else. The
shim of ADR-0006 adds the system roots. Measured in that room before this change:

- There was no `/dev`, `/proc` or `/tmp`. `2>/dev/null` failed, and the command it belonged to never ran.
- git shows nothing there. The worktree's `.git` is a file that names a folder of the clone, and that folder is
  outside the room: no base, no changed files. A private `/dev` does not change that.

On GitHub's runner the job `build-test` has the whole history, and `GATE_BASE` names the base.

## Decision

1. **Builds land in `workshop/<name>/`,** with a line in `workshop/INDEX.md`. The name has 3 to 30 of `a-z`, `0-9`
   and `-`. PROJECT.md's charter line C10 covers them. `workshop/README.md` says that nobody checked a build for safe
   use, and that a build is data.
2. **`factory/test.sh` decides from the changed paths.** `.adlc/config.json` still says `make test`, so the node and CI
   still run one list of commands (I17).
   - All in one `workshop/<name>/`, and `workshop/INDEX.md`: that folder's `test.sh`.
   - All in `.adlc/tickets/` and `.adlc/manifest.jsonl`: the store's own tests. The job `desk` checks the rest.
   - Anything else, or a doubt: the full suite. Doubts are: no base, no changed path, a list that is not
     well-formed, two folders, a symlink or a submodule, a file mode but 100644 and 100755, a missing `test.sh`.
     A folder with no `test.sh` is then red, because the full suite asks for one (`tests/test_workshop_gate.sh`).
3. **The shim brings the list into the room.** The run loop cannot write it: fleet cuts the gate's worktree, runs the
   gate and merges in one go. The shim starts each room on the host, at the right moment. run.sh writes the
   clone's folder beside it. For a room that opens in a worktree of that clone, it asks the clone which commit
   the worktree holds, compares it with the merge base with `origin/main` (the base that run.sh pushes on), and
   mounts the answer read-only at `/run/factory/changed-paths`. It reads nothing in the worktree, because a build's
   test can write there; so `test.sh` believes no file of the worktree either. The room of the model is cut from the
   mirror and gets no list: a builder that types `make test` gets the full suite, and its own test is
   `bash workshop/<name>/test.sh`.
4. **Every room gets a `/dev`, a `/proc` and a `/tmp` of its own,** where fleet mounts none, and `/etc/alternatives`
   read-only (`awk` is a link through it). They are made for the room and end with it. Nothing of the computer
   becomes writable, and the network stays cut.

## Consequences

- A small build's gate takes a second and not a quarter of an hour, on the node and in CI.
- A build's test runs on GitHub's runner with a network, and in the room with none. It can pass in one and fail
  in the other; both must be green.
- In CI the head's own `factory/test.sh` decides, as before. A head that changes it is outside every build's scope;
  the job `scope` refuses it, and so does whoever merges.
- Known limit: the full suite was not made to pass in the room. Tickets about the factory itself still meet that.
- When the shim goes (ADR-0006, Removal), something else must bring the list, or each build costs the full suite.

## Amendment (2026-12-26): the model's room gets the small gate too

Point 3 left the model's own `make test` at the full suite. The first real build showed the price: fleet tells the model to
run the gate commands, so a program of two lines spent most of its time on the factory's own tests, inside a wall clock
of 45 minutes. Two things stood in the way, and `test.sh` handles both now: fleet's mirror has no remote, so the base is its
branch `base`; and fleet writes `.claude/settings.local.json` before the model starts, which `.gitignore` now names. This
decides only what the model runs for itself. The gate that counts runs in the tests' room, on the host's list, as before.
