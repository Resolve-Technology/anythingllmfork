# Snyk Autofix: post-commit hook → self-hosted GitHub Action — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the local `post-commit` git hook with a manually-dispatched GitHub Actions workflow on a self-hosted runner that runs the existing Snyk container scan + Claude autofix engine and opens a PR with the fixes, and remove every local trace of the hook.

**Architecture:** A thin `workflow_dispatch` workflow (`runs-on: [self-hosted, linux]`) checks out, branches, runs the **unchanged** `scan/snyk-autofix.sh` engine (scan → Claude fix → jest gate → commit per round), then pushes the branch and opens a PR via `gh`. A documented, idempotent `scan/ci/setup-runner.sh` registers this machine as a runner under user `ubuntu`. The hook source, installer, active symlink, and runtime state dir are deleted; `scan/snyk-autofix.sh` loses its now-dead `SNYK_AUTOFIX_RUNNING` re-entry guard.

**Tech Stack:** GitHub Actions (`workflow_dispatch`), bash, `gh` CLI, GitHub Actions self-hosted runner, systemd service. The scan engine is bash + Snyk CLI + Docker + headless `claude -p` + jest (all unchanged).

## Global Constraints

- The self-hosted runner MUST run as user `ubuntu` (`HOME=/home/ubuntu`) — only that user has the Claude login (`~/.claude/.credentials.json`), Snyk token, docker-group access, and the user-local `claude`/`snyk`/`yarn` binaries.
- The runner service env MUST set `HOME=/home/ubuntu` and a PATH including `/home/ubuntu/.local/bin` and `/home/ubuntu/.npm-global/bin` (systemd strips these, breaking `claude`/`snyk`/`yarn`).
- The workflow is `workflow_dispatch` ONLY — no push/PR/schedule triggers.
- Autofix output is a PR (never a direct commit/push to the dispatched branch).
- Keep the engine's `mkdir scan/.autofix/lock` concurrency lock; remove ONLY the `SNYK_AUTOFIX_RUNNING` guard.
- Keep `scan/snyk-autofix.sh`, `scan/docker-snyk-scan.sh`, `scan/snyk-container.json`, `.snyk`, and the `scan/.autofix/` `.gitignore` entry. Delete only hook artifacts.
- Workflow labels (`self-hosted,linux`) MUST match the runner registration labels.

---

### Task 1: Create the GitHub Actions workflow

**Files:**
- Create: `.github/workflows/snyk-container-autofix.yaml`

**Interfaces:**
- Consumes: `scan/snyk-autofix.sh` (existing engine; reads `SNYK_AUTOFIX_SEVERITY` env, exits `0`=clean, `1`=findings/budget, `2`=tooling error; commits fix rounds to current branch via `git commit --no-verify`). Writes log tail to `scan/.autofix/last-run.log`.
- Produces: a workflow named "Snyk container autofix" runnable from the Actions tab; on success either opens a PR `security/snyk-autofix-<run_id>` → dispatched branch, or no-ops when the scan is clean.

- [ ] **Step 1: Write the workflow file**

Create `.github/workflows/snyk-container-autofix.yaml` with exactly:

```yaml
name: Snyk container autofix

on:
  workflow_dispatch:
    inputs:
      severity:
        description: "Lowest severity to remediate"
        default: "medium"
        type: choice
        options:
          - low
          - medium
          - high
          - critical

permissions:
  contents: write
  pull-requests: write

concurrency:
  group: snyk-container-autofix
  cancel-in-progress: false

jobs:
  autofix:
    runs-on: [self-hosted, linux]
    env:
      GH_TOKEN: ${{ github.token }}
      SNYK_AUTOFIX_SEVERITY: ${{ inputs.severity }}
    steps:
      - name: Checkout
        uses: actions/checkout@v4
        with:
          fetch-depth: 0
          persist-credentials: true

      - name: Create fix branch
        id: branch
        run: |
          base="$(git rev-parse HEAD)"
          branch="security/snyk-autofix-${{ github.run_id }}"
          git config user.name "github-actions[bot]"
          git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          git switch -c "$branch"
          echo "base=$base" >> "$GITHUB_OUTPUT"
          echo "branch=$branch" >> "$GITHUB_OUTPUT"

      - name: Run Snyk container scan + Claude autofix loop
        id: autofix
        run: |
          set +e
          bash scan/snyk-autofix.sh
          rc=$?
          echo "exit=$rc" >> "$GITHUB_OUTPUT"
          echo "Engine exited with code $rc"

      - name: Open pull request if fixes were committed
        run: |
          base="${{ steps.branch.outputs.base }}"
          branch="${{ steps.branch.outputs.branch }}"
          if [ -z "$(git rev-list "$base"..HEAD)" ]; then
            echo "No fix commits produced (scan clean or no committable change). Nothing to PR."
            exit 0
          fi
          git push --set-upstream origin "$branch"
          tail_log="$(tail -n 60 scan/.autofix/last-run.log 2>/dev/null || true)"
          body="$(printf 'Automated Snyk container scan + Claude autofix.\n\nEngine exit code: %s (0=clean, 1=findings/budget remain, 2=tooling error)\n\nWorkflow run: %s/%s/actions/runs/%s\n\n<details><summary>scan/.autofix/last-run.log (tail)</summary>\n\n```\n%s\n```\n</details>\n' \
            "${{ steps.autofix.outputs.exit }}" \
            "${{ github.server_url }}" "${{ github.repository }}" "${{ github.run_id }}" \
            "$tail_log")"
          gh pr create \
            --base "${{ github.ref_name }}" \
            --head "$branch" \
            --title "fix(security): snyk container autofix (run ${{ github.run_id }})" \
            --body "$body"

      - name: Fail job on engine tooling error
        if: ${{ steps.autofix.outputs.exit == '2' }}
        run: |
          echo "Snyk/tooling error (engine exit 2) — see scan/.autofix/last-run.log in the run." >&2
          exit 1
```

- [ ] **Step 2: Validate the workflow YAML**

Run: `command -v actionlint >/dev/null && actionlint .github/workflows/snyk-container-autofix.yaml || python3 -c "import yaml,sys; yaml.safe_load(open('.github/workflows/snyk-container-autofix.yaml')); print('YAML OK')"`
Expected: `YAML OK` (or actionlint exits 0 with no findings).

- [ ] **Step 3: Assert key invariants are present**

Run: `grep -q 'workflow_dispatch' .github/workflows/snyk-container-autofix.yaml && grep -q 'runs-on: \[self-hosted, linux\]' .github/workflows/snyk-container-autofix.yaml && grep -q 'scan/snyk-autofix.sh' .github/workflows/snyk-container-autofix.yaml && grep -q 'gh pr create' .github/workflows/snyk-container-autofix.yaml && echo "INVARIANTS OK"`
Expected: `INVARIANTS OK`

- [ ] **Step 4: Commit**

```bash
git add .github/workflows/snyk-container-autofix.yaml
git commit -m "feat(security): snyk container autofix GitHub Action (self-hosted, manual dispatch, opens PR)"
```

---

### Task 2: Create the self-hosted runner setup script + docs

**Files:**
- Create: `scan/ci/setup-runner.sh`
- Create: `scan/ci/README.md`

**Interfaces:**
- Consumes: nothing from other tasks. Reads `--url`, `--token`, optional `--version`/`--dir` args; requires user `ubuntu`.
- Produces: a registered, running self-hosted runner labeled `self-hosted,linux` with a service env that exposes the user-local PATH; operator-facing docs.

- [ ] **Step 1: Write the setup script**

Create `scan/ci/setup-runner.sh` with exactly:

```bash
#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Register THIS machine as a GitHub Actions self-hosted runner for the
# "Snyk container autofix" workflow (.github/workflows/snyk-container-autofix.yaml).
#
# Must run as user `ubuntu`: the runner inherits ubuntu's claude login, snyk
# config, docker access, and user-local claude/snyk/yarn binaries. A systemd
# service strips ~/.local/bin and ~/.npm-global/bin from PATH, so this script
# writes a runner .env that puts them back (plus HOME).
#
# Usage:
#   scan/ci/setup-runner.sh --url <repo-url> --token <RUNNER_REG_TOKEN> [--version X.Y.Z] [--dir PATH]
#
# Mint <RUNNER_REG_TOKEN> (short-lived) one of these ways:
#   • GitHub repo → Settings → Actions → Runners → New self-hosted runner, or
#   • gh api -X POST repos/<owner>/<repo>/actions/runners/registration-token -q .token
#
# Run with no --url/--token to do the preflight + download + .env steps only.
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

RUNNER_VERSION="2.317.0"
RUNNER_DIR="$HOME/actions-runner"
LABELS="self-hosted,linux"
URL=""
TOKEN=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --url)     URL="${2:?--url requires a value}"; shift 2 ;;
    --token)   TOKEN="${2:?--token requires a value}"; shift 2 ;;
    --version) RUNNER_VERSION="${2:?--version requires a value}"; shift 2 ;;
    --dir)     RUNNER_DIR="${2:?--dir requires a value}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1 (see --help)" >&2; exit 1 ;;
  esac
done

if [[ "$(whoami)" != "ubuntu" ]]; then
  echo "ERROR: run as user 'ubuntu' so the runner inherits its claude/snyk/docker setup." >&2
  exit 1
fi

echo "== Preflight: tools the workflow needs at job time =="
missing=()
for t in claude snyk docker yarn node git gh python3; do
  if command -v "$t" >/dev/null 2>&1; then
    echo "  ok:      $t -> $(command -v "$t")"
  else
    echo "  MISSING: $t"; missing+=("$t")
  fi
done
if ! docker info >/dev/null 2>&1; then
  echo "  MISSING: docker not usable as $(whoami) (is ubuntu in the 'docker' group?)"
  missing+=("docker-access")
fi
if (( ${#missing[@]} > 0 )); then
  echo "Preflight FAILED: ${missing[*]}" >&2
  exit 1
fi
echo "Preflight OK."

if [[ ! -x "$RUNNER_DIR/config.sh" ]]; then
  echo "== Downloading runner $RUNNER_VERSION into $RUNNER_DIR =="
  mkdir -p "$RUNNER_DIR"
  arch="$(uname -m)"
  case "$arch" in
    x86_64)        rarch="x64" ;;
    aarch64|arm64) rarch="arm64" ;;
    *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
  esac
  tarball="actions-runner-linux-${rarch}-${RUNNER_VERSION}.tar.gz"
  curl -fsSL -o "$RUNNER_DIR/$tarball" \
    "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${tarball}"
  tar -xzf "$RUNNER_DIR/$tarball" -C "$RUNNER_DIR"
  rm -f "$RUNNER_DIR/$tarball"
else
  echo "Runner already extracted in $RUNNER_DIR — skipping download."
fi

echo "== Writing $RUNNER_DIR/.env (HOME + widened PATH) =="
cat > "$RUNNER_DIR/.env" <<EOF
HOME=$HOME
PATH=$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EOF

if [[ -z "$URL" || -z "$TOKEN" ]]; then
  echo "NOTE: --url and/or --token not provided — skipping registration."
  echo "      Re-run: scan/ci/setup-runner.sh --url <repo-url> --token <token>"
  exit 0
fi

cd "$RUNNER_DIR"
if [[ -f .runner ]]; then
  echo "Runner already configured — removing old registration first..."
  ./config.sh remove --token "$TOKEN" || true
fi
echo "== Registering runner (labels: $LABELS) =="
./config.sh --url "$URL" --token "$TOKEN" --labels "$LABELS" --unattended --replace

echo "== Installing + starting service as user ubuntu =="
sudo ./svc.sh install ubuntu
sudo ./svc.sh start
sudo ./svc.sh status || true

echo "Done. Verify the runner shows 'Idle' under Settings → Actions → Runners,"
echo "then run the 'Snyk container autofix' workflow from the Actions tab."
```

- [ ] **Step 2: Make it executable and syntax-check it**

```bash
chmod +x scan/ci/setup-runner.sh
bash -n scan/ci/setup-runner.sh && echo "BASH SYNTAX OK"
```
Expected: `BASH SYNTAX OK`

- [ ] **Step 3: Verify the help path works without root/args**

Run: `scan/ci/setup-runner.sh --help`
Expected: prints the usage header lines (no error, exit 0).

- [ ] **Step 4: Write the README**

Create `scan/ci/README.md` with exactly:

```markdown
# Self-hosted runner for the Snyk container autofix workflow

The `.github/workflows/snyk-container-autofix.yaml` workflow runs on a
**self-hosted runner** (this machine), manually from the Actions tab. It builds
the AnythingLLM image, runs the Snyk container scan, and — when findings remain —
runs the headless Claude fix loop (`scan/snyk-autofix.sh`), then opens a PR with
the fixes. It replaces the old local `post-commit` hook.

## Why self-hosted (and why user `ubuntu`)

The fix loop needs `claude` (logged in), the Snyk token, Docker, and `yarn` —
all already set up for user **ubuntu** on this box. The runner therefore must run
as `ubuntu`. A systemd service strips `~/.local/bin` and `~/.npm-global/bin` from
PATH, so `setup-runner.sh` writes a runner `.env` restoring them plus `HOME`.

## One-time setup

1. Mint a runner **registration token** (short-lived):
   - GitHub → repo **Settings → Actions → Runners → New self-hosted runner**, or
   - `gh api -X POST repos/<owner>/<repo>/actions/runners/registration-token -q .token`
2. As user `ubuntu`, run:
   ```bash
   scan/ci/setup-runner.sh --url https://github.com/<owner>/<repo> --token <TOKEN>
   ```
   The script preflights the tools, downloads the runner into
   `~/actions-runner`, writes the PATH/HOME `.env`, registers with labels
   `self-hosted,linux`, and installs + starts the service as `ubuntu`.
3. Confirm the runner shows **Idle** under Settings → Actions → Runners.

## Running the scan

Actions tab → **Snyk container autofix** → **Run workflow** → pick a `severity`
(default `medium`) → Run. If fixes are produced, a PR
`security/snyk-autofix-<run_id>` is opened against the branch you dispatched
from. A clean scan no-ops with no PR.

## Updating / removing the runner

```bash
cd ~/actions-runner
sudo ./svc.sh stop && sudo ./svc.sh uninstall   # remove service
./config.sh remove --token <TOKEN>              # deregister (fresh token)
```
```

- [ ] **Step 5: Commit**

```bash
git add scan/ci/setup-runner.sh scan/ci/README.md
git commit -m "feat(security): self-hosted runner setup script + docs for snyk autofix workflow"
```

---

### Task 3: Remove all local traces of the post-commit hook

**Files:**
- Delete: `.git/hooks/post-commit` (git-local symlink, untracked)
- Delete: `scan/git-hooks/post-commit`, `scan/git-hooks/install.sh` (and the now-empty `scan/git-hooks/`)
- Delete: `scan/.autofix/` (gitignored runtime state)
- Modify: `scan/snyk-autofix.sh` (rip out `SNYK_AUTOFIX_RUNNING` guard, scrub hook comments)
- Modify: `.gitignore:14` (reword "hook" comment)
- Modify: `docs/superpowers/specs/2026-06-18-snyk-autofix-hook-design.md` (add superseded note)

**Interfaces:**
- Consumes: nothing. Produces: a repo with no hook artifacts and an engine with no dead guard. `RESIDUAL_REMEDIATION.md` needs NO change (it has no hook references — verified).

- [ ] **Step 1: Remove the active hook symlink and confirm it's gone**

```bash
rm -f .git/hooks/post-commit
ls .git/hooks/post-commit 2>/dev/null && echo "STILL PRESENT" || echo "symlink removed"
```
Expected: `symlink removed`

- [ ] **Step 2: Delete the tracked hook source + installer**

```bash
git rm scan/git-hooks/post-commit scan/git-hooks/install.sh
```
Expected: git stages two deletions; `scan/git-hooks/` becomes empty.

- [ ] **Step 3: Delete the runtime state dir**

```bash
rm -rf scan/.autofix
ls scan/.autofix 2>/dev/null && echo "STILL PRESENT" || echo ".autofix removed"
```
Expected: `.autofix removed`

- [ ] **Step 4: Rip out the `SNYK_AUTOFIX_RUNNING` guard in `scan/snyk-autofix.sh`**

Edit 1 — the launch comment (around line 14). Replace:
```
# Normally launched detached by the post-commit hook, but safe to run by hand:
#   bash scan/snyk-autofix.sh
```
with:
```
# Driven by the "Snyk container autofix" GitHub Action (self-hosted runner),
# but safe to run by hand:
#   bash scan/snyk-autofix.sh
```

Edit 2 — the auth-preflight comment (around lines 56–59). Replace:
```
# Snyk reads $SNYK_TOKEN from the environment automatically. Verify auth before
# triggering a multi-GB Docker build that would only fail at the scan step.
# (nohup preserves the env, so a SNYK_TOKEN exported in your shell reaches this
# background run via: git commit -> post-commit hook -> runner.)
```
with:
```
# Snyk reads $SNYK_TOKEN from the environment automatically. Verify auth before
# triggering a multi-GB Docker build that would only fail at the scan step.
# (On the self-hosted runner this comes from user ubuntu's snyk config / token.)
```

Edit 3 — the commit_fixes comment (lines 97–98). Replace:
```
# Auto-commit whatever Claude changed. Sets SNYK_AUTOFIX_RUNNING so the
# post-commit hook spawned by this commit skips itself.
```
with:
```
# Auto-commit whatever Claude changed.
```

Edit 4 — the commit invocation (line 114). Replace:
```
  SNYK_AUTOFIX_RUNNING=1 git commit \
```
with:
```
  git commit \
```

- [ ] **Step 5: Verify the guard is fully gone and the engine still parses**

```bash
grep -rn 'SNYK_AUTOFIX_RUNNING' scan/ && echo "STILL REFERENCED" || echo "guard removed"
bash -n scan/snyk-autofix.sh && echo "ENGINE SYNTAX OK"
grep -q 'mkdir "\$LOCK_DIR"' scan/snyk-autofix.sh && echo "concurrency lock intact"
```
Expected: `guard removed`, then `ENGINE SYNTAX OK`, then `concurrency lock intact`.

- [ ] **Step 6: Reword the `.gitignore` comment**

In `.gitignore`, replace line 14:
```
# Snyk container autofix hook: local lock + run logs (scan/snyk-autofix.sh)
```
with:
```
# Snyk container autofix: local lock + run logs (scan/snyk-autofix.sh)
```

- [ ] **Step 7: Mark the old design spec superseded**

In `docs/superpowers/specs/2026-06-18-snyk-autofix-hook-design.md`, insert immediately after the first heading line (`# Snyk container scan + Claude autofix on commit — Design`) a blank line followed by:
```
> **Superseded (2026-06-19):** the `post-commit` hook trigger described here was
> replaced by a manually-dispatched GitHub Action on a self-hosted runner. See
> `2026-06-19-snyk-autofix-github-action-design.md`. The scan/fix/test-gate
> engine below is unchanged.
```

- [ ] **Step 8: Confirm no stale hook references remain in tracked files**

Run: `grep -rn 'post-commit\|git-hooks\|install.sh' scan/ .gitignore docs/superpowers/specs/2026-06-18-snyk-autofix-hook-design.md | grep -v 'Superseded\|github-action'`
Expected: no output (exit 1) — every remaining mention is either gone or in the supersede note. (Historical prose inside the 2026-06-18 spec body describing the old hook is acceptable; only assert that `scan/` and `.gitignore` are clean.)

Refined assertion (the one that must pass):
Run: `grep -rn 'post-commit\|git-hooks' scan/ .gitignore && echo "STALE REF" || echo "scan + gitignore clean"`
Expected: `scan + gitignore clean`

- [ ] **Step 9: Commit**

```bash
git add -A scan .gitignore docs/superpowers/specs/2026-06-18-snyk-autofix-hook-design.md
git commit -m "chore(security): remove local post-commit hook; drop dead SNYK_AUTOFIX_RUNNING guard"
```

---

## Self-Review

**Spec coverage:**
- Workflow (`workflow_dispatch`, self-hosted, PR output, permissions, concurrency, exit-code handling) → Task 1. ✓
- Runner setup script + docs (runs-as-ubuntu, PATH/HOME widening, preflight, manual token step) → Task 2. ✓
- Removals (`.git/hooks/post-commit`, `scan/git-hooks/*`, `scan/.autofix/`) + engine guard removal + comment scrubs + `.gitignore` + old-spec note → Task 3. ✓
- Spec said RESIDUAL_REMEDIATION.md "if it references the hook, update it" — verified it does NOT, so no task needed (noted in Task 3 interfaces). ✓
- "Keep the engine + concurrency lock" → Task 3 Step 5 asserts the lock survives; engine scripts untouched except guard. ✓

**Placeholder scan:** No TBD/TODO; every code/edit step shows exact content and exact old→new strings. ✓

**Type/identifier consistency:** Branch name `security/snyk-autofix-<run_id>`, env `SNYK_AUTOFIX_SEVERITY`, labels `self-hosted,linux`, engine exit codes `0/1/2`, and lock path `scan/.autofix/lock` are used identically across Tasks 1–3 and match the spec. ✓
