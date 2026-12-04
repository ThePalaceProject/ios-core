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
# With core.hooksPath set, git stops running the hooks in .git/hooks, or in a
# hooks path set before. If .git/hooks holds any hook other than git's *.sample
# files, or core.hooksPath already names another directory (in any config
# scope), the script leaves it unchanged, says why and exits 1; --force sets it
# anyway. Any failed config write stops the script with an error.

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

# Runs a config write, or prints it under --dry-run. A failed write stops the
# script, so it never reports SET for a change that did not happen.
run() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "  would run: $*"
    return 0
  fi
  "$@" || { echo "ERROR: '$*' failed." >&2; exit 1; }
}

# Prints the result line only when the change was made.
done_line() {
  [[ "$DRY_RUN" -eq 1 ]] || echo "  SET  $*"
}

# Prints the physical directory a core.hooksPath value names, or nothing when
# it does not exist. The script runs from the work tree root, which is where
# git resolves a relative value.
resolve_dir() {
  (cd "$1" 2>/dev/null && pwd -P)
}

status=0
current="$(git config --get core.hooksPath || true)"
same_dir=0
if [[ -n "$current" ]]; then
  want="$(resolve_dir "$HOOKS_PATH")"
  have="$(resolve_dir "$current")"
  [[ -n "$have" && "$have" == "$want" ]] && same_dir=1
fi
echo "Git hooks:"
if [[ "$same_dir" -eq 1 ]]; then
  echo "  OK   core.hooksPath is already $HOOKS_PATH"
elif [[ -n "$current" && "$FORCE" -eq 0 ]]; then
  echo "  SKIP core.hooksPath left as $current: git would stop running the hooks" >&2
  echo "       there. Re-run with --force to use $HOOKS_PATH instead." >&2
  status=1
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
    done_line "core.hooksPath → $HOOKS_PATH"
  fi
fi

# .gitattributes names `merge=pbxproj`, but a driver runs only where its
# command is registered, and a clone does not copy .git/config. Linked
# worktrees share the main checkout's config, so one run covers them. Without
# the driver the attribute is inert and the project file conflicts as before,
# which is the safe direction.
echo "pbxproj merge driver:"
if [[ ! -f scripts/pbxproj_merge_driver.py ]]; then
  echo "  SKIP scripts/pbxproj_merge_driver.py missing"
else
  run git config --local merge.pbxproj.name \
    "Palace project file: union membership entries, refuse anything else"
  run git config --local merge.pbxproj.driver \
    "python3 scripts/pbxproj_merge_driver.py --base %O --ours %A --theirs %B"
  done_line "merge.pbxproj.driver → scripts/pbxproj_merge_driver.py"
fi

exit "$status"
