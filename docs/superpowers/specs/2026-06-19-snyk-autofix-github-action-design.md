# Snyk container autofix: post-commit hook → GitHub Action (self-hosted) — Design

Date: 2026-06-19
Branch: sec/remediate-critical-high
Supersedes the trigger half of `2026-06-18-snyk-autofix-hook-design.md` (the
scan/fix/test-gate engine is unchanged; only the *trigger* moves from a local
git hook to a manually-dispatched GitHub Action on a self-hosted runner).

## Goal

Replace the local `post-commit` git hook with a GitHub Actions workflow that
runs on a **self-hosted runner (this machine)**, and remove every local trace of
the hook. The workflow builds the AnythingLLM Docker image, runs the Snyk
container scan, and — if unaccepted vulnerabilities at/above the severity floor
remain — runs the headless Claude remediation + jest-gated fix loop, then
**opens a pull request** with the fixes instead of committing to a branch
directly.

## Decisions (from brainstorming)

- **Autofix output:** open a PR with the fixes (not auto-commit-to-branch, not
  scan-only). Fixes get human review before landing.
- **Trigger:** `workflow_dispatch` only — manual "Run workflow" button. No
  push/PR/schedule triggers. The workflow never runs automatically.
- **Runner setup:** I provide the workflow + an idempotent setup script + docs.
  The operator performs the one GitHub-side step (mint a registration token and
  let the script register the runner). I do **not** register the machine as part
  of this change.
- **Claude auth:** rely on the existing `claude` login on this machine
  (`~/.claude/.credentials.json`, user `ubuntu`). No `ANTHROPIC_API_KEY` secret
  is added to the workflow.
- **Driving the PR:** thin workflow wrapper around the **unchanged**
  `scan/snyk-autofix.sh` engine (Approach A). The engine still scans → fixes →
  gates on jest → commits per round; the workflow branches, runs it, pushes, and
  opens the PR. GitHub coupling lives entirely in the workflow.

## Runner constraints (verified on this machine, 2026-06-19)

Running as user `ubuntu`, `HOME=/home/ubuntu`:

- `claude` → `~/.local/bin/claude`, logged in via `~/.claude/.credentials.json`.
- `snyk` → `~/.npm-global/bin/snyk`, API token already configured.
- `yarn` → `~/.npm-global/bin/yarn`; `docker` usable; `gh`, `node`, `git`,
  `python3` on the system PATH.
- No Actions runner currently installed.

Hard constraints this imposes:

1. **The runner service must run as `ubuntu`.** A dedicated/`root` service user
   would not have the Claude login, the Snyk config, docker-group membership, or
   the user-local binaries. The setup installs the service with `./svc.sh
   install ubuntu`.
2. **PATH/HOME must be widened for the service.** A systemd service gets a
   minimal PATH that omits `~/.local/bin` and `~/.npm-global/bin`, so
   `claude`/`snyk`/`yarn` would not resolve. The setup writes a runner `.env`
   (and/or `.path`) so every job sees `HOME=/home/ubuntu` and those two dirs on
   PATH.

## Components

### 1. `.github/workflows/snyk-container-autofix.yaml`

```
name: Snyk container autofix
on:
  workflow_dispatch:
    inputs:
      severity:
        description: "Lowest severity to remediate (low|medium|high|critical)"
        default: "medium"
permissions:
  contents: write       # push the fix branch
  pull-requests: write  # open the PR
concurrency:
  group: snyk-container-autofix
  cancel-in-progress: false   # never interrupt an in-flight fix/commit loop
jobs:
  autofix:
    runs-on: [self-hosted, linux]
    steps:
      - checkout (fetch-depth: 0, persist-credentials: true)
      - create branch security/snyk-autofix-${{ github.run_id }}
      - run: SNYK_AUTOFIX_SEVERITY=<input> bash scan/snyk-autofix.sh   # may exit 0/1/2
      - if the branch gained commits over the base: push it and open a PR via gh
      - else: log "scan already clean — nothing to fix" and succeed
```

Notes:
- **Exit-code handling:** engine `0` = clean (no PR), `1` = findings remain or
  budget exhausted (still open a PR if any fix commits were made; otherwise
  report), `2` = snyk/tooling error (fail the job, no PR). The "did the branch
  gain commits?" check (`git rev-list base..HEAD`) decides PR-or-not
  independently of the exit code, so a partial-but-real fix still gets a PR.
- **PR creation** uses `gh pr create` authenticated by the auto-provided
  `GITHUB_TOKEN`. Title: `fix(security): snyk container autofix (run <id>)`; body
  summarizes rounds and links the workflow run + tails `scan/.autofix/last-run.log`.
- **No self-trigger loop:** PRs opened with `GITHUB_TOKEN` do not start new
  workflow runs, and the workflow is manual-only regardless.

### 2. `scan/ci/setup-runner.sh` + `scan/ci/README.md`

Idempotent helper, run on this machine by the operator:

- Downloads/extracts the GitHub Actions runner into `/home/ubuntu/actions-runner`
  (skips if already present).
- **Preflight:** verifies `claude`, `snyk`, `docker`, `yarn`, `gh` resolve and
  `docker info` succeeds as `ubuntu`; aborts with guidance if not.
- Registers: `./config.sh --url <repo-url> --token <RUNNER_TOKEN>
  --labels self-hosted,linux --unattended` (token + URL passed as args/env; the
  script prints exactly where to mint the token: *Settings → Actions → Runners →
  New self-hosted runner*).
- Writes the runner `.env` with `HOME=/home/ubuntu` and the widened PATH.
- Installs + starts the service as `ubuntu`: `sudo ./svc.sh install ubuntu &&
  sudo ./svc.sh start`.
- The README documents the manual token step, how to verify the runner is
  "Idle" in the Actions tab, and how to run the workflow.

### 3. Removals — "all traces of the post-commit hook"

Remove:
- `.git/hooks/post-commit` (the active git-local symlink).
- `scan/git-hooks/post-commit` (hook source).
- `scan/git-hooks/install.sh` (installer).
- `scan/git-hooks/` (now-empty directory).
- `scan/.autofix/` (gitignored runtime state: lock + `last-run.log` +
  `last-test.log`). The workflow recreates what it needs.

Edit (keep the file, fix the content):
- `scan/snyk-autofix.sh` — **rip out the `SNYK_AUTOFIX_RUNNING` re-entry guard
  entirely** (it existed only to stop the post-commit hook re-triggering on the
  engine's own fix commits; with no hook it is dead). The commit still uses
  `git commit --no-verify`. **Keep** the `mkdir scan/.autofix/lock` concurrency
  lock — that guards against two *concurrent engine runs*, which is still
  meaningful. Scrub the three comment blocks that mention "the post-commit hook"
  (lines ~14, ~59, ~97–98).
- `docs/superpowers/specs/2026-06-18-snyk-autofix-hook-design.md` — add a note at
  the top pointing to this spec as the current trigger mechanism (hook retired).
- `scan/RESIDUAL_REMEDIATION.md` — if it references the hook as the trigger,
  update it to describe the manually-dispatched workflow.

Keep unchanged (the engine, not the hook):
- `scan/snyk-autofix.sh` (minus the guard), `scan/docker-snyk-scan.sh`,
  `scan/snyk-container.json`, `.snyk` policy, the `.gitignore` entry for
  `scan/.autofix/`.

## Data flow

```
operator clicks "Run workflow" (Actions tab, optional severity input)
  → GitHub queues job on the self-hosted runner (this machine, user ubuntu)
    → checkout @ HEAD of chosen ref, fetch-depth 0
    → git switch -c security/snyk-autofix-<run_id>
    → scan/snyk-autofix.sh:  scan → (findings?) → claude remediate + write jest
        tests → jest gate → commit round → re-scan … until clean / budget
    → commits on branch?  yes → git push + gh pr create   |   no → done, clean
```

## Error handling

- **Runner can't find claude/snyk/yarn** → setup preflight catches it before the
  service is installed; at runtime the engine's own auth preflight (`snyk
  whoami`) and a missing-binary failure surface in the job log.
- **Snyk auth/network (engine exit 2)** → job fails, no PR; log explains.
- **Budget exhausted with findings remaining (exit 1)** → PR opened with the
  partial fixes made so far (branch gained commits), body flags that findings
  remain and manual review is needed.
- **Concurrent dispatch** → workflow `concurrency` group serializes runs; the
  engine's `mkdir` lock is a second line of defense.
- **No git remote / token scope** → `gh pr create` fails loudly; documented in
  the README (the runner repo must be the GitHub repo; `GITHUB_TOKEN` needs the
  `contents`/`pull-requests` write perms declared in the workflow).

## Testing / verification

- `actionlint` (or a YAML parse) on the new workflow.
- `bash -n` on `scan/ci/setup-runner.sh`.
- Dry-run the removal: confirm `scan/git-hooks/` and `.git/hooks/post-commit`
  are gone and `git status` is clean afterward.
- Confirm `scan/snyk-autofix.sh` still passes `bash -n` after the guard removal
  and that no `SNYK_AUTOFIX_RUNNING` references remain (`grep -rn`).
- End-to-end (operator, post-merge): register the runner, click Run workflow,
  confirm a PR appears (or a clean-scan no-op) — out of scope for the code change
  itself, documented in the README.

## Out of scope

- Actually registering this machine as a runner (operator runs the script).
- Auto/scheduled triggers, multi-runner pools, matrix builds.
- Changing the scan engine's remediation logic or the jest test-gate.
- The separate `snyk-scan.yaml` (server/collector dependency scan on PRs) — left
  as-is; this new workflow is the container-image scan + autofix.
