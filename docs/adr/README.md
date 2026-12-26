# Decision records

One file per decision, numbered. Desk disagreements become ADRs. Format: Status, Date,
Deciders, Context, Decision, Consequences. `adrs` (joshrotenberg/adrs) manages this
directory once the desk adopts it; until then, copy `0003-chassis.md` as the template.

| ADR | Decision | Status |
|---|---|---|
| [0001](0001-adopt-spec-v0.2.md) | Adopt SPEC v0.2 as the design | accepted |
| [0002](0002-adlc-sharded-ticket-store.md) | ADLC 1.12's sharded store is the ticket source of truth | accepted |
| [0003](0003-chassis.md) | The chassis | accepted |
| [0004](0004-halt-two-person-rule.md) | The HALT two-person rule GitHub cannot express | accepted |
| [0005](0005-run-loop-cli-reality.md) | The run-loop sketch against the real CLIs | proposed |
| [0006](0006-bwrap-shim-for-fleet-1-12-0.md) | A temporary bwrap shim for fleet 1.12.0: the canary (#1266) and a PID namespace for the tests' room; retires with a fleet that has both | accepted |
| [0007](0007-merge-queue.md) | The merge queue: GitHub's when the repo has one, else a first-party serial queue; ejection and the rebase strike | accepted |
| [0008](0008-workshop-folder-and-its-gate.md) | Small builds land in `workshop/<name>/`, and `make test` runs the gate that fits the change; the tests' room gets a `/dev`, `/proc` and `/tmp` of its own | accepted |
| [0009](0009-secret-scan.md) | What a push would make public is searched for secrets first, on the node; CI looks for the known forms | accepted |
| [0010](0010-the-reviewers-room.md) | fleet's reviewer runs in a read-only room of its own, with a login that cannot be renewed and one way out | accepted |
| [0011](0011-main-is-locked.md) | `main` and the tags are locked; the bot passes with a pull request only; the policy file says what GitHub holds | accepted |
| [0012](0012-the-sandbox-of-a-computer.md) | An agent of the tank and a node run in one sandbox: 8 GB, at most 100 GB, a network that leads out only | accepted |
