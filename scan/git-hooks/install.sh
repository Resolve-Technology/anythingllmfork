#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Install the AnythingLLM local git hooks (currently: post-commit).
#
# Symlinks scan/git-hooks/<hook> into .git/hooks/<hook> so the tracked source of
# truth stays version-controlled while the active hook is local to this clone.
#
#   bash scan/git-hooks/install.sh            # install
#   bash scan/git-hooks/install.sh --uninstall # remove the symlink(s)
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
SRC_DIR="$REPO_ROOT/scan/git-hooks"
HOOKS_DIR="$(git rev-parse --git-path hooks)"
HOOKS=(post-commit)

uninstall() {
  for hook in "${HOOKS[@]}"; do
    target="$HOOKS_DIR/$hook"
    if [[ -L "$target" ]]; then
      rm -f "$target"
      echo "Removed $target"
    fi
  done
  echo "Uninstalled."
}

install() {
  mkdir -p "$HOOKS_DIR"
  for hook in "${HOOKS[@]}"; do
    src="$SRC_DIR/$hook"
    target="$HOOKS_DIR/$hook"
    chmod +x "$src"
    if [[ -e "$target" && ! -L "$target" ]]; then
      echo "WARNING: $target already exists and is not a symlink."
      echo "         Back it up and re-run, or merge manually. Skipping $hook."
      continue
    fi
    ln -sf "$src" "$target"
    echo "Installed $hook -> $src"
  done
  chmod +x "$REPO_ROOT/scan/snyk-autofix.sh"
  echo "Done. The post-commit Snyk autofix hook is active for this clone."
}

if [[ "${1:-}" == "--uninstall" ]]; then
  uninstall
else
  install
fi
