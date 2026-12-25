# Distributed Software Factory

A hobby team pools its own laptops and model subscriptions to build one project from a
shared ticket backlog. Agents do the building; humans hold two gates (spec approval and
behavioral acceptance). Everything in between is machine-gated.

This repo is both the factory and its first project: every change under `factory/` goes
through the full lifecycle before the queue opens to anything else.

The design is [`docs/spec/SPEC-v0.2.txt`](docs/spec/SPEC-v0.2.txt).
Read it once; nothing below contradicts it, except on one point: no member's computer is registered
as a GitHub Actions runner. Every CI job runs on GitHub's own machines.

The build records of the factory (its folder `specs/` and its first tickets, T1 to T31) are not part of this repo, so a note that names `specs/...` or one of those tickets points to nothing here.

## Non-negotiables (from the spec)

- **Cheap.** One public GitHub repo, free Actions minutes on GitHub's own machines. No paid
  service, no shared API key.
- **Pull, not push.** Idle nodes claim work. No scheduler, no coordinator, no machine that
  must stay on. Every cross-node service is a GitHub Action or a git branch.
- **Control flow is code, judgment is models.** No model decides a claim, a gate verdict, a
  merge order, or a release.
- **Two human gates only:** spec approval (P1) and behavioral acceptance (P6).
- **Etiquette by mechanism.** Branch protection, claim TTLs, scoped tokens, a kill switch,
  quota caps. Nothing that matters lives only in `AGENTS.md`.
- **Your account stays yours.** Quota cap defaults to 40 % of your window and the node
  sleeps through your working day.

## Joining

Not open for joining yet; members come in through `/tank workshop`.

For a member who came in that way, the wizard is one command in a clone:

```sh
git clone https://github.com/wobblychair-workshop/software-factory
cd software-factory
claude            # then: /factory:join
```

The wizard probes your box, installs the pinned toolchain in safe mode, stores the
repo-scoped token you made, and commits your node manifest to the `nodes` branch. It
writes nowhere outside the clone and `~/.factory/`. `factory/skills/join/SKILL.md` documents
every step, and `/factory:run` (`factory/skills/run/`) starts one run loop per slot.

## Layout

| Path | What |
|---|---|
| `PROJECT.md` | Charter: what, scope, non-goals, done-means, license |
| `AGENTS.md` | Agent guidance. Untrusted by design; nothing enforced lives here |
| `CONTRIBUTING.md` | The way in; DCO; the `Assisted-by:` trailer |
| `SECURITY.md` | How to report a vulnerability in private |
| `CODEOWNERS` | `factory/`, `.adlc/`, `.github/`, `.claude/` need two humans |
| `factory/VERSION` | Nodes refuse to claim while behind this |
| `factory/RULES.md` | House rules, printed by the wizard |
| `factory/HALT` | Kill switch. **Absent on `main` = running.** Present = every loop sleeps |
| `factory/skills/` | `join`, `run`, `release` (a Claude Code plugin: `/factory:join` …) |
| `factory/bin/` | The deterministic code: claim, heartbeat, release, janitor, mirror, digest |
| `factory/nodes/` | Manifest schema only. Manifests live on the `nodes` branch |
| `factory/policy/` | Sandbox profiles, prosecution depth, quarantine list, branch rules as code |
| `factory/ledger/` | Verified prosecution findings (`findings.jsonl`), input to distill |
| `factory/fixtures/` | Synthetic data for heavy gates and previews |
| `.adlc/` | Ticket source of truth (ADLC sharded store; see ADR-0002) |
| `.github/workflows/` | Gates, janitor, mirror, digest, summoner, distill |
| `docs/adr/` | Decision records |

## Branches

`main` is the project. `nodes` is the live node registry (one JSON per node, heartbeat-
committed hourly, never merged to `main`). `ticket/<id>/<handle>` are build branches.
`flaky-history` holds test history. `refs/locks/*` are claim locks, not branches. Nothing
else is long-lived.

## Build order and status

| # | Step | Status |
|---|---|---|
| 1 | Clock + janitor, claim protocol, kill switch | **built; the owner's kit lines open** (`specs/factory-step1-v1`) |
| 2 | Join wizard and run loop (vetto, Ralon, dcg, cux) | **built (T17–T19); on the dev box the toy ticket is built, reviewed and merged in fleet's sandbox, passes tamperguard under vetto with the claim's rendered policy, and the loop held it at `scope-check-not-built` until step 3 built scope-check; every open ticket declares a rail; awaiting first join** (`specs/factory-step2-v1`, `specs/factory-step2-followups-v1`, `specs/factory-run-calls-v1`) |
| 3 | CI gates and merge queue with the `Depends-on:` hold | **built (T20–T31); `make sim` walks a ticket from the desk through the mirror, a node claim, a fleet build, the PR, every required gate on `pull_request` and on the first-party serial queue, the `Depends-on:` hold and tier order, the merge, to `completed` on main, plus 40 failure and class scenarios, each judged on the gate that should stop it; on the dev box the toy ticket reaches `pr-ready` on a local bare origin with its one trailered commit and attest note; the owner's kit lines open (the App, branch protection, the first live run)** (`specs/factory-step3-v1`) |
| 4 | Rail author charter, prosecution CLI, verifier wrapper, summoner, digest | queued |
| 5 | Preview, behavior diff, release | queued |
| 6 | Distill, calibration, observability page | queued |
| 7 | Open the queue to the real project | queued |

Nothing is safe without TTLs and a stop, so step 1 comes first.

## Testing

```sh
make test     # every tests/*.sh, offline, no keys
make lint     # shellcheck -S warning on every factory/tests shell file (required) + actionlint (best-effort)
```
