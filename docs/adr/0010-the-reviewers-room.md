# ADR-0010: The reviewer runs in a room too

- Status: accepted 2026-12-25
- Date: 2026-12-25
- Deciders: the owner, by the go of 2026-12-24 for the plan that names this room (ruling 18).

## Context

fleet runs the model that writes a build in one room and the tests of that build in another. Its reviewer,
`adversarial-review`, it starts beside the rooms. That program starts `claude --permission-mode plan`: a model that
reads the text of a build, with everything that the node's user can reach. Plan mode is a habit of the program and no
wall. A stand-in in the reviewer's place reached the user's own services and could signal every process of the user.
A build is a text from a model that read a ticket, so it may hold words that are meant for the reviewer.

## Decision

1. **`factory/bin/lib/review-room` is the reviewer that fleet finds.** run.sh links it as `adversarial-review` into
   `$FACTORY_HOME/run/review-room/slot-<n>/` and puts that folder on fleet's PATH, at every pin of fleet. It does not
   go when the bwrap shim goes (ADR-0006), and it finds the real bubblewrap itself. Invoked so, it runs the real
   reviewer, the next one on PATH, in a bubblewrap room, and hands fleet's arguments, the verdict and the exit code
   through.
2. **What the room holds:** the worktree under review, the parts of the clone's git folder that a diff needs, `node`,
   `claude`, the reviewer's package and the system roots, each read-only. No writable bind, no process, socket,
   variable or network of the computer.
   - The clone's `config`, `hooks` and `logs` stay out. Which entry of the git folder belongs to the worktree is looked
     up in the clone, because a build may have written the worktree's `.git` file.
   - The worktree is at `/work` and the home at `/home/reviewer`, so the reviewer sees no name of the user in a path.
3. **The login goes in without its refresh token,** through a pipe, so no copy of it lies on the disk. The room cannot
   renew the login, and so it cannot make the real one invalid.
4. **One way out:** a proxy outside the room opens `api.anthropic.com:443` and refuses every other name and port.
5. **A build's own settings are not loaded.** `claude` starts with `--setting-sources user --strict-mcp-config`.
   Tried with the real program and a worktree that brings a start hook and an MCP server: without the two flags both ran,
   with them neither did.
6. **What is missing or unclear means no review:** exit 1 without a verdict, and fleet does not let the build pass.

`tests/test_review_room.sh` pins the arguments, the proxy's list and each refusal. `tests/live/test_review_room_live.sh`
(`make live`) looks around in the real room, and first outside it, where the same look must reach everything.

## Consequences

- **The access token lies in the room, and the one host that takes it is reachable.** A reviewer that was talked into it
  can spend the member's quota until its time limit, and can put the token into its verdict. fleet's reasons
  reach GitHub only from a closed list (ADR-0009, 6), so the verdict's text does not.
- **Only `claude` reviews,** also on a computer that has another reviewer's program.
- **No bubblewrap, no review.** So a Mac builds nothing yet: fleet's bounded plane refuses it there too.
- **A login that runs out during a build ends the review,** because nothing in the room can renew it. That costs the
  ticket a try. Start a run only when the login lasts longer than the run.
- `/usr` is bound whole. On WSL it brings the graphics driver's folders of the Windows side, read-only.
