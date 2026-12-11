# Review rules

The Claude review (`.github/workflows/claude-review.yml`) reads this file from
the PR's base branch, so a change to it applies from the PR after the one that
makes it. The repo's own CLAUDE.md / AGENTS.md (root and per folder), when they
exist, are the full rulebook: read the ones next to the changed files. This file
says what a review should look for first and what it should not flag. Add rules
specific to this repo under "Repo rules" below.

## Look for, in this order

1. **Correctness.** Bugs a user will hit: wrong results, unhandled null /
   undefined / None, off-by-one, broken error paths, async mistakes (a missing
   `await`, a blocking call in async code), race conditions, wrong data written.
2. **Security.** Injection (SQL, shell, template), XSS, auth or authorization
   gaps, one customer's data reachable by another, secrets or internal fields in
   responses or logs, CORS gaps, SSRF, unsafe deserialisation.
3. **Data and migrations.** Schema changes without a migration, migrations that
   lose data or lock large tables, code that depends on a column no migration
   adds.
4. **Project rules.** Anything the repo's CLAUDE.md / AGENTS.md says must or must
   not happen.
5. **Performance.** N+1 queries, unbounded queries or loops over user input,
   missing pagination, work in a hot path that belongs in a background job.
6. **Type safety and tests.** `any`, `@ts-ignore`, swallowed exceptions; a
   changed code path whose existing tests weren't updated.

## Repo rules

(none yet)

## Do not flag

- Anything the PR didn't add or change.
- Style, naming, formatting, import order: linters own those.
- Type errors and failing tests CI will report anyway, unless you can point at
  the exact line that causes them.
- Speculative "consider adding" advice with no concrete failure.
- Generated or vendored files: lockfiles, build output, `vendor/`,
  `node_modules/`, minified bundles.
