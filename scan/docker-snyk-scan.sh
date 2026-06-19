#!/usr/bin/env bash
# Builds the AnythingLLM Docker image and runs a Snyk container security scan.
# Scan results are written to a JSON file (default: scan/snyk-container.json).
# Exits non-zero if any unaccepted vulnerabilities at or above the severity
# threshold (default: MEDIUM, i.e. medium/high/critical) are found.

set -euo pipefail

# ── Help ─────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
Usage:
  $(basename "$0") [OPTIONS] [IMAGE_TAG]

Build the AnythingLLM Docker image and run a Snyk container security scan.
Exits non-zero if any unaccepted vulnerabilities at or above the severity
threshold are found.

Arguments:
  IMAGE_TAG                    Docker image name and tag to build and scan.
                               Default: anything-llm:latest

Options:
  -s, --severity-threshold     Minimum severity to fail on: low, medium, high,
                               critical. Default: medium
  -f, --file                   Path to Dockerfile. Default: docker/Dockerfile
  -p, --policy-path            Path to .snyk policy file. Default: .snyk
      --no-policy              Skip loading the .snyk policy file.
  -o, --output                 Path to write JSON results. Default: scan/snyk-container.json
      --no-json                Print human-readable output instead of JSON.
  -h, --help                   Show this help message and exit.

Examples:
  $(basename "$0")
  $(basename "$0") anything-llm:dev
  $(basename "$0") --severity-threshold critical anything-llm:latest
  $(basename "$0") -s critical -o /tmp/results.json anything-llm:staging
  $(basename "$0") --no-json anything-llm:latest

Exit codes:
  0   No unaccepted vulnerabilities found.
  1   Snyk found unaccepted vulnerabilities at the given severity threshold.
  2   Snyk encountered an auth or network error (run: snyk auth).
  3   Missing required dependency (docker or snyk CLI not found).

Requirements:
  docker   https://docs.docker.com/get-docker/
  snyk     npm install -g snyk  →  snyk auth
EOF
}

# ── Configurable defaults ────────────────────────────────────────────────────
IMAGE_TAG="anything-llm:latest"
SEVERITY_THRESHOLD="medium"
DOCKERFILE="docker/Dockerfile"
SNYK_POLICY_FILE=".snyk"
USE_POLICY=true
JSON_OUTPUT=true
OUTPUT_FILE="scan/snyk-container.json"
CONTEXT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLATFORM="linux/$(uname -m | sed 's/x86_64/amd64/;s/arm64/arm64/')"

# ── Argument parsing ─────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage; exit 0 ;;
    -s|--severity-threshold)
      SEVERITY_THRESHOLD="${2:?--severity-threshold requires a value}"; shift 2 ;;
    -f|--file)
      DOCKERFILE="${2:?--file requires a value}"; shift 2 ;;
    -p|--policy-path)
      SNYK_POLICY_FILE="${2:?--policy-path requires a value}"; shift 2 ;;
    --no-policy)
      USE_POLICY=false; shift ;;
    -o|--output)
      OUTPUT_FILE="${2:?--output requires a value}"; shift 2 ;;
    --no-json)
      JSON_OUTPUT=false; shift ;;
    -*)
      printf 'Unknown option: %s\nRun with --help for usage.\n' "$1" >&2; exit 1 ;;
    *)
      IMAGE_TAG="$1"; shift ;;
  esac
done

# ── Helpers ──────────────────────────────────────────────────────────────────
log()  { printf '\033[1;34m[docker-snyk]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[docker-snyk]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[docker-snyk]\033[0m %s\n' "$*" >&2; }

check_deps() {
  local missing=()
  command -v docker &>/dev/null || missing+=(docker)
  command -v snyk   &>/dev/null || missing+=(snyk)
  if [[ ${#missing[@]} -gt 0 ]]; then
    err "Missing required tools: ${missing[*]}"
    err "Install docker: https://docs.docker.com/get-docker/"
    err "Install snyk:   npm install -g snyk  (then: snyk auth)"
    exit 3
  fi
}

# ── Main ─────────────────────────────────────────────────────────────────────
cd "$CONTEXT_DIR"

check_deps

log "Build target : $IMAGE_TAG"
log "Dockerfile   : $DOCKERFILE"
log "Platform     : $PLATFORM"
log "Severity     : $SEVERITY_THRESHOLD"
log "Snyk policy  : $SNYK_POLICY_FILE"
if [[ "$JSON_OUTPUT" == true ]]; then
  log "JSON output  : $OUTPUT_FILE"
fi
echo ""

# ── Step 1: Docker build ─────────────────────────────────────────────────────
log "Step 1/2 — Building Docker image..."
docker build \
  --platform "$PLATFORM" \
  --file "$DOCKERFILE" \
  --tag "$IMAGE_TAG" \
  .
ok "Image built successfully → $IMAGE_TAG"
echo ""

# ── Step 2: Snyk container test ──────────────────────────────────────────────
log "Step 2/2 — Running Snyk container test (severity ≥ $SEVERITY_THRESHOLD)..."

SNYK_ARGS=(
  container test "$IMAGE_TAG"
  --severity-threshold="$SEVERITY_THRESHOLD"
  --file="$DOCKERFILE"
)

# Load .snyk policy if it exists and --no-policy was not set
if [[ "$USE_POLICY" == true && -f "$SNYK_POLICY_FILE" ]]; then
  SNYK_ARGS+=(--policy-path="$SNYK_POLICY_FILE")
  log "Using policy file: $SNYK_POLICY_FILE"
elif [[ "$USE_POLICY" == false ]]; then
  log "Policy file skipped (--no-policy)"
fi

set +e
if [[ "$JSON_OUTPUT" == true ]]; then
  mkdir -p "$(dirname "$OUTPUT_FILE")"
  snyk "${SNYK_ARGS[@]}" --json-file-output="$OUTPUT_FILE" 2>&1
  SNYK_EXIT=$?
else
  snyk "${SNYK_ARGS[@]}"
  SNYK_EXIT=$?
fi
set -e

echo ""
case $SNYK_EXIT in
  0)
    ok "No unaccepted $SEVERITY_THRESHOLD/critical vulnerabilities found."
    [[ "$JSON_OUTPUT" == true ]] && ok "Results written to: $OUTPUT_FILE"
    ;;
  1)
    err "Snyk found unaccepted vulnerabilities at severity ≥ $SEVERITY_THRESHOLD."
    if [[ "$JSON_OUTPUT" == true ]]; then
      err "Results written to: $OUTPUT_FILE"
    fi
    err "To accept a finding with no upstream fix, record it in .snyk:"
    err "  snyk ignore --id=<SNYK-ID> --reason='...' --expiry=YYYY-MM-DD"
    exit 1
    ;;
  2)
    err "Snyk encountered an error (exit 2). Check your auth token (snyk auth) and network."
    [[ "$JSON_OUTPUT" == true && -s "$OUTPUT_FILE" ]] && err "Partial output at: $OUTPUT_FILE"
    exit 2
    ;;
  *)
    err "Snyk exited with unexpected code $SNYK_EXIT."
    exit "$SNYK_EXIT"
    ;;
esac
