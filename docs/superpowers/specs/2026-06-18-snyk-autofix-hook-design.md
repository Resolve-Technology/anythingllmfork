# Snyk container scan + Claude autofix on commit — Design

> **Superseded (2026-06-19):** the `post-commit` hook trigger described here was
> replaced by a manually-dispatched GitHub Action on a self-hosted runner. See
> `2026-06-19-snyk-autofix-github-action-design.md`. The scan/fix/test-gate
> engine below is unchanged.

Date: 2026-06-18
Branch: sec/remediate-critical-high

## Goal

After every commit, build the AnythingLLM Docker image, run a Snyk container
scan, and — if unaccepted vulnerabilities at or above the configured severity
floor are found — run a headless Claude review/fix loop that keeps fixing and
re-scanning until the scan is clean (or a safety cap is reached). Fixes are
auto-committed. The severity floor defaults to **medium** (covers
medium + high + critical); override with `SNYK_AUTOFIX_SEVERITY`.

## Decisions

- **Trigger:** `post-commit` (non-blocking). The commit always succeeds; the
  scan + fix loop runs detached in the background.
- **Loop:** capped at `MAX_ITERS=5` iterations of `scan → claude fix → commit →
  re-scan`. Stops early when the scan is clean or when Claude makes no changes.
- **Fixes:** auto-committed as separate `fix(security): ...` commits.
- **Claude permissions:** `claude -p ... --dangerously-skip-permissions` (must
  edit files and run snyk/docker unattended).
- **Distribution:** runner + hook source committed to the repo; the active
  `.git/hooks/post-commit` is a local symlink installed by `install.sh`.

## Components

1. `scan/snyk-autofix.sh` — the runner (scan/fix/commit loop, lock, cap).
2. `scan/git-hooks/post-commit` — fires after each commit; launches the runner
   detached, then returns immediately. Skips if a run is already in progress.
3. `scan/git-hooks/install.sh` — symlinks the hook into `.git/hooks/post-commit`.
4. `.gitignore` — ignores `scan/.autofix/` (lock + logs).

## Re-entry guard (critical)

A post-commit hook that auto-commits fixes would otherwise retrigger itself
forever. Guards:

- The runner takes an atomic lock (`mkdir scan/.autofix/lock`) for its whole
  lifetime; the hook exits early if the lock exists, so commits made *during* a
  run never launch a new runner.
- The runner sets `SNYK_AUTOFIX_RUNNING=1` in the environment of every
  `git commit` it makes; the hook also honors that as a belt-and-suspenders skip.

## Exit-code handling (from docker-snyk-scan.sh)

- `0` clean → stop, success.
- `1` unaccepted vulns → run Claude fix, commit, re-scan. (Verified against the
  JSON `ok`/`vulnerabilities` fields to distinguish a real finding from a build
  failure.)
- `2` snyk auth/network, `3` missing deps, other → abort the loop with a logged
  message (not auto-fixable).

## Test gate (added)

Auto-applied dependency fixes — especially major-version bumps — can pass the
Snyk scan yet break runtime behavior. So before committing a fix, the runner
gates it on jest tests:

1. **Remediate:** Claude applies the dep fix/`.snyk` ignore AND writes a focused
   jest regression test (under `server/__tests__/` or `collector/__tests__/`,
   following existing conventions) that exercises how this codebase uses each
   changed dependency, so a breaking change fails the test. Tests are mocked and
   run offline.
2. **Gate:** run jest scoped to the new/changed test files (`--runTestsByPath`)
   plus existing tests related to changed source (`--findRelatedTests`). Output
   captured to `scan/.autofix/last-test.log`.
3. **On pass:** commit the fix **and** the tests together, then re-scan.
4. **On fail:** feed the jest output back to Claude to fix the regression (the
   upgrade, our code, or a wrong test), re-run the gate. This shares the
   `MAX_ITERS` budget with remediation (`attempt` counter). Commit only once
   green; if the budget is exhausted with tests still red, do NOT commit — leave
   the working tree for manual review and exit 1.

Tests run on the host via `yarn test` (jest 29, root `package.json` `"test"`),
not inside Docker — no Prisma/env setup needed for unit tests.

## Claude fix prompt (summary)

Read `scan/snyk-container.json`; for each unaccepted vuln (medium and above) apply the
upstream fix (bump the dependency per Snyk `fixedIn`/`upgradePath`) where one
exists; where none exists, add a documented `.snyk` ignore matching the existing
file's format (id, reason, ~6-month expiry). Do not run `git commit` — the runner
commits.

## Logs

`scan/.autofix/last-run.log` (appended each run).
