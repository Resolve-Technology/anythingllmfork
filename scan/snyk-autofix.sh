#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Snyk container scan + headless Claude autofix loop.
#
# Runs scan/docker-snyk-scan.sh; if unaccepted HIGH/CRITICAL vulnerabilities are
# found, invokes `claude -p` (headless) to fix them, auto-commits the changes,
# and re-scans. Repeats until the scan is clean or MAX_ITERS is reached.
#
# Normally launched detached by the post-commit hook, but safe to run by hand:
#   bash scan/snyk-autofix.sh
#
# Exit codes:
#   0  Scan is clean (no unaccepted HIGH/CRITICAL) — possibly after fixes.
#   1  Reached MAX_ITERS or Claude could not make progress; findings remain.
#   2  Snyk auth/network or another non-fixable error; loop aborted.
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

# ── Config (override via env) ────────────────────────────────────────────────
MAX_ITERS="${SNYK_AUTOFIX_MAX_ITERS:-5}"
SEVERITY="${SNYK_AUTOFIX_SEVERITY:-high}"
RESULTS="scan/snyk-container.json"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

STATE_DIR="scan/.autofix"
LOCK_DIR="$STATE_DIR/lock"
LOG_FILE="$STATE_DIR/last-run.log"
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
  local iter="$1"
  # Stage only modifications to already-tracked files (dependency manifests,
  # lockfiles, .snyk, patched sources). Deliberately NOT `git add -A`: that would
  # sweep in untracked noise (the regenerated scan artifact, stray files) that is
  # unrelated to the remediation.
  git add -u
  if git diff --cached --quiet; then
    return 1   # nothing staged → Claude made no fix to tracked files
  fi
  SNYK_AUTOFIX_RUNNING=1 git commit \
    --no-verify \
    -m "fix(security): snyk container autofix (iteration $iter)" \
    -m "Automated by scan/snyk-autofix.sh from $RESULTS." >>"$LOG_FILE" 2>&1
  log "Committed fixes for iteration $iter."
  return 0
}

CLAUDE_PROMPT='You are remediating container security findings for the AnythingLLM repo.

Read the Snyk container scan results at scan/snyk-container.json. It lists the
unaccepted HIGH/CRITICAL vulnerabilities currently failing the scan.

For each finding:
1. If an upstream fix exists (see the Snyk "fixedIn" / "upgradePath" / "nearestFixedInVersion"
   fields), apply it: bump the offending dependency to a fixed version in the
   appropriate package.json (server/, collector/, frontend/, or docker image
   global npm installs) and update the lockfile (run npm install in that dir).
   Prefer the minimal safe upgrade. Do not change application logic unless a
   breaking dependency change strictly requires it.
2. If there is NO upstream fix, add a documented ignore to the .snyk policy file,
   matching the EXACT format already used in that file: the Snyk vuln id, a
   "reason" explaining why it is not exploitable in our usage / why no fix exists,
   and an "expires" date ~6 months out (2026-12-15T00:00:00.000Z is fine).

Do NOT run `git commit` or `git push` — another script handles committing.
Make only the file changes needed to remediate the findings. Be precise and
conservative. When done, briefly summarize what you changed.'

run_claude() {
  log "Invoking headless Claude to fix findings..."
  claude -p "$CLAUDE_PROMPT" --dangerously-skip-permissions >>"$LOG_FILE" 2>&1
  return $?
}

# ── Main loop ────────────────────────────────────────────────────────────────
iter=0
while (( iter < MAX_ITERS )); do
  iter=$(( iter + 1 ))
  log "---- Iteration $iter / $MAX_ITERS ----"

  run_scan
  scan_exit=$?

  case $scan_exit in
    0)
      log "Scan clean — no unaccepted HIGH/CRITICAL vulnerabilities. Done."
      exit 0
      ;;
    1)
      count="$(scan_vuln_count)"
      if [[ "$count" == "ERR" ]]; then
        log "Scan exited 1 but results JSON is unreadable (likely a Docker build"
        log "failure, not a vulnerability). Aborting — see $LOG_FILE."
        exit 2
      fi
      log "Scan found $count unaccepted finding(s). Attempting Claude autofix."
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

  run_claude || log "Claude exited non-zero (continuing to check for changes)."

  if commit_fixes "$iter"; then
    log "Re-scanning after fixes..."
    continue
  else
    log "Claude produced no file changes; cannot make further progress."
    log "Remaining findings recorded in $RESULTS. Manual review needed."
    exit 1
  fi
done

log "Reached MAX_ITERS ($MAX_ITERS) with findings still present. Manual review"
log "needed; latest results in $RESULTS."
exit 1
