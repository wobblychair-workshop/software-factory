# ADR-0004: GitHub cannot express "zero approvals to add factory/HALT, two to remove it"

- Status: accepted 2026-10-25 (option A now, option D at build order 3; RULINGS.md Q2); amended
  2026-10-27: C and D built (specs/factory-step3-v1 TB10)
- Date: 2026-10-24
- Deciders: the owner

## Context

SPEC-v0.2 "Kill switch": anyone with write access adds `factory/HALT` with a one-line PR that
"needs no review"; removing it needs two approvals, "which the branch rules express as a
required-reviewers rule keyed on deletion". The scaffold's `branch-protection.json` wrote this
as a ruleset with `"path_filter": {"paths": ["factory/HALT"], "on": "deletion"}`.

Measured on 2026-10-24 (the commands are in `specs/factory-step1-v1/records/TB2.md`):

1. No GitHub rule is keyed on file deletion. Ruleset rules (REST "Create a repository
   ruleset") have no `path_filter`. The nearest rules are:
   - `pull_request.parameters.required_reviewers`: `[{file_patterns, minimum_approvals,
     reviewer: {id, type: "Team"}}]`. It keys on changed files, so adding HALT would need the
     same approvals as removing it. Docs: "This rule is not available on user-owned
     repositories as they do not contain teams."
   - `file_path_restriction` is a push-ruleset rule. It blocks every push that changes the
     path, add and delete alike.
2. The repo this was measured on is user-owned: `gh api repos/<owner>/<repo> --jq .owner.type` →
   `User`.
3. Classic protection's `required_approving_review_count: 1` with `require_code_owner_reviews`
   applies to every PR into `main`. Adding HALT therefore needs one code-owner approval.
4. Only one human owns the repo (PROJECT.md "Who"). So nobody can satisfy a two-approval rule
   on HALT today, whatever expresses it.

## Decision (interim, shipped by ticket T2)

- `factory/policy/branch-protection.json` holds only real REST fields. `apply-branch-protection.sh`
  refuses any other field with exit 2, so a made-up rule can never look enforced.
- The asymmetry goes into the policy's `unexpressed` list. Every run of the script, dry or
  applied, prints it as `NOT EXPRESSIBLE ... not enforced`.
- Until this ADR is decided, HALT follows the plain CODEOWNERS rule: **one code-owner approval
  to add it, and one to remove it.** The CODEOWNERS line stays, so the code owner remains the
  required reviewer for both.
- None of this changes the halt itself. `halt-check.sh` reads `factory/HALT` from `origin/main`
  however it got there, and the summoner fires on the `factory:halt` label and on a push that
  touches the file.

## Options (for the owner)

- **A. Keep the interim.** No change. Setting a halt waits for a code-owner approval, so the
  stop is slower than the spec intends. Removing it needs one person, not two.
- **B. Move the repo to an organization with a `factory-owners` team** (at least two members;
  the bus-factor rule already asks for two org owners before the queue opens). Add a ruleset
  `pull_request` rule with `required_reviewers: [{file_patterns: ["factory/HALT"],
  minimum_approvals: 2, reviewer: {type: "Team", id: <team id>}}]`. Removing HALT then needs
  two approvals. Adding it also needs two, so B alone makes halting harder.
- **C. Halt without a PR.** A `halt` workflow (`workflow_dispatch`, so any write-access member
  can run it) commits `factory/HALT` with a GitHub App token. That App is the only bypass
  actor on the PR rule (a ruleset `bypass_actors` entry, or classic protection's
  `bypass_pull_request_allowances.apps`). Adding HALT then needs zero approvals. It needs an
  App, a stored private key, and a workflow that build order 1 does not include.
- **D. A required check `gates / halt-guard`.** It fails a PR that deletes `factory/HALT`
  unless the PR has at least two approvals, and it re-runs on `pull_request_review`. This
  works on a user-owned repo. It is a gate body, so it belongs to build order 3.

The loop recommends **A now and B + C once the organization exists**. B + C is the only
combination that gives the spec's exact asymmetry. D can stand in for B on a user-owned repo.

## Ruling (2026-10-25)

The owner picked **A now, D at build order 3** (specs/factory-step1-v1/RULINGS.md, Q2). The interim
stands: one code-owner approval to add HALT and one to remove it. Build order 3 adds the required
check `gates / halt-guard`, which fails a PR deleting `factory/HALT` without two approvals. B and
C stay open for when an organization with two or more owners exists.

## Update (2026-10-25, step-2 ruling Q2, ticket T13)

Step-2 ruling Q2 (`specs/factory-step2-v1/RULINGS.md`) moved every classic protection rule on
`main` into the ruleset `main` in `factory/policy/branch-protection.json`, so the factory App's
bypass covers them; classic protection is now empty, and `apply-branch-protection.sh` deletes one
it finds. Context point 3 now reads: the ruleset's `pull_request` rule (`required_approving_review_count:
1`, `require_code_owner_review: true`) applies to every PR into `main`.

**The interim is unchanged:** one code-owner approval to add `factory/HALT` and one to remove it.
The ruleset restates it (its `_halt` note) and the policy's `unexpressed` entry still prints on
every run. One new fact: the factory App, the ruleset's only bypass actor when `FACTORY_APP_ID` is
set, can push to `main` without a review, so it can add or delete `factory/HALT` too. Only
post-merge holds the App token, and it pushes its completion commit only. Option C above is the
same mechanism used on purpose.

## Amendment (2026-10-27, specs/factory-step3-v1 TB10, ticket T29): C and D are built

The step-3 spec (TB10) orders "halt-guard job and halt.yml per ADR-0004 option C", so build order
3 ships **D and C together**, on the user-owned repo:

- **D:** `gates.yml` job `halt-guard` (`factory/bin/halt-guard.sh`), a required check named by its
  bare job id (records/TB0.md of specs/factory-step3-v1, (b)), on `pull_request` and the queue
  path. It fails a PR whose BASE...HEAD deletes `factory/HALT` unless two distinct code owners of
  `factory/HALT` in the base's CODEOWNERS approved the PR's current head; the author never counts.
  `owners-check.sh --only factory/HALT` counts, not GitHub: the ruleset requires zero approvals
  (below), and GitHub counts one owner per path anyway. `reviews.yml` re-runs the job on every
  submitted or dismissed review. Adding or editing HALT passes.
- **C:** `.github/workflows/halt.yml`. A collaborator with write access dispatches it, or puts the
  label `factory:halt` on an Issue or a PR. `halt-guard.sh --add` commits `factory/HALT` straight
  onto `main` on the App token (the ruleset's only bypass actor) as `github-actions[bot]`, so a
  halt never waits for a review, a check or the queue. The workflow checks out main only, never a
  PR head. Without the App it runs `--dry-run` and says so. A dispatch has no Issue to label, so
  only the label path leaves a `factory:halt` label behind.
- **The interim ends when the desk lands TB10's note** (I15: `factory/policy/**` is the desk's).
  The note is `tests/sim/desk/factory/policy/branch-protection.json`: zero required approvals,
  code-owner review, last-push approval, and the bare job ids. Until it lands, main's policy keeps
  the interim's one approval, and its `gates / <job>` contexts match no check run.
- **Two owners:** the root CODEOWNERS names one owner. Until a second one is added there, a HALT
  removal (and every PR touching `factory/**`, `.adlc/**`, `.github/**`, `.claude/**` or
  CODEOWNERS, gated by `owners`) cannot merge. That is the spec's rule (the owner's kit). The
  CODEOWNERS comment about this ADR still describes the interim. CODEOWNERS is outside T29's
  scope, so the desk updates it with the second owner.

B stays open for when an organization exists.

## Consequences

- The spec's two-person rule for lifting a halt is not enforced on GitHub until B or D lands.
  `slb` was already deferred by the spec, so for now the rule is a policy line and nothing more.
- Related, unverified: GitHub's merge queue may be limited to organization-owned repos. The
  docs fetched on 2026-10-24 did not state its availability. The first `--apply` on the real
  repo settles it: the POST of ruleset `main`, which carries the `merge_queue` rule, either
  succeeds or returns 422.
