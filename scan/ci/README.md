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
