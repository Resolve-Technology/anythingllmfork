# Snyk container scan + Claude autofix on commit — Design

Date: 2026-06-18
Branch: sec/remediate-critical-high

## Goal

After every commit, build the AnythingLLM Docker image, run a Snyk container
scan, and — if unaccepted HIGH/CRITICAL vulnerabilities are found — run a
headless Claude review/fix loop that keeps fixing and re-scanning until the scan
is clean (or a safety cap is reached). Fixes are auto-committed.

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

## Claude fix prompt (summary)

Read `scan/snyk-container.json`; for each unaccepted HIGH/CRITICAL vuln apply the
upstream fix (bump the dependency per Snyk `fixedIn`/`upgradePath`) where one
exists; where none exists, add a documented `.snyk` ignore matching the existing
file's format (id, reason, ~6-month expiry). Do not run `git commit` — the runner
commits.

## Logs

`scan/.autofix/last-run.log` (appended each run).
