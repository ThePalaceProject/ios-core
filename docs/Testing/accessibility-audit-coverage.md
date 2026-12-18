# Accessibility audit coverage

**Status:** as built · **Updated:** 2026-12-10

This page lists which tool covers which accessibility check, and how the
runtime audit and its baseline work.

## What each tool covers

| Capability | Tool | Status |
|---|---|---|
| Missing `.accessibilityLabel` / `.accessibilityIdentifier` on changed UI files (static) | `scripts/verify-pr.sh` a11y gate | active, blocks |
| New fixed font sizes, screens without a navigation title, and animations that ignore Reduce Motion in app code | `scripts/check-fixed-font-size.py` (pre-commit, `verify-pr.sh`, Tooling Checks) | active, blocks added lines |
| Fixed font sizes anywhere in app code: every font under `Palace/` scales or carries a `// fixed-font-size: <reason>` escape | `test_app_code_has_no_fixed_font_size_without_a_reason` in `scripts/tests/test_check_fixed_font_size.py` (Tooling Checks) | active, the baseline is zero |
| Fonts that scale, and rows that fit a phone width at the largest text size (book buttons, book detail information rows, reader settings popover); book detail section headings that show the whole word, and a collapsed book detail header (`CollapsedBookHeaderLayout`) whose background covers its title, author and buttons; loan lines (`LoanStatusRow`, the My Books due date and the borrow sheet) that keep their full wrapped height, and the borrow sheet that opens full height and scrolls | `PalaceTests/Accessibility/LargestTextSizeLayoutTests.swift` | active, unit tests |
| The book page on a screen at least 600 points wide (a phone on its side, an iPad): title, authors and Borrow button beside the cover and in full, a small cover above the title at the accessibility sizes, the small header once the buttons scroll away, bar button colors over a scrolled page, and no empty header after a turn; the header buttons in the color of the title across cover colors; what VoiceOver says on a phone on its side | `PalaceTests/Book/WideBookPageTests.swift`, `PalaceTests/Book/BookPageLayoutTests.swift`; `testHeaderButtons_AcrossCoverColors_UseTheColorOfTheTitle` in `ContrastAndDifferentiateWithoutColorTests`; `BookDetailSpeechTests.testBookDetail_OnItsSideAtDefaultText_SpeaksTheWholePageInOrder` and `…OnItsSideAtLargestText…` (speech) | active, unit tests; speech tests as below |
| What a screen change checked for accessibility | `Accessibility:` line in the PR template, required by `scripts/check-pr-hygiene.py` | active |
| Static WCAG 2.1 AA analysis of Swift sources | replaced: the external static analyzer's CI lane was removed on 2026-12-02 (the project does not depend on outside tools). Its fixed-font, screen-title and Reduce Motion rules are in `scripts/check-fixed-font-size.py`; missing labels, hit regions, contrast and Dynamic Type are checked at runtime by the audit below | replaced |
| Contrast / white-on-white, light **and** dark | simdrive `visual_checks` (vision review, both appearances) | **active** — caught the PP-4168 dark-mode contrast bug |
| What VoiceOver speaks: the utterance for each element as focus moves, and where focus lands after activating a control | `XCUIVoiceOverService` speech tests in `PalaceUITests/VoiceOver/` | written; run locally with Xcode 27 on an iOS 27 simulator; skipped in CI until CI moves to Xcode 27 |
| Book row custom actions (the Actions rotor): which of the row's buttons are offered, in order, per state, and the row's busy value | `BookListRowAccessibilityTests` (in process, reads the row element's `accessibilityCustomActions`); `MyBooksSpeechTests.testMyBooks_BookRowActions_NameTheRowButtons` (speech) | active, unit tests; speech test as above |
| VoiceOver announcements + other rotor custom actions (dynamic) | simdrive `get_announcements`, `perform_accessibility_action` | **capability, not a standing suite** — driven on demand. No journey files exist in this repo: `.simdrive/` is absent and nothing under it is tracked. |
| Element-level runtime audit: contrast, hit region, clipped text, missing description, Dynamic Type support | `XCUIApplication.performAccessibilityAudit` in `PalaceUITests/AccessibilityAuditTests.swift` | blocks the UI Journeys run on a new finding; another iOS version or device warns with no verdict |
| Contrast of the app's own named colors (default and Increase Contrast variants), the book detail header text color, the book detail description fade (only when the text overflows), the My Books loan line colors, and the checkmark shown on selected options with Differentiate Without Color | `PalaceTests/Accessibility/ContrastAndDifferentiateWithoutColorTests.swift` (unit tests on `WCAGContrast`, `BookDetailHeaderStyle`, `BookDetailView.descriptionOverflows`, `SelectionCue`; a render of `NormalBookCell.loanTermsRow`) | active |
| Layout at the largest text size | the same audit, launched at `UICTContentSizeCategoryAccessibilityXXXL` | same gate; first screenful only |
| VoiceOver reach, labels, double-tap activation and 44x44 pt touch targets, in process | `AccessibilityTraversalAudit` in `PalaceTests/Accessibility/Runtime/`: `CriticalScreensVoiceOverAuditTests` (catalog lane, book detail, EPUB reader chrome, audiobook full and mini player), `ShelfAndLibraryListAccessibilityAuditTests` (sort and filter buttons, Add Library search field); `BookDetailCollapsedHeaderAccessibilityTests` in `PalaceTests/Book/` uses it to check one Borrow button at rest and once the header collapses | unit tests, fail on a violation |
| Touch reaches a newly presented sheet. VoiceOver activates controls without hit testing, so a sheet that ignores touch can still pass the speech and traversal checks | `AccountListPresentationTouchTests` in `PalaceTests/Settings/AddLibrarySheetTests.swift` (Add Library sheet and the first-run library picker: a window hit test after the presentation ends) | active, unit tests |

## Runtime audit

`AccessibilityAuditTests` and `AccessibilityAuditLargestTextTests` launch the
app against the UI journey fixtures (see [`UI_JOURNEYS.md`](UI_JOURNEYS.md)),
walk to each screen and run the audit three times. Screens: Settings, Add
Library, sign-in, catalog, book detail, My Books and the EPUB reader's controls.
The audit sees only what is on screen, so findings below the first screenful
are not measured. EPUB page text is web content that follows the reader's own
font settings, not the system text size.

The tests record findings and do not fail on them. Each test writes
`<screen>.<textSize>.json` to the directory in `TEST_RUNNER_A11Y_AUDIT_OUTPUT`
(and attaches it to the result bundle). `scripts/check-a11y-audit-baseline.py`
compares the records with `PalaceUITests/AccessibilityAudit/baseline.json`:

- A finding is keyed by screen, text size, audit type, element type and element
  (identifier, else label, else `<none>`; a date label reads `<date>` because it
  follows the time zone). The audit's description text is kept for reading but
  is not part of the key. Rewording a label shows as one new finding and one
  baseline finding not seen.
- A finding seen in at least two of the three passes and not in the baseline is
  new and fails.
- A baseline finding seen in no pass is reported as `not seen (not gated)` and
  listed in the job summary. It does not fail the run: a missing finding does
  not make accessibility worse, and a screen can show a finding in one run and
  not the next (see the `volatile` entries). When it is fixed, remove it with
  `--update`. Example: the element-less contrast finding on Settings at the
  largest text size was in every pass before the Settings title became inline,
  and in none after.
- The audit sometimes reports an issue whose element is gone when it is read;
  in that pass such issues stand for unseen known findings of the same type,
  one for one. `--update` refuses to add findings unless `--allow-new` is
  passed.
- An expected screen with no record, an incomplete record, or fewer elements
  than its `minElements` fails: the audit did not run on a loaded screen.
- If the Settings row at the largest size is missing or not at least 1.2 times
  its default height, the run fails: the text size did not take effect.
- Records from another iOS version than the baseline's, or from more than one,
  give no verdict (exit 3); contrast and Dynamic Type results change between iOS
  releases. `--update` refuses an incomplete run or another runtime.
- `ignore` entries drop findings and `volatile` entries report them without
  gating; each needs a reason.
- Text laid out behind the tab bar at the first screenful is read against the
  bar, so it fails contrast although it is label on white once scrolled into
  view. Those elements are `volatile` (book detail's INFORMATION rows, the
  Settings rows at the bottom edge, the My Books time-left and due-date lines).
- Text kept in the view tree at zero opacity is still audited. Book detail
  builds its collapsed header only while it is shown for this reason.
- VoiceOver drops a view faded to zero opacity only while nothing sets an
  accessibility-hidden value on it. An explicit `accessibilityHidden(false)`
  keeps it in the tree, so book detail's expanded title block, faded out when
  the header collapses, must leave that value unset on its buttons
  (`BookDetailCollapsedHeaderAccessibilityTests`).
- Book detail's header is gray until the cover's color is computed, and the
  Back button's contrast is read against whichever is on screen. The test
  waits until a header pixel is colored and steady in two screenshots before
  it audits, and fails by name if the header never takes the color.

Run and compare locally:

```bash
mkdir -p /tmp/a11y && TEST_RUNNER_A11Y_AUDIT_OUTPUT=/tmp/a11y \
  xcodebuild test -project Palace.xcodeproj -scheme PalaceUITests \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5' \
  -only-testing:PalaceUITests/AccessibilityAuditTests \
  -only-testing:PalaceUITests/AccessibilityAuditLargestTextTests \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""
python3 scripts/check-a11y-audit-baseline.py --findings /tmp/a11y          # compare
python3 scripts/check-a11y-audit-baseline.py --findings /tmp/a11y --report # summary table
```

In CI the audit runs with the UI journeys (`.github/workflows/ui-journeys.yml`):
nightly, on pull requests with the `full-ci` label, and on pull requests into
`main`, `release/*` and `hotfix/*`. The step after the journeys runs the
comparison and fails the job on a new finding or a missing record; a
different iOS version or device from the baseline's is a warning with no
verdict. Pull requests into `develop` that change a screen do not run it yet;
that trigger waits for measured run times and volatility, since each run takes
a macOS runner. The baseline is recorded from a CI run's `a11y-audit`
artifact (`--update`, with `--allow-new` only for a new runtime or device).
The baseline comes from a CI run on the CI device, an iPhone 17 Pro on iOS
26.5 (`scripts/reference-toolchain.ini`). A local run on another device, such
as an iPhone 17 Pro Max, gives no verdict: its screen size changes which
elements are on screen, and so the findings. A missing or incomplete record
fails on any device.

## VoiceOver speech tests

The audit checks the accessibility tree. It cannot tell whether VoiceOver
speaks a label: on 2026-12-04 the EPUB reader's tree labelled a footnote
reference "Footnote 1", and VoiceOver said "1 Link". The speech tests turn
VoiceOver on with `XCUIDevice.shared.voiceOverService` (Xcode 27 SDK, iOS 27
runtime), move focus, and assert what VoiceOver says.

- `Support/VoiceOverSpeech.swift` wraps the service: `enable`, `disable`,
  `next`, `previous`, `current`, and `moveForward(until:maxSteps:)`, which
  stops at a step cap or when focus stops moving. Every call keeps a
  transcript.
- `Support/VoiceOverSpeechTestCase.swift` is the base class. A test walks to
  its screen with VoiceOver off, calls `startVoiceOver()`, then
  `expectSpoken(_:)`. A failure names the missing utterance and attaches the
  transcript. VoiceOver is turned off before the journey's own cleanup, and
  the test fails if it stays on.
- `Support/SpokenText.swift` holds every expected utterance. A label change is
  a one-line change there.
- One test class per patron flow. A behaviour that is wrong today is wrapped in
  `XCTExpectFailure` (strict), so the run stays green and the fix shows up as an
  unexpected pass that removes the wrapper.

The service has no "activate" or rotor call. A test focuses an element with a tap and
activates it with a double tap, as a patron does with VoiceOver on. A
one-finger swipe down on the focused element (`swipeDown()`) moves to its next
custom action, and `current()` then returns the action's name. To adjust an
adjustable element, swipe the whole window (`app.swipeUp()`, `app.swipeDown()`):
a swipe that starts on a 44 pt element is too short for VoiceOver, and it
leaves even the native playback speed slider unchanged.
`AudiobookPlayerSpeechTests` adjusts the audiobook seek bar this way, playing
and paused. The double
tap lands on the element's centre, so `ReaderFootnoteSpeechTests` also checks
that a followed note sits below the reader's navigation bar, which VoiceOver
keeps shown.

On an older SDK or runtime, `setUpWithError` throws `XCTSkip`, so the tests
report skipped and do not launch the app. The UI Journeys job runs Xcode 26.6,
so it reports them skipped until CI moves to Xcode 27.

Run them locally (Xcode 27, iOS 27 simulator):

```bash
xcodebuild test -project Palace.xcodeproj -scheme PalaceUITests \
  -destination 'platform=iOS Simulator,name=iPhone 17e,OS=27.2' \
  -only-testing:PalaceUITests/SettingsSpeechTests \
  -only-testing:PalaceUITests/AddLibrarySpeechTests \
  -only-testing:PalaceUITests/CatalogSpeechTests \
  -only-testing:PalaceUITests/BookDetailSpeechTests \
  -only-testing:PalaceUITests/SignInSpeechTests \
  -only-testing:PalaceUITests/MyBooksSpeechTests \
  -only-testing:PalaceUITests/ReaderFootnoteSpeechTests \
  -only-testing:PalaceUITests/AudiobookPlayerSpeechTests \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""
```

Run `BookDetailSpeechTests` on an iPhone SE (3rd generation) too. Its
long-title tests pin that VoiceOver keeps its place while the book page's header
collapses. On an iPhone 17e the title block fits at the default
size, xxxLarge and AX3, and those tests pass without that behavior.

Each test turns VoiceOver on in the simulator and off again in teardown. If a
run is killed, turn it off in the simulator's Settings > Accessibility.

## Gaps

- The PDF reader and the audiobook player are not in the runtime audit: the
  fixtures have no PDF, and only the `journey_audiobook_playback` scenario
  plays the fixture audiobook (the speech tests use it). Adding either screen
  also needs a CI run to record its baseline. Until then the audiobook player's controls are
  checked in process by `CriticalScreensVoiceOverAuditTests`, the PDF reader's
  VoiceOver page controls by `PDFAccessibilityToolbarTests`, and both screens
  by hand in the simulator with a test library's titles.
- VoiceOver announcements and reading order are not covered by the audit.
  The VoiceOver speech tests cover reading order and spoken text on the
  screens they walk. `current()` reports the last utterance, so an
  announcement posted with `UIAccessibility.post(.announcement)` is heard
  only when the test polls while it is spoken:
  `BookDetailSpeechTests.testBorrow_WithVoiceOver_FocusLandsOnReadAfterStatus`
  polls four times a second and checks that "Download completed" comes
  before focus lands on Read. Announcement order is covered in process by
  `AnnouncementCoalescingTests`, which drives
  `TPPAccessibilityAnnouncementCenter` with a manual clock (a book's queued
  status messages collapse to the latest; `whenAnnouncementsSettle` waits for
  the last one to finish).
