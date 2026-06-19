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
    -h|--help) sed -n '3,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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
