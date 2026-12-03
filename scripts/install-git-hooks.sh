#!/usr/bin/env bash
# install-git-hooks.sh — turn on the repo's committed git hooks.
#
# Sets core.hooksPath to scripts/git-hooks, the step CONTRIBUTING.md gives,
# and registers the pbxproj merge driver that .gitattributes names. Run it
# once per clone, from anywhere inside the repo.
#
# Usage:
#   scripts/install-git-hooks.sh [--dry-run] [--force]
#
#   --dry-run   print what would change, change nothing
#   --force     set core.hooksPath even when .git/hooks holds hooks of its own
#   -h, --help  this help
#
# With core.hooksPath set, git stops running the hooks in .git/hooks. If that
# directory holds any hook other than git's *.sample files, the script leaves
# core.hooksPath unset, names those hooks and exits 1; --force sets it anyway.

set -uo pipefail

DRY_RUN=0
FORCE=0

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --force)   FORCE=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "Unknown flag: $1" >&2; usage 1 ;;
  esac
done

REPO_DIR="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "ERROR: not inside a git repository." >&2
  exit 1
}
cd "$REPO_DIR" || exit 1
HOOKS_PATH="scripts/git-hooks"
# The default hooks directory, whatever core.hooksPath says. In a linked
# worktree it is the one shared with the main checkout.
DEFAULT_HOOKS_DIR="$(git rev-parse --path-format=absolute --git-common-dir)/hooks"

run() {
  if [[ "$DRY_RUN" -eq 1 ]]; then echo "  would run: $*"; else "$@"; fi
}

status=0
current="$(git config --local --get core.hooksPath || true)"
echo "Git hooks:"
if [[ "$current" == "$HOOKS_PATH" ]]; then
  echo "  OK   core.hooksPath is already $HOOKS_PATH"
else
  own_hooks=()
  if [[ -d "$DEFAULT_HOOKS_DIR" ]]; then
    for h in "$DEFAULT_HOOKS_DIR"/*; do
      [[ -e "$h" || -L "$h" ]] || continue
      [[ "$h" == *.sample ]] && continue
      own_hooks+=("$(basename "$h")")
    done
  fi
  if [[ ${#own_hooks[@]} -gt 0 && "$FORCE" -eq 0 ]]; then
    echo "  SKIP core.hooksPath left unchanged: $DEFAULT_HOOKS_DIR holds hooks of its own" >&2
    echo "       (${own_hooks[*]}), which git would stop running. Re-run with --force" >&2
    echo "       to use $HOOKS_PATH instead." >&2
    status=1
  else
    run git config --local core.hooksPath "$HOOKS_PATH"
    echo "  SET  core.hooksPath → $HOOKS_PATH"
  fi
fi

# .gitattributes names `merge=pbxproj`, but a driver runs only where its
# command is registered, and .git/config is copied by neither a clone nor a
# `git worktree add`. Without it the attribute is inert and the project file
# conflicts as before, which is the safe direction.
echo "pbxproj merge driver:"
if [[ ! -f scripts/pbxproj_merge_driver.py ]]; then
  echo "  SKIP scripts/pbxproj_merge_driver.py missing"
else
  run git config --local merge.pbxproj.name \
    "Palace project file: union membership entries, refuse anything else"
  run git config --local merge.pbxproj.driver \
    "python3 scripts/pbxproj_merge_driver.py --base %O --ours %A --theirs %B"
  echo "  SET  merge.pbxproj.driver → scripts/pbxproj_merge_driver.py"
fi

exit "$status"
