#!/usr/bin/env bash
# test_pre_commit_phase35_detectors.sh
#
# Fixture-driven test for scripts/pre-commit-phase35-detectors.sh —
# specifically pins the architect-reviewer-caught exit-code-capture bug
# (rev_742175c0, 2026-06-05). The bug: `OUT=$(... || true); EXIT=$?` always
# reads EXIT=0 because `|| true` short-circuits before $? is read. The
# fix: `OUT=$(...) && EXIT=0 || EXIT=$?` captures the python exit cleanly.
#
# This test exercises a known-violation diff through the actual hook and
# asserts non-zero exit. Without the fix, the hook silently passes
# violations (logs to stderr, returns 0).

set -eu

# git exports GIT_DIR/GIT_WORK_TREE/etc. into hook environments; run under a hook,
# this test's throwaway-repo git commands would operate on the real repo. Scrub them
# so `git init`/`git add`/`git commit` in $TMPDIR stay isolated.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR GIT_PREFIX GIT_EXEC_PATH || true

# Locate this test + the hook in the worktree
TEST_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$TEST_DIR/../.." && pwd)
HOOK="$REPO_ROOT/scripts/pre-commit-phase35-detectors.sh"

if [ ! -f "$HOOK" ]; then
  echo "FAIL: hook not at $HOOK"
  exit 2
fi

# --- Test fixture: temp repo with a violation staged ---
TMPDIR=$(mktemp -d -t phase35-hook-test.XXXX)
trap "rm -rf $TMPDIR" EXIT

cd "$TMPDIR"
git init -q
# The hook bails out early if it doesn't see CLAUDE.md + Palace/ — fake those.
mkdir Palace
touch CLAUDE.md
git add CLAUDE.md
# Need at least one commit so git diff --cached has a base.
git -c user.email=t@t -c user.name=t commit -q -m "init"

# Stage a violation that the raising-unarchiver detector catches:
# NSKeyedUnarchiver.unarchiveObject(with:), which raises on a corrupt archive.
cat > Palace/Violation.swift <<'EOF'
import Foundation

enum Violation {
    static func decode(_ data: Data) -> String? {
        return NSKeyedUnarchiver.unarchiveObject(with: data) as? String
    }
}
EOF
git add Palace/Violation.swift

# Build the JSON input the hook expects (tool_input.command containing "git commit").
JSON_INPUT='{"tool_input":{"command":"git commit -m \"test\""}}'

# Run the hook against this fixture. Need to symlink to the actual detectors
# under $REPO_ROOT/scripts/ so the hook can find them.
ln -s "$REPO_ROOT/scripts" "$TMPDIR/scripts"

# === Run + assert ===
set +e
HOOK_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
HOOK_EXIT=$?
set -e

# --- Assert 1: non-zero exit when a block-mode violation is staged ---
if [ "$HOOK_EXIT" -eq 0 ]; then
  echo "FAIL: hook returned exit 0 for a known violation — exit-code-capture bug"
  echo "  Architect-flagged bug pattern (rev_742175c0): OUT=\$(... || true); EXIT=\$?"
  echo "  Hook output was:"
  echo "$HOOK_OUT" | sed 's/^/    /'
  exit 1
fi

# --- Assert 2: hook output mentions the detector that fired ---
if ! echo "$HOOK_OUT" | grep -q "RAISING_UNARCHIVER\|raising-unarchiver"; then
  echo "FAIL: hook exited non-zero but didn't identify the firing detector"
  echo "$HOOK_OUT" | sed 's/^/    /'
  exit 1
fi

# --- Assert 3: bypass envvar honored ---
set +e
BYPASS_OUT=$(echo "$JSON_INPUT" | SKIP_PHASE35_DETECTORS=1 bash "$HOOK" 2>&1)
BYPASS_EXIT=$?
set -e
if [ "$BYPASS_EXIT" -ne 0 ]; then
  echo "FAIL: SKIP_PHASE35_DETECTORS=1 bypass did not let the hook pass"
  echo "$BYPASS_OUT" | sed 's/^/    /'
  exit 1
fi

# --- Assert 4: per-detector bypass envvar honored ---
set +e
PERDET_OUT=$(echo "$JSON_INPUT" | SKIP_PHASE35_RAISING_UNARCHIVER=1 bash "$HOOK" 2>&1)
PERDET_EXIT=$?
set -e
# Other detectors might still block on this fixture (unlikely but possible);
# the assertion is just that the raising-unarchiver detector ITSELF was skipped.
if echo "$PERDET_OUT" | grep -q "RAISING_UNARCHIVER.*BLOCK"; then
  echo "FAIL: per-detector bypass envvar did not skip the named detector"
  echo "$PERDET_OUT" | sed 's/^/    /'
  exit 1
fi
git rm -q --cached Palace/Violation.swift
rm -f Palace/Violation.swift

# --- Assert 5: a CLEAN (non-violating) diff passes ALL detectors with exit 0 ---
# Regression guard for the LCP-detector wiring bug (2026-06-08). The hook
# passed `--diff` to check-lcp-acquisition-recursive.py, which only accepts
# `--scan` (tree-scan). The argparse error (exit 2) was treated as a block —
# so the hook would have blocked EVERY commit, even clean ones, regardless of
# content. Asserts 1-4 only ever staged a violating diff, so they stayed green
# while the hook was broken. A clean diff MUST pass: any detector invoked with
# an interface it rejects errors out and reddens this assertion.
cat > Palace/Clean.swift <<'EOF'
import Foundation

struct Clean {
    func add(_ a: Int, _ b: Int) -> Int { a + b }
}
EOF
git add Palace/Clean.swift
set +e
CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
CLEAN_EXIT=$?
set -e
if [ "$CLEAN_EXIT" -ne 0 ]; then
  echo "FAIL: hook blocked a CLEAN diff (exit $CLEAN_EXIT) — a detector spuriously errored."
  echo "  Regression guard: a wired detector invoked with an interface it rejects"
  echo "  (e.g. --diff passed to a scan-only detector) errors → spurious block on every commit."
  echo "$CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi

# --- Assert 5b: the git pre-commit hook refuses a secret-shaped value in any ---
# file, not only the blocklisted file names, and passes the file once the value
# is loaded from elsewhere. The key is assembled from pieces so this file holds none.
GIT_HOOK="$TMPDIR/scripts/git-hooks/pre-commit"
FAKE_KEY="AI""za""SyD3k9Qx7LmN2pR8vT4wZ1bC6fH0jK5sUaE"
printf 'enum ServiceKeys {\n    static let maps = "%s"\n}\n' "$FAKE_KEY" > Palace/ServiceKeys.swift
git add Palace/ServiceKeys.swift
set +e
SECRET_OUT=$(bash "$GIT_HOOK" 2>&1)
SECRET_EXIT=$?
set -e
if [ "$SECRET_EXIT" -eq 0 ] || ! echo "$SECRET_OUT" | grep -q "Palace/ServiceKeys.swift:2: google-api-key" \
   || echo "$SECRET_OUT" | grep -qF "$FAKE_KEY"; then
  echo "FAIL: a Google API key in ServiceKeys.swift did not block the git pre-commit hook, or the value was printed (exit $SECRET_EXIT)"
  echo "$SECRET_OUT" | sed 's/^/    /'
  exit 1
fi
printf 'enum ServiceKeys {\n    static let maps = Bundle.main.object(forInfoDictionaryKey: "MapsKey") as? String\n}\n' > Palace/ServiceKeys.swift
git add Palace/ServiceKeys.swift
set +e
SECRET_CLEAN_OUT=$(bash "$GIT_HOOK" 2>&1)
SECRET_CLEAN_EXIT=$?
set -e
if [ "$SECRET_CLEAN_EXIT" -ne 0 ]; then
  echo "FAIL: the git pre-commit hook blocked a file with no secret value (exit $SECRET_CLEAN_EXIT)"
  echo "$SECRET_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi
git rm -q --cached Palace/ServiceKeys.swift
rm -f Palace/ServiceKeys.swift

# --- Assert 6: UNSYNCHRONIZED_SENDABLE_MOCK detector fires on its fixture ---
# (fix/sync-mock-race-segv-bookmark-keys) An @unchecked Sendable mock with
# unsynchronized state + a test file driving it via DispatchQueue.global must
# block; removing the concurrent usage must pass again (detector-level
# clean-pass, complementing Assert 5's no-PalaceTests-tree pass).
mkdir -p PalaceTests/Mocks
cat > PalaceTests/Mocks/RacyMock.swift <<'EOF'
import Foundation
class RacyMock: NSObject, @unchecked Sendable {
    var registry = [String: Int]()
    func set(_ v: Int, for k: String) { registry[k] = v }
}
EOF
cat > PalaceTests/RacyMockTests.swift <<'EOF'
import XCTest
final class RacyMockTests: XCTestCase {
    func testHammer() {
        let mock = RacyMock()
        for i in 0..<100 { DispatchQueue.global().async { mock.set(i, for: "k") } }
    }
}
EOF
git add PalaceTests
set +e
MOCK_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
MOCK_EXIT=$?
set -e
if [ "$MOCK_EXIT" -eq 0 ] || ! echo "$MOCK_OUT" | grep -q "UNSYNCHRONIZED_SENDABLE_MOCK\|unsynchronized-sendable-mock"; then
  echo "FAIL: unsynchronized-sendable-mock violation did not block (exit $MOCK_EXIT)"
  echo "$MOCK_OUT" | sed 's/^/    /'
  exit 1
fi
# Clean path: same mock, concurrent usage removed → must pass.
cat > PalaceTests/RacyMockTests.swift <<'EOF'
import XCTest
final class RacyMockTests: XCTestCase {
    func testSequential() {
        let mock = RacyMock()
        mock.set(1, for: "k")
    }
}
EOF
git add PalaceTests
set +e
MOCK_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
MOCK_CLEAN_EXIT=$?
set -e
if [ "$MOCK_CLEAN_EXIT" -ne 0 ]; then
  echo "FAIL: latent (non-concurrent) unsynchronized mock spuriously blocked (exit $MOCK_CLEAN_EXIT)"
  echo "$MOCK_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi

# --- Assert 8: OPAQUE_BLOB_EGRESS fires on its fixture, and clears on the fix ---
# (PR #1508) A whole MDM-supplied payload was interpolated into a Crashlytics
# report. The fixture is that line verbatim; the clean arm is the narrower
# replacement, which an earlier looser predicate wrongly flagged — so this
# asserts BOTH directions, not just that something blocked.
mkdir -p Palace/AppInfrastructure
cat > Palace/AppInfrastructure/Leaky.swift <<'EOF'
import Foundation
enum Leaky {
    static func report(fingerprint: String) -> String {
        TPPErrorLogger.logError(
            withCode: .appLogicInconsistency,
            summary: "Managed library configuration names an unknown library",
            metadata: ["detail": "configuration \(fingerprint) resolved to no library"]
        )
        return ""
    }
}
EOF
git add Palace
set +e
EGRESS_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
EGRESS_EXIT=$?
set -e
if [ "$EGRESS_EXIT" -eq 0 ] || ! echo "$EGRESS_OUT" | grep -q "OPAQUE_BLOB_EGRESS\|opaque-blob-egress"; then
  echo "FAIL: opaque-blob-egress violation did not block (exit $EGRESS_EXIT)"
  echo "$EGRESS_OUT" | sed 's/^/    /'
  exit 1
fi
# Clean path: report a value we own, named narrowly → must pass.
cat > Palace/AppInfrastructure/Leaky.swift <<'EOF'
import Foundation
enum Leaky {
    static func report(configuredValue: String) -> String {
        TPPErrorLogger.logError(
            withCode: .appLogicInconsistency,
            summary: "Managed library configuration names an unknown library",
            metadata: ["detail": "configured library \(configuredValue) is not in the registry"]
        )
        return ""
    }
}
EOF
git add Palace
set +e
EGRESS_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
EGRESS_CLEAN_EXIT=$?
set -e
if echo "$EGRESS_CLEAN_OUT" | grep -q "OPAQUE_BLOB_EGRESS"; then
  echo "FAIL: opaque-blob-egress blocked the narrower replacement — it would punish the fix"
  echo "$EGRESS_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi
rm -rf Palace/AppInfrastructure/Leaky.swift
git add -A Palace 2>/dev/null || true

# --- Assert 7: AUTH_CHALLENGE_ASYNC_FORM detector fires on its fixture ---
# An authentication-challenge delegate callback written in the
# completion-handler form must block: the Xcode 26.2 ClangImporter can leave it
# unmatched, which strips it from the ObjC runtime, and URLSession then never
# calls it — the challenge goes unanswered with no error. Rewriting it in the
# SDK's async spelling must pass again.
git rm -q -r --cached PalaceTests
rm -rf PalaceTests
cat > Palace/ChallengeDelegate.swift <<'EOF'
import Foundation
final class ChallengeDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }
}
EOF
git add Palace/ChallengeDelegate.swift
set +e
ACF_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
ACF_EXIT=$?
set -e
if [ "$ACF_EXIT" -eq 0 ] || ! echo "$ACF_OUT" | grep -q "AUTH_CHALLENGE_ASYNC_FORM\|auth-challenge-async-form"; then
  echo "FAIL: completion-handler-form auth-challenge callback did not block (exit $ACF_EXIT)"
  echo "$ACF_OUT" | sed 's/^/    /'
  exit 1
fi
# Clean path: the same callback in the async spelling → must pass.
cat > Palace/ChallengeDelegate.swift <<'EOF'
import Foundation
final class ChallengeDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge)
    async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        (.performDefaultHandling, nil)
    }
}
EOF
git add Palace/ChallengeDelegate.swift
set +e
ACF_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
ACF_CLEAN_EXIT=$?
set -e
if [ "$ACF_CLEAN_EXIT" -ne 0 ]; then
  echo "FAIL: async-form auth-challenge callback spuriously blocked (exit $ACF_CLEAN_EXIT)"
  echo "$ACF_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi

# --- Assert 9: COMMENT_HYGIENE fires on a run ID or a Jira key in an added ---
# comment, and clears when the comment explains the code instead.
cat > Palace/Commented.swift <<'EOF'
import Foundation
// Extracted in swarm_47883816 B3.
struct Commented {}
EOF
git add Palace/Commented.swift
set +e
CH_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
CH_EXIT=$?
set -e
if [ "$CH_EXIT" -eq 0 ] || ! echo "$CH_OUT" | grep -q "COMMENT_HYGIENE"; then
  echo "FAIL: comment-hygiene violation did not block (exit $CH_EXIT)"
  echo "$CH_OUT" | sed 's/^/    /'
  exit 1
fi
# A Jira key in an added comment blocks too; the comment states the reason.
cat > Palace/Commented.swift <<'EOF'
import Foundation
// Retries once because the server returns 503 on a cold start (PP-1234).
struct Commented {}
EOF
git add Palace/Commented.swift
set +e
CH_KEY_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
CH_KEY_EXIT=$?
set -e
if [ "$CH_KEY_EXIT" -eq 0 ] || ! echo "$CH_KEY_OUT" | grep -q "Jira key in a comment"; then
  echo "FAIL: a Jira key in an added comment did not block (exit $CH_KEY_EXIT)"
  echo "$CH_KEY_OUT" | sed 's/^/    /'
  exit 1
fi
# A local tooling path and an ALL-CAPS heading in an added comment block too.
for CH_BAD in "// Mirrors ~/harness/tool.sh." "// MUTATION SURFACE THESE KILL:"; do
  printf 'import Foundation\n%s\nstruct Commented {}\n' "$CH_BAD" > Palace/Commented.swift
  git add Palace/Commented.swift
  set +e
  CH_BAD_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
  CH_BAD_EXIT=$?
  set -e
  if [ "$CH_BAD_EXIT" -eq 0 ] || ! echo "$CH_BAD_OUT" | grep -q "COMMENT_HYGIENE" \
     || ! echo "$CH_BAD_OUT" | grep -qE "Palace/Commented.swift:2: (local tooling path|ALL-CAPS heading)"; then
    echo "FAIL: comment '$CH_BAD' did not block (exit $CH_BAD_EXIT)"
    echo "$CH_BAD_OUT" | sed 's/^/    /'
    exit 1
  fi
done
cat > Palace/Commented.swift <<'EOF'
import Foundation
// Retries once because the server returns 503 on a cold start.
struct Commented {}
EOF
git add Palace/Commented.swift
set +e
CH_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
CH_CLEAN_EXIT=$?
set -e
if [ "$CH_CLEAN_EXIT" -ne 0 ]; then
  echo "FAIL: a clean comment spuriously blocked (exit $CH_CLEAN_EXIT)"
  echo "$CH_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi

# --- Assert 13: FIXED_FONT_SIZE blocks a new fixed font size, and clears ---
# when the text uses a text style that grows with the patron's setting.
cat > Palace/Title.swift <<'EOF'
import SwiftUI
struct Title: View {
    var body: some View { Text("Hi").font(.system(size: 22, weight: .bold)) }
}
EOF
git add Palace/Title.swift
set +e
FF_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
FF_EXIT=$?
set -e
if [ "$FF_EXIT" -eq 0 ] || ! echo "$FF_OUT" | grep -q "FIXED_FONT_SIZE" \
   || ! echo "$FF_OUT" | grep -q "Palace/Title.swift:3: fixed font size"; then
  echo "FAIL: a new fixed font size did not block (exit $FF_EXIT)"
  echo "$FF_OUT" | sed 's/^/    /'
  exit 1
fi
cat > Palace/Title.swift <<'EOF'
import SwiftUI
struct Title: View {
    var body: some View { Text("Hi").font(.title2.bold()) }
}
EOF
git add Palace/Title.swift
set +e
FF_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
FF_CLEAN_EXIT=$?
set -e
if [ "$FF_CLEAN_EXIT" -ne 0 ] || echo "$FF_CLEAN_OUT" | grep -q "FIXED_FONT_SIZE"; then
  echo "FAIL: a text style spuriously blocked (exit $FF_CLEAN_EXIT)"
  echo "$FF_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi
git rm -q --cached Palace/Title.swift
rm -f Palace/Title.swift

# --- Assert 13b: the same check blocks a new screen with no navigation title ---
# and a new animation that ignores Reduce Motion, and clears once each is fixed.
cat > Palace/Pushed.swift <<'EOF2'
import SwiftUI
struct Host: View {
    var body: some View {
        NavigationStack { Text("Root").navigationTitle("Root").navigationDestination(for: Int.self) { _ in Pushed() } }
    }
}
struct Pushed: View {
    @State var on = false
    var body: some View { Text("Hi").animation(.easeIn, value: on) }
}
EOF2
git add Palace/Pushed.swift
set +e
A11Y_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
A11Y_EXIT=$?
set -e
if [ "$A11Y_EXIT" -eq 0 ] || ! echo "$A11Y_OUT" | grep -q "FIXED_FONT_SIZE" \
   || ! echo "$A11Y_OUT" | grep -q "Palace/Pushed.swift:7: screen title: SwiftUI view Pushed" \
   || ! echo "$A11Y_OUT" | grep -q "Palace/Pushed.swift:9: reduce motion: .animation(_:)"; then
  echo "FAIL: an untitled screen and an unguarded animation did not both block (exit $A11Y_EXIT)"
  echo "$A11Y_OUT" | sed 's/^/    /'
  exit 1
fi
cat > Palace/Pushed.swift <<'EOF2'
import SwiftUI
struct Host: View {
    var body: some View {
        NavigationStack { Text("Root").navigationTitle("Root").navigationDestination(for: Int.self) { _ in Pushed() } }
    }
}
struct Pushed: View {
    @State var on = false
    var body: some View { Text("Hi").accessibleAnimation(.easeIn, value: on).navigationTitle("Pushed") }
}
EOF2
git add Palace/Pushed.swift
set +e
A11Y_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
A11Y_CLEAN_EXIT=$?
set -e
if [ "$A11Y_CLEAN_EXIT" -ne 0 ] || echo "$A11Y_CLEAN_OUT" | grep -q "FIXED_FONT_SIZE"; then
  echo "FAIL: a titled screen with an accessible animation spuriously blocked (exit $A11Y_CLEAN_EXIT)"
  echo "$A11Y_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi
git rm -q --cached Palace/Pushed.swift
rm -f Palace/Pushed.swift

# --- Assert 13c: the same check blocks a commit that deletes an accessibility ---
# label and sets none again, and clears when the label is reworded instead.
cat > Palace/Labeled.swift <<'EOF2'
import SwiftUI
struct Labeled: View {
    var body: some View {
        Image("cover")
            .accessibilityLabel(Text("Book cover"))
            .navigationTitle("Cover")
    }
}
EOF2
git add Palace/Labeled.swift
git -c user.email=t@t -c user.name=t commit -q -m "labeled view" -- Palace/Labeled.swift
sed -i.bak '/accessibilityLabel/d' Palace/Labeled.swift && rm -f Palace/Labeled.swift.bak
git add Palace/Labeled.swift
set +e
RL_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
RL_EXIT=$?
set -e
if [ "$RL_EXIT" -eq 0 ] || ! echo "$RL_OUT" | grep -q "FIXED_FONT_SIZE" \
   || ! echo "$RL_OUT" | grep -q "Palace/Labeled.swift:5: removed accessibility label"; then
  echo "FAIL: a deleted accessibility label did not block (exit $RL_EXIT)"
  echo "$RL_OUT" | sed 's/^/    /'
  exit 1
fi
git checkout -q HEAD -- Palace/Labeled.swift
sed -i.bak 's/Text("Book cover")/Text("Cover of the book")/' Palace/Labeled.swift && rm -f Palace/Labeled.swift.bak
git add Palace/Labeled.swift
set +e
RL_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
RL_CLEAN_EXIT=$?
set -e
if [ "$RL_CLEAN_EXIT" -ne 0 ] || echo "$RL_CLEAN_OUT" | grep -q "removed accessibility"; then
  echo "FAIL: a reworded accessibility label spuriously blocked (exit $RL_CLEAN_EXIT)"
  echo "$RL_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi
git rm -q -f Palace/Labeled.swift
git -c user.email=t@t -c user.name=t commit -q -m "drop labeled view" -- Palace/Labeled.swift

# --- Assert 11: FORMATTER_IN_FUNCTION blocks a date formatter built inside a ---
# function body, and clears when the formatter moves to a configured-
# once static.
cat > Palace/Stamp.swift <<'EOF'
import Foundation
extension Date {
    var iso8601: String {
        return ISO8601DateFormatter().string(from: self)
    }
}
EOF
git add Palace/Stamp.swift
set +e
DFF_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
DFF_EXIT=$?
set -e
if [ "$DFF_EXIT" -eq 0 ] || ! echo "$DFF_OUT" | grep -q "FORMATTER_IN_FUNCTION" \
   || ! echo "$DFF_OUT" | grep -q "Palace/Stamp.swift:4: DFF-1"; then
  echo "FAIL: a formatter built inside a computed property did not block (exit $DFF_EXIT)"
  echo "$DFF_OUT" | sed 's/^/    /'
  exit 1
fi
cat > Palace/Stamp.swift <<'EOF'
import Foundation
extension Date {
    private static let stampFormatter = ISO8601DateFormatter()
    var iso8601: String {
        Date.stampFormatter.string(from: self)
    }
}
EOF
git add Palace/Stamp.swift
set +e
DFF_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
DFF_CLEAN_EXIT=$?
set -e
if [ "$DFF_CLEAN_EXIT" -ne 0 ]; then
  echo "FAIL: a static formatter spuriously blocked (exit $DFF_CLEAN_EXIT)"
  echo "$DFF_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi
git rm -q --cached Palace/Stamp.swift
rm -f Palace/Stamp.swift

# --- Assert 10: SWIFT_SOURCES_COMPILED blocks a Swift file no target compiles, ---
# and passes once every tracked Swift file is in the project's Sources phase.
# Like the real project, it references the gitignored APIKeys.swift.
git rm -q -r --cached Palace
rm -rf Palace
mkdir -p Palace Palace.xcodeproj
cat > Palace/App.swift <<'EOF'
import Foundation
struct App {}
EOF
cat > Palace.xcodeproj/project.pbxproj <<'EOF'
// !$*UTF8*$!
{
	archiveVersion = 1;
	objectVersion = 56;
	objects = {
		APPBUILDFILE0001 /* App.swift in Sources */ = {isa = PBXBuildFile; fileRef = APPFILEREF0001 /* App.swift */; };
		APPFILEREF0001 /* App.swift */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = App.swift; sourceTree = "<group>"; };
		KEYSBUILDFILE0001 /* APIKeys.swift in Sources */ = {isa = PBXBuildFile; fileRef = KEYSFILEREF0001 /* APIKeys.swift */; };
		KEYSFILEREF0001 /* APIKeys.swift */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = AppInfrastructure/APIKeys.swift; sourceTree = "<group>"; };
		MAINGROUP0001 = {isa = PBXGroup; children = (PALACEGROUP0001 /* Palace */, ); sourceTree = "<group>"; };
		PALACEGROUP0001 /* Palace */ = {isa = PBXGroup; children = (APPFILEREF0001 /* App.swift */, KEYSFILEREF0001 /* APIKeys.swift */, ); path = Palace; sourceTree = "<group>"; };
		SOURCES0001 /* Sources */ = {isa = PBXSourcesBuildPhase; files = (APPBUILDFILE0001 /* App.swift in Sources */, KEYSBUILDFILE0001 /* APIKeys.swift in Sources */, ); };
		PROJECT0001 /* Project object */ = {isa = PBXProject; mainGroup = MAINGROUP0001; targets = (); };
	};
	rootObject = PROJECT0001 /* Project object */;
}
EOF
git add Palace Palace.xcodeproj
set +e
SSC_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
SSC_CLEAN_EXIT=$?
set -e
if [ "$SSC_CLEAN_EXIT" -ne 0 ]; then
  echo "FAIL: a project that compiles every tracked Swift file spuriously blocked (exit $SSC_CLEAN_EXIT)"
  echo "$SSC_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi
cat > Palace/Orphan.swift <<'EOF'
import Foundation
struct Orphan {}
EOF
git add Palace/Orphan.swift
set +e
SSC_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
SSC_EXIT=$?
set -e
if [ "$SSC_EXIT" -eq 0 ] || ! echo "$SSC_OUT" | grep -q "SWIFT_SOURCES_COMPILED" \
   || ! echo "$SSC_OUT" | grep -q "Palace/Orphan.swift: unreferenced"; then
  echo "FAIL: a tracked Swift file missing from the project did not block (exit $SSC_EXIT)"
  echo "$SSC_OUT" | sed 's/^/    /'
  exit 1
fi
set +e
SSC_BYPASS_OUT=$(echo "$JSON_INPUT" | SKIP_PHASE35_SWIFT_SOURCES_COMPILED=1 bash "$HOOK" 2>&1)
SSC_BYPASS_EXIT=$?
set -e
if [ "$SSC_BYPASS_EXIT" -ne 0 ]; then
  echo "FAIL: SKIP_PHASE35_SWIFT_SOURCES_COMPILED=1 did not skip the detector (exit $SSC_BYPASS_EXIT)"
  echo "$SSC_BYPASS_OUT" | sed 's/^/    /'
  exit 1
fi

# --- Assert 12: NO_RAW_URLSESSION blocks a new URLSession.shared, and clears on the fix ---
# The gate scans the whole tree; the fixture repo holds none of the
# allowlisted sites, so this also proves stale allowlist entries do not block
# the hook (it runs the gate with the default --stale warn).
cat > Palace/RawSession.swift <<'EOF'
import Foundation
enum RawSession {
    static func ping(_ url: URL) {
        URLSession.shared.dataTask(with: url).resume()
    }
}
EOF
git add Palace/RawSession.swift
set +e
RAW_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
RAW_EXIT=$?
set -e
if [ "$RAW_EXIT" -eq 0 ] || ! echo "$RAW_OUT" | grep -q "NO_RAW_URLSESSION" \
   || ! echo "$RAW_OUT" | grep -q "Palace/RawSession.swift:4"; then
  echo "FAIL: a new URLSession.shared did not block (exit $RAW_EXIT)"
  echo "$RAW_OUT" | sed 's/^/    /'
  exit 1
fi
set +e
RAW_BYPASS_OUT=$(echo "$JSON_INPUT" | SKIP_PHASE35_NO_RAW_URLSESSION=1 bash "$HOOK" 2>&1)
set -e
if echo "$RAW_BYPASS_OUT" | grep -q "NO_RAW_URLSESSION.*BLOCK"; then
  echo "FAIL: SKIP_PHASE35_NO_RAW_URLSESSION=1 did not skip the detector"
  echo "$RAW_BYPASS_OUT" | sed 's/^/    /'
  exit 1
fi
# Clean path: the same call written as a comment and a string literal must not block.
cat > Palace/RawSession.swift <<'EOF'
import Foundation
enum RawSession {
    // Do not call URLSession.shared here; use the network layer.
    static let note = "URLSession.shared"
}
EOF
git add Palace/RawSession.swift
set +e
RAW_CLEAN_OUT=$(echo "$JSON_INPUT" | bash "$HOOK" 2>&1)
set -e
if echo "$RAW_CLEAN_OUT" | grep -q "NO_RAW_URLSESSION"; then
  echo "FAIL: NO_RAW_URLSESSION blocked a comment and a string literal"
  echo "$RAW_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi
git rm -q --cached Palace/RawSession.swift
rm -f Palace/RawSession.swift

# --- Assert 14: the git pre-commit hook blocks committed signing info in every ---
# mode. The staged diff adds no Swift under Palace/, so the hook's M1 floor is
# warn-only; the signing check must still fail the commit. A blank team passes.
GIT_HOOK="$TMPDIR/scripts/git-hooks/pre-commit"
git -c user.email=t@t -c user.name=t commit -q -m "fixture state"
cp Palace.xcodeproj/project.pbxproj "$TMPDIR/pbxproj.orig"
printf '\t\t\t\tDEVELOPMENT_TEAM = 88CBA74T8K;\n' >> Palace.xcodeproj/project.pbxproj
git add Palace.xcodeproj/project.pbxproj
set +e
SIGN_OUT=$(bash "$GIT_HOOK" 2>&1)
SIGN_EXIT=$?
set -e
if [ "$SIGN_EXIT" -eq 0 ] || ! echo "$SIGN_OUT" | grep -q "mode=warn-only" \
   || ! echo "$SIGN_OUT" | grep -q "\[no-signing\] BLOCK"; then
  echo "FAIL: a committed team ID did not block the git pre-commit hook in warn-only mode (exit $SIGN_EXIT)"
  echo "$SIGN_OUT" | sed 's/^/    /'
  exit 1
fi
cp "$TMPDIR/pbxproj.orig" Palace.xcodeproj/project.pbxproj
printf '\t\t\t\tDEVELOPMENT_TEAM = "";\n' >> Palace.xcodeproj/project.pbxproj
git add Palace.xcodeproj/project.pbxproj
set +e
SIGN_CLEAN_OUT=$(bash "$GIT_HOOK" 2>&1)
SIGN_CLEAN_EXIT=$?
set -e
if [ "$SIGN_CLEAN_EXIT" -ne 0 ]; then
  echo "FAIL: a blank team spuriously blocked the git pre-commit hook (exit $SIGN_CLEAN_EXIT)"
  echo "$SIGN_CLEAN_OUT" | sed 's/^/    /'
  exit 1
fi
cp "$TMPDIR/pbxproj.orig" Palace.xcodeproj/project.pbxproj
git add Palace.xcodeproj/project.pbxproj

echo "PASS: 14 assertions — hook blocks violations, identifies detector, honors both"
echo "      bypass envvars, passes a clean diff (no detector spuriously blocks),"
echo "      and the unsynchronized-sendable-mock, auth-challenge-async-form,"
echo "      opaque-blob-egress, formatter-in-function, fixed-font-size (with screen-title and reduce-motion), no-raw-urlsession"
echo "      and swift-sources-compiled"
echo "      detectors each fire on a violation and clean-pass on the fix."
exit 0
