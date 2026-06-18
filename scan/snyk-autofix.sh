#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Snyk container scan + headless Claude autofix loop.
#
# Runs scan/docker-snyk-scan.sh; if unaccepted vulnerabilities at or above the
# configured severity floor (default: medium) are found, invokes `claude -p`
# (headless) to fix them AND write focused jest
# regression tests for every dependency it changes. The new/affected tests are
# run as a gate BEFORE committing: if they fail, the jest output is fed back to
# Claude to fix the regression (within the MAX_ITERS budget); the fix + tests are
# committed only once green. Then it re-scans. Repeats until the scan is clean or
# the budget is exhausted.
#
# Normally launched detached by the post-commit hook, but safe to run by hand:
#   bash scan/snyk-autofix.sh
#
# Exit codes:
#   0  Scan is clean (no unaccepted findings at severity floor) — possibly after fixes.
#   1  Budget (MAX_ITERS) exhausted, Claude made no committable change, or the
#      rectification tests could not be made to pass; findings/changes remain.
#   2  Snyk auth/network or another non-fixable error; loop aborted.
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

# ── Config (override via env) ────────────────────────────────────────────────
MAX_ITERS="${SNYK_AUTOFIX_MAX_ITERS:-5}"
# Lowest severity the loop remediates: low | medium | high | critical. Snyk
# treats this as a floor, so "medium" covers medium + high + critical. Override
# with SNYK_AUTOFIX_SEVERITY (e.g. =high to ignore mediums again).
SEVERITY="${SNYK_AUTOFIX_SEVERITY:-medium}"
RESULTS="scan/snyk-container.json"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

STATE_DIR="scan/.autofix"
LOCK_DIR="$STATE_DIR/lock"
LOG_FILE="$STATE_DIR/last-run.log"
TEST_LOG="$STATE_DIR/last-test.log"
mkdir -p "$STATE_DIR"

# ── Logging ──────────────────────────────────────────────────────────────────
log() { printf '[snyk-autofix] %s\n' "$*"; }

# ── Re-entry / concurrency lock (atomic via mkdir) ───────────────────────────
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  log "Another autofix run is already in progress (lock held). Skipping."
  exit 0
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

log "=============================================================="
log "Autofix run started (severity≥$SEVERITY, max $MAX_ITERS iterations)"

# ── Auth preflight ───────────────────────────────────────────────────────────
# Snyk reads $SNYK_TOKEN from the environment automatically. Verify auth before
# triggering a multi-GB Docker build that would only fail at the scan step.
# (nohup preserves the env, so a SNYK_TOKEN exported in your shell reaches this
# background run via: git commit -> post-commit hook -> runner.)
if ! timeout 30 snyk whoami >/dev/null 2>&1; then
  log "Snyk is not authenticated."
  log "Set a token before committing, e.g.:  export SNYK_TOKEN=<your-token>"
  log "(or run once:  snyk config set api=<your-token>). Aborting."
  exit 2
fi

# ── Helpers ──────────────────────────────────────────────────────────────────

# Does the scan JSON actually report unaccepted vulnerabilities (vs. a build
# failure that merely produced a non-zero exit)? Echoes the unique vuln count.
scan_vuln_count() {
  python3 - "$RESULTS" <<'PY' 2>/dev/null || echo "ERR"
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("ERR"); sys.exit(0)
def count(o):
    # Container findings live under applications[].vulnerabilities; OS-level
    # ones at the top. Sum both so a severity-filtered scan reports accurately.
    n = len(o.get("vulnerabilities", []))
    n += sum(len(a.get("vulnerabilities", [])) for a in (o.get("applications") or []))
    return n
n = sum(count(p) for p in d) if isinstance(d, list) else count(d)
print(n)
PY
}

run_scan() {
  log "Running container scan..."
  bash scan/docker-snyk-scan.sh \
    --severity-threshold "$SEVERITY" \
    --output "$RESULTS" >>"$LOG_FILE" 2>&1
  return $?
}

# Auto-commit whatever Claude changed. Sets SNYK_AUTOFIX_RUNNING so the
# post-commit hook spawned by this commit skips itself.
commit_fixes() {
  local round="$1"
  # Stage modifications to tracked files (dependency manifests, lockfiles, .snyk,
  # patched sources) AND newly-written test files. Deliberately NOT `git add -A`:
  # that would sweep in untracked noise (the regenerated scan artifact, stray
  # files) unrelated to the remediation. New tests live under __tests__/, so add
  # those explicitly.
  git add -u
  local -a new_tests
  mapfile -t new_tests < <(git ls-files --others --exclude-standard \
    | grep -aE '(^|/)__tests__/.*\.(test|spec)\.[jt]sx?$')
  (( ${#new_tests[@]} > 0 )) && git add -- "${new_tests[@]}"
  if git diff --cached --quiet; then
    return 1   # nothing staged → Claude made no committable change
  fi
  SNYK_AUTOFIX_RUNNING=1 git commit \
    --no-verify \
    -m "fix(security): snyk container autofix + regression tests (round $round)" \
    -m "Automated by scan/snyk-autofix.sh from $RESULTS. Dependency fixes are" \
    -m "gated by jest tests that exercise the changed dependencies." >>"$LOG_FILE" 2>&1
  log "Committed fix + tests for round $round."
  return 0
}

REMEDIATE_PROMPT='You are remediating container security findings for the AnythingLLM repo.

Read the Snyk container scan results at scan/snyk-container.json. It lists the
unaccepted vulnerabilities currently failing the scan (medium severity and
above — fix them all, not just the high/critical ones).

For each finding:
1. If an upstream fix exists (see the Snyk "fixedIn" / "upgradePath" / "nearestFixedInVersion"
   fields), apply it: bump the offending dependency to a fixed version in the
   appropriate package.json (server/, collector/, frontend/, or docker image
   global npm installs). This repo uses yarn — run `yarn install` in that
   workspace so the lockfile and node_modules reflect the change. Prefer the
   minimal safe upgrade.
2. If there is NO upstream fix, add a documented ignore to the .snyk policy file,
   matching the EXACT format already used in that file: the Snyk vuln id, a
   "reason" explaining why it is not exploitable in our usage / why no fix exists,
   and an "expires" date ~6 months out (2026-12-15T00:00:00.000Z is fine).

IMPORTANT — write a regression test for EVERY dependency whose version you change
(especially major-version bumps, where a breaking API change is most likely):
- Add or update a focused jest unit test under server/__tests__/ or
  collector/__tests__/ (whichever workspace owns the dependency), following the
  conventions of the existing tests there.
- The test must exercise how THIS codebase actually uses the changed dependency:
  import the real first-party module that consumes it and assert its behaviour,
  so a breaking change in the new version would FAIL the test.
- Mock network/filesystem/external services so tests run offline and
  deterministically under `yarn test`. Do NOT write trivial "require does not
  throw" tests — assert real behaviour of the integration point.

Do NOT run `git commit` or `git push` — another script handles committing.
When done, briefly summarize what you changed and which tests you added.'

run_claude_remediate() {
  log "Invoking headless Claude to remediate findings + write regression tests..."
  claude -p "$REMEDIATE_PROMPT" --dangerously-skip-permissions >>"$LOG_FILE" 2>&1
  return $?
}

# Re-invoke Claude with the failing jest output so it can fix the regression
# (a breaking dependency upgrade, our code, or a wrong test) before we commit.
run_claude_fix_tests() {
  local out prompt
  out="$(tail -c 8000 "$TEST_LOG" 2>/dev/null)"
  prompt="The security rectification you just made has FAILING unit tests. This is
the jest output (tail):

${out}

Fix the failure so the tests pass under \`yarn test\`. You may adjust the
dependency upgrade, the first-party application code that uses it, or the test —
but only correct the test if the test itself is wrong; do NOT weaken a test just
to make it pass, and keep it a meaningful check of the rectified dependency. If
the new dependency version has a breaking API change, migrate our code to the new
API. Do NOT run git commit or git push. Summarize what you changed."
  log "Invoking headless Claude to fix failing rectification tests..."
  claude -p "$prompt" --dangerously-skip-permissions >>"$LOG_FILE" 2>&1
  return $?
}

# Files changed in the working tree (tracked-modified + untracked-new), filtered.
_changed() {
  { git diff --name-only; git diff --name-only --cached
    git ls-files --others --exclude-standard; } 2>/dev/null | sort -u
}
changed_test_files()   { _changed | grep -aE '(^|/)__tests__/.*\.(test|spec)\.[jt]sx?$|\.(test|spec)\.[jt]sx?$'; }
changed_source_files() { _changed | grep -aE '\.[jt]sx?$' | grep -avE '\.(test|spec)\.[jt]sx?$|/node_modules/'; }

# Rectification test gate. Runs the new/changed test files and the existing tests
# related to changed source. Returns 0 if everything passes (or there is nothing
# to gate), 1 on any failure. Full jest output is captured to $TEST_LOG.
run_tests() {
  local -a tfiles sfiles
  mapfile -t tfiles < <(changed_test_files)
  mapfile -t sfiles < <(changed_source_files)
  : > "$TEST_LOG"
  local rc=0 ran=0

  if (( ${#tfiles[@]} > 0 )); then
    ran=1
    log "Test gate: running ${#tfiles[@]} new/changed test file(s)..."
    yarn test --runTestsByPath "${tfiles[@]}" >>"$TEST_LOG" 2>&1 || rc=1
  fi
  if (( ${#sfiles[@]} > 0 )); then
    ran=1
    log "Test gate: running tests related to ${#sfiles[@]} changed source file(s)..."
    yarn test --findRelatedTests "${sfiles[@]}" --passWithNoTests >>"$TEST_LOG" 2>&1 || rc=1
  fi
  if (( ran == 0 )); then
    log "Test gate: no test/source changes to run (Claude wrote no test) — skipping."
  fi
  return $rc
}

# ── Main loop ────────────────────────────────────────────────────────────────
# `attempt` is the shared budget across ALL Claude invocations (remediation +
# test-fix retries), capped at MAX_ITERS. `round` counts scan passes for labels.
attempt=0
round=0
while :; do
  round=$(( round + 1 ))
  log "==== Scan round $round ===="

  run_scan
  scan_exit=$?

  case $scan_exit in
    0)
      log "Scan clean — no unaccepted vulnerabilities at severity≥$SEVERITY. Done."
      exit 0
      ;;
    1)
      count="$(scan_vuln_count)"
      if [[ "$count" == "ERR" ]]; then
        log "Scan exited 1 but results JSON is unreadable (likely a Docker build"
        log "failure, not a vulnerability). Aborting — see $LOG_FILE."
        exit 2
      fi
      log "Scan found $count unaccepted finding(s)."
      ;;
    2)
      log "Snyk auth/network error (exit 2). Run 'snyk auth'. Aborting."
      exit 2
      ;;
    *)
      log "Scan tooling error (exit $scan_exit). Aborting — see $LOG_FILE."
      exit 2
      ;;
  esac

  if (( attempt >= MAX_ITERS )); then
    log "Budget exhausted (MAX_ITERS=$MAX_ITERS) with findings still present."
    log "Manual review needed; latest results in $RESULTS."
    exit 1
  fi
  attempt=$(( attempt + 1 ))
  log "Claude attempt $attempt/$MAX_ITERS — remediate + write tests..."
  run_claude_remediate || log "Claude (remediate) exited non-zero; continuing."

  # Test gate: must pass before we commit. Feed failures back to Claude within
  # the shared budget.
  while ! run_tests; do
    log "Rectification tests FAILED (see $TEST_LOG)."
    if (( attempt >= MAX_ITERS )); then
      log "Tests still failing at budget (MAX_ITERS=$MAX_ITERS). NOT committing."
      log "Working tree left with changes + failing tests for manual review."
      exit 1
    fi
    attempt=$(( attempt + 1 ))
    log "Claude attempt $attempt/$MAX_ITERS — fix failing rectification tests..."
    run_claude_fix_tests || log "Claude (test-fix) exited non-zero; continuing."
  done
  log "Rectification tests passed."

  if commit_fixes "$round"; then
    log "Committed fix + tests. Re-scanning..."
    continue
  else
    log "Claude produced no committable changes; cannot make further progress."
    log "Remaining findings recorded in $RESULTS. Manual review needed."
    exit 1
  fi
done
