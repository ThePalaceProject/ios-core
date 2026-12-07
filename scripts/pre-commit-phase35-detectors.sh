#!/usr/bin/env bash
# pre-commit-phase35-detectors.sh
#
# Phase 3.5 class-scan detectors (swarm_162a3219). Runs the class-scan detectors
# against the staged diff; block-mode classes fail the commit, warn-mode
# classes just print to stderr.
#
# Bypass: SKIP_PHASE35_DETECTORS=1 (intentional carve-out; audit trail).
# Per-detector bypass: SKIP_PHASE35_<DETECTOR_ID>=1
#   (e.g. SKIP_PHASE35_RAISING_UNARCHIVER=1)

set -eu

INPUT=$(cat || true)
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null || true)
case "$COMMAND" in
  *"git commit"*) ;;
  *) exit 0 ;;
esac

if [ "${SKIP_PHASE35_DETECTORS:-0}" = "1" ]; then
  echo "[phase35-detectors] bypass active (SKIP_PHASE35_DETECTORS=1)" >&2
  exit 0
fi

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
if [ ! -f "$REPO_ROOT/CLAUDE.md" ] || [ ! -d "$REPO_ROOT/Palace" ]; then
  exit 0
fi

DIFF_FILE=$(mktemp -t phase35-diff.XXXX)
git -C "$REPO_ROOT" diff --cached > "$DIFF_FILE" 2>/dev/null || true
if [ ! -s "$DIFF_FILE" ]; then
  rm -f "$DIFF_FILE"
  exit 0
fi

# (id|script-basename|severity|mode)  severity: block | warn
# mode: diff | scan | project | staged
# `diff` detectors accept `--diff <file>` (diff-scoped). `scan` detectors only
# accept a whole-tree scan (`check-lcp-acquisition-recursive.py` has no --diff
# flag — passing one is an argparse error that surfaces as a spurious block).
# `staged` detectors read the index themselves (`--staged`), from the work tree.
# `project` detectors compare Palace.xcodeproj with the index; they run with
# `--root` and only in a tree that has the project file.
DETECTORS=(
  "LCP_ACQUISITION_RECURSIVE|check-lcp-acquisition-recursive.py|block|scan"
  "SWIFTUI_PLACEHOLDER_A11Y|check-swiftui-placeholder-a11y.py|warn|diff"
  "UNSYNCHRONIZED_SENDABLE_MOCK|check-unsynchronized-sendable-mock.py|block|scan"
  "AUTH_CHALLENGE_ASYNC_FORM|check-auth-challenge-async-form.py|block|diff"
  "RAISING_UNARCHIVER|check-raising-unarchiver.py|block|diff"
  "FORMATTER_IN_FUNCTION|check-formatter-in-function.py|block|diff"
  "OPAQUE_BLOB_EGRESS|check-opaque-blob-egress.py|block|diff"
  "NO_RAW_URLSESSION|check-no-raw-urlsession.py|block|scan"
  "SCENE_LIFECYCLE_CALLBACKS|check-scene-lifecycle-callbacks.py|block|scan"
  "COMMENT_HYGIENE|check-comment-hygiene.py|block|diff"
  "FIXED_FONT_SIZE|check-fixed-font-size.py|block|diff"
  "SWIFT_SOURCES_COMPILED|check-swift-sources-compiled.py|block|project"
  "VERDICT_BEHIND_PIPE|check-verdict-behind-pipe.py|block|staged"
)

OVERALL_EXIT=0

for entry in "${DETECTORS[@]}"; do
  IFS="|" read -r ID SCRIPT SEVERITY MODE <<< "$entry"
  SCRIPT_PATH="$REPO_ROOT/scripts/$SCRIPT"
  [ ! -f "$SCRIPT_PATH" ] && continue

  BYPASS_VAR="SKIP_PHASE35_${ID}"
  if [ "${!BYPASS_VAR:-0}" = "1" ]; then
    echo "[phase35-detectors:$ID] bypass active ($BYPASS_VAR=1)" >&2
    continue
  fi

  # Capture exit BEFORE the `|| EXIT=$?` short-circuit. With `set -eu` enabled
  # we still need to handle non-zero exits without killing the script, but
  # `OUT=$(... || true)` was the bug — `$?` then captured the always-0 exit
  # of `|| true`. The correct shape captures the python exit via
  # `&& EXIT=0 || EXIT=$?`. Wall-failure 2026-06-05-swarm162a3219-arch1.md.
  if [ "$MODE" = "project" ]; then
    [ -f "$REPO_ROOT/Palace.xcodeproj/project.pbxproj" ] || continue
    OUT=$(python3 "$SCRIPT_PATH" --root "$REPO_ROOT" --quiet 2>&1) && EXIT=0 || EXIT=$?
  elif [ "$MODE" = "staged" ]; then
    OUT=$(cd "$REPO_ROOT" && python3 "$SCRIPT_PATH" --staged --quiet 2>&1) && EXIT=0 || EXIT=$?
  elif [ "$MODE" = "scan" ]; then
    OUT=$(python3 "$SCRIPT_PATH" --quiet 2>&1) && EXIT=0 || EXIT=$?
  else
    OUT=$(python3 "$SCRIPT_PATH" --diff "$DIFF_FILE" --quiet 2>&1) && EXIT=0 || EXIT=$?
  fi

  if [ "$EXIT" -ne 0 ]; then
    if [ "$SEVERITY" = "block" ]; then
      echo "[phase35-detectors:$ID] BLOCK — staged diff contains class-detectable findings:" >&2
      echo "$OUT" >&2
      echo "  Bypass for this detector: $BYPASS_VAR=1 git commit ..." >&2
      OVERALL_EXIT=2
    else
      echo "[phase35-detectors:$ID] WARN — non-blocking findings:" >&2
      echo "$OUT" >&2
    fi
  fi
done

rm -f "$DIFF_FILE"
exit "$OVERALL_EXIT"
