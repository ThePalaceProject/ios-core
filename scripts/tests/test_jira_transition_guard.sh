#!/usr/bin/env bash
# test_jira_transition_guard.sh — covers `transition` and `update-qa-comment` in
# scripts/jira-integration.sh with a stub curl that records every request.
#
# The PR-open workflow must not move a ticket back to Code Review from QA/Review
# or Done when a follow-up PR opens, and must edit only its own "Ready for QA"
# comment: never an older comment a person wrote that uses the same words.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/jira-integration.sh"
PASS=0
FAIL=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

expect_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "  ok   — $label"
    PASS=$((PASS + 1))
  else
    echo "  FAIL — $label"
    echo "         expected: [$expected]"
    echo "         actual:   [$actual]"
    FAIL=$((FAIL + 1))
  fi
}

# shellcheck source=/dev/null
source "$SCRIPT"
set +e
CONFIG_FILE="$WORK/jira-config"
cat > "$CONFIG_FILE" <<'EOF'
JIRA_URL="https://jira.invalid"
JIRA_EMAIL="ci@example.invalid"
JIRA_API_TOKEN="token"
EOF

LOG="$WORK/requests.log"
STATUS="To Do"
COMMENTS='{"comments":[]}'

# Stub: answer like the Jira REST API and log "METHOD URL" for each call.
curl() {
  local method="GET" url="" want_code=0 arg prev=""
  for arg in "$@"; do
    case "$prev" in -X) method="$arg" ;; -d) [ "$method" = "GET" ] && method="POST" ;; esac
    case "$arg" in -w) want_code=1 ;; https://*) url="$arg" ;; esac
    prev="$arg"
  done
  echo "$method $url" >> "$LOG"
  local out="{}" code=200
  case "$method $url" in
    "GET "*"/myself") out='{"accountId":"acct-me"}' ;;
    "GET "*"?fields=status") out="{\"fields\":{\"status\":{\"name\":\"$STATUS\"}}}" ;;
    "GET "*"/transitions") out='{"transitions":[{"id":"51","name":"Code Review"},{"id":"61","name":"QA/Review"},{"id":"31","name":"Done"}]}' ;;
    "POST "*"/transitions") out=""; code=204 ;;
    "GET "*"/comment"*) out="$COMMENTS" ;;
    "POST "*"/comment") code=201 ;;
    "PUT "*"/comment/"*) code=200 ;;
  esac
  printf '%s' "$out"
  [ "$want_code" -eq 1 ] && printf '\n%s' "$code"
  return 0
}

count() { grep -c -- "$1" "$LOG" 2>/dev/null || true; }

echo "transition guard:"

for s in "QA/Review" "Done"; do
  : > "$LOG"; STATUS="$s"
  transition_ticket PP-1 "Code Review" --only-from "To Do|In Progress" >/dev/null
  expect_eq "PR open leaves a ticket in $s" "0" "$(count 'POST .*/transitions')"
done

: > "$LOG"; STATUS="In Progress"
transition_ticket PP-1 "Code Review" --only-from "To Do|In Progress" >/dev/null
expect_eq "PR open moves an In Progress ticket to Code Review" "1" "$(count 'POST .*/transitions')"

: > "$LOG"; STATUS="QA/Review"
transition_ticket PP-1 "QA/Review" >/dev/null
expect_eq "no transition when the ticket is already in the target status" "0" "$(count 'POST .*/transitions')"

: > "$LOG"; STATUS="Code Review"
transition_ticket PP-1 "QA/Review" --only-from "In Progress|Code Review" >/dev/null
expect_eq "merge moves a Code Review ticket to QA/Review" "1" "$(count 'POST .*/transitions')"

echo
echo "Ready for QA comment:"

printf '%s\n' "## What" "Speak the link target." "## Evidence" "- Simulator: tap footnote 1, hear the chapter" > "$WORK/body.md"

# PP-5669 shape: an older hand-written comment with the phrase, then our own.
COMMENTS='{"comments":[
 {"id":"100","created":"2026-12-01T10:00:00.000+0000","author":{"accountId":"acct-me"},
  "body":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Ready for QA after the device check."}]}]}},
 {"id":"102","created":"2026-12-02T10:00:00.000+0000","author":{"accountId":"acct-me"},
  "body":{"type":"doc","version":1,"content":[{"type":"heading","attrs":{"level":3},"content":[{"type":"text","text":"Ready for QA"}]}]}}]}'
: > "$LOG"
update_qa_comment PP-1 --pr 2048 --title "T" --state open --body-file "$WORK/body.md" >/dev/null
expect_eq "edits its own comment" "1" "$(count 'PUT .*/comment/102$')"
expect_eq "leaves the older hand-written comment alone" "0" "$(count '/comment/100')"
expect_eq "adds no new comment when its own exists" "0" "$(count 'POST .*/comment$')"

: > "$LOG"
update_qa_comment PP-1 --pr 2048 --title "T" --state merged --body-file "$WORK/body.md" \
  --base develop --uploaded false --version 3.5.0 --build 523 >/dev/null
expect_eq "merge edits the same comment" "1" "$(count 'PUT .*/comment/102$')"
expect_eq "merge adds no comment" "0" "$(count 'POST .*/comment$')"

COMMENTS='{"comments":[
 {"id":"100","created":"2026-12-01T10:00:00.000+0000","author":{"accountId":"acct-me"},
  "body":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Ready for QA after the device check."}]}]}}]}'
: > "$LOG"
update_qa_comment PP-1 --pr 2048 --title "T" --state open --body-file "$WORK/body.md" >/dev/null
expect_eq "creates one comment when it has none" "1" "$(count 'POST .*/comment$')"
expect_eq "still leaves the hand-written comment alone" "0" "$(count '/comment/100')"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
