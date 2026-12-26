---
name: run
description: Start the factory run loops on this node (one loop per slot). The loop is a shell script, factory/bin/run.sh, not an agent; this skill only starts it and explains its outcomes and reason codes. Use when a member says "start my node", "run the factory", or runs /factory:run.
---

# /factory:run

**Status: built (build order step 2, ticket T9). The loop is `factory/bin/run.sh`; never do its
steps by hand.** It codes to the real CLIs as `docs/adr/0005-run-loop-cli-reality.md` records them,
not to SPEC-v0.2's run-loop sketch.

**It runs in this computer's sandbox and nowhere else** (ADR-0012). Outside it `run.sh` ends with exit 2 and one line that
names `sandbox.sh setup`; it claims and pushes nothing. `factory/bin/sandbox.sh status` says `ready` or what is missing.
The sandbox has 8 GB of memory, at most 100 GB of disk and every core, for all slots together. The node's clone and
`~/.factory` lie in `~/agent-sandbox/node`, which is the home inside. `sandbox.sh` itself is started from a second clone
that lies outside, because what runs inside could change a script that lies inside. So each command below is started like
this, from the root of the node's clone (`CLONE_OUTSIDE` is the second clone):

```
cd ~/agent-sandbox/node/software-factory
"$CLONE_OUTSIDE"/factory/bin/sandbox.sh node -- factory/bin/run.sh --slot 1 --apply --once
```

To type several, open a shell inside first: `"$CLONE_OUTSIDE"/factory/bin/sandbox.sh node -- bash`. What still runs in
the background there ends with that shell. The commands, as they read inside:

```
. ~/.factory/env                                   # join.sh --apply wrote it: PATH, FACTORY_MANIFEST
factory/bin/run.sh --slot 1                        # dry run: governor verdict + what it would claim; writes nothing
factory/bin/run.sh --slot 1 --apply --once         # one iteration, then exit
factory/bin/run.sh --slot 1 --apply                # the loop, forever
```

Run it from the root of your clone. One loop per slot (`slots` in your manifest):

```
. ~/.factory/env
slots="$(jq -r .slots "$FACTORY_MANIFEST")"
for s in $(seq 1 "$slots"); do
  factory/bin/run.sh --slot "$s" --apply >>"$HOME/.factory/run/slot-$s.out" 2>&1 &
done
wait                                               # the loops live as long as this shell does
```

A second loop on a slot that already has one is refused (exit 2). A slot beyond the manifest's
`slots` is refused. Stop a loop with `kill <pid>` (its pid is in `~/.factory/run/slot-N.mutex/pid`);
a paused claim survives the restart (see "Paused" below). Before taking the box offline for more
than a day, run `/factory:release`.

Flags: `--apply` (without it nothing is written), `--once`, `--max-iterations K`, `--json` (one JSON
line per iteration on stdout). Exit 0 done (`--once`, `--max-iterations`); 2 this is not the sandbox, the governor refused,
or the slot stopped at a gate; 1 an operational error or a fleet failure that needs a human.

## One iteration

1. **Governor** (`governor.sh --json --apply`, one at a time per node): version and adapter pins,
   the hourly `nodes` heartbeat, `factory/HALT`, quiet hours, quota (`cux usage show`).
   `refuse` stops the loop (exit 2); `sleep` naps; `claim` goes on.
2. **Claim** (`claim.sh --apply`, the git-ref lock protocol). Nothing claimable → nap 10 min. The
   Issue's `Ticket: <id>` line names the ticket.
3. **Fetch** `origin main` and `origin ticket/<id>/*`.
4. **Worktree** `.worktrees/<id>`, detached: at the newest lapsed `ticket/<id>/*` branch if one
   exists (its outcome trailers, commits and files go to fleet as `--dead-end-file`,
   but not at fleet 1.12.0, which cannot read that file), else at
   `origin/main`. `agent.lock` is rendered from the ticket's `rails` (`lib/ralon-lock.sh`).
5. **Build**:
   ```
   ralon run -C <worktree> -- npx -y @adlc/cli@1.12.0 fleet run --tickets <id> --concurrency 1 \
     --no-pr --no-complete --base <sha> --adapter <adapter> --max-strikes <n> --wall-clock-minutes <m> \
     --pre-strike-argv '["<abs>/factory/bin/quota-gate.sh"]' --pre-strike-env <json> \
     --model-plane-egress allowlist [--dead-end-file <wt>/.factory-run/dead-end.md] --json
   ```
   Strikes and minutes come from `factory/policy/budget.json` by the ticket's weight (light 2 / 45,
   heavy 3 / 120). fleet sandboxes its own build/test steps (bwrap) and model turns (egress
   allowlist); vetto cannot wrap fleet (ADR-0005), so vetto + `build.toml` wraps the loop's own
   tamperguard step instead.
6. **Case on fleet's reason**, then remove the worktree (except while paused):

| fleet says | outcome | what the loop does |
|---|---|---|
| success (`exitCode 0`, `reason null`, `merged ≥ 1`) | `built` | one trailered commit of fleet's tree on the merge-base with main; tamperguard (under vetto), `rails-proof.sh` and `scope-check.sh` on that range (the helper CI's gates call); all pass → the attest note, push `ticket/<id>/<handle>` and the note in one atomic push, open the PR, comment on the Issue, then hand the claim to the PR: the Issue goes `in-review` and the lock is released. A PR that cannot be opened keeps the lock for one retry, then goes to the desk (`pr-open-failed`) |
| success, tamperguard says tamper / a rail edit / a scope failure | `desk`, reason `tamper` / `rails-fail` / `scope-fail` | label `needs-desk`, comment, release, nothing pushed |
| success, tamperguard, rails-proof, scope-check or the attest note fails to run | `released`, reason `tamperguard-error` / `rails-proof-error` / `scope-check-error` / `attest-error` | release, comment, the slot stops (exit 1) |
| `quota-paused`, `wall-clock` | `paused` | push the partial branch, heartbeat the lock, keep the worktree; the next iteration re-runs the identical fleet argv there (fleet resumes). Nap 10 min after quota, none after wall-clock. The 4th pause of one claim is handled as strikes-exhausted |
| `strikes-exhausted`, `flail` | `desk` | push the branch, label `needs-desk`, comment, release |
| `review-unavailable` | `released` | release, no comment, nap 30 min |
| `lock-held`, `ticket-blocked`, `mirror-fetch-failed` | `released` | release, comment the reason, nap 10 min |
| anything else (`preflight`, `quarantined`, `dispatch-refused`, …, unreadable output, no merge) | `released` | release, comment the reason, **the slot stops (exit 1)**: re-claiming would repeat it |

A paused claim's lock is heartbeated whenever `claim.heartbeatMinutes` have passed; if the janitor
took it meanwhile, the outcome is `lock-lost` and the loop cleans up without re-claiming. A nap is
at most one hour (`governor.nodeHeartbeatMinutes`); then the governor is asked again.

## Where things live

- `~/.factory/run/ledger.jsonl`: one JSON line per iteration (slot, iteration, outcome, reason,
  ticket, Issue, base, fleet run id and strikes, gate verdicts, actions, sleep).
- `~/.factory/run/logs/<run_id>.*`: fleet's own JSON and stderr, tamperguard's findings, git and gh
  errors. **These stay on this box.**
- `~/.factory/run/slot-N.json`: a paused claim (Issue, ticket, worktree, the saved fleet argv). Remove
  it only after releasing the lock yourself.

## Transcripts never leave the node (I8)

Everything the loop sends out (commit messages, PR bodies, Issue comments, the ledger) is rendered
from ids, reason codes, strike counts, adapter names, shas and gate-manifest hashes only. fleet's
free-text reasons and warnings, tamperguard's findings and every transcript stay in
`~/.factory/run/logs/`. A fleet reason that is not a plain code is sent as `unrecognized`. Token
counts are `null`: fleet 1.12.0 does not report them.
