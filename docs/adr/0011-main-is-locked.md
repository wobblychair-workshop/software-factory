# ADR-0011: main and the tags are locked, and the policy file says what GitHub holds

- Status: accepted 2026-12-26
- Date: 2026-12-26
- Deciders: the owner, by the go of 2026-12-24 for the plan that names this lock (K44, K61).

## Context

Members of the workshop may write to this repo, because their computers push builds. Without a lock each of them,
and every token that a computer holds, could push to `main` or merge into it. `factory/policy/branch-protection.json`
described rules for a repo with a merge queue and required reviews. They were never set here.

## Decision

1. **Ruleset `main`:** nobody updates `main`. Two ways round it. The workshop's bot passes when it merges a pull
   request, and only then (`bypass_mode: pull_request`): its tokens cannot push there. The repo's one deploy key passes
   always, because GitHub knows no other mode for a key. It is a secret of the environment `main`, which only a job on
   `main` can read, and `post-merge.yml` pushes the commit that completes a ticket with it.
2. **Ruleset `tags`:** nobody makes, moves or deletes a tag. The factory makes none. GitHub refuses the pull-request
   mode for tag rulesets, so the bot has no way round this one.
3. **No ruleset asks for a check or a review.** The workshop's desk reads the gates before it merges. A stop
   (`factory/HALT`) must not wait for them, and `owners` cannot be green while CODEOWNERS names a team. The policy lists
   the gates under `merge_checks`.
4. **The policy file says what is set, not what somebody wished.** `apply-branch-protection.sh --check --github` compares
   it with GitHub and only reads; the suite does the same with a stored answer. The rules for a merge queue stay in the
   simulation's copy, `tests/sim/desk/factory/policy/branch-protection.json`, for the day there is one (ADR-0007).

## Consequences

- A member can open a pull request and cannot merge it. Only the bot merges.
- Whoever holds the bot's token can merge a pull request with red gates. The desk's own look is what stops that.
- `halt.yml` cannot put `factory/HALT` on `main`. The real stop is a pull request that the bot merges (`factory/RULES.md`).
- To change a rule: change it on GitHub and in the policy file, run `lock-check.yml` by hand, then the check of point 4.
