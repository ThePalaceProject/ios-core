---
name: voiceover-speech-test
description: Write and run a VoiceOver speech test (XCUIVoiceOverService) that asserts what VoiceOver actually says in Palace. Use by default for any issue or change about VoiceOver - spoken labels, values, traits, hints, reading order, focus movement after a tap or link, announcements, rotors, footnotes or web content in the reader - and for any accessibility regression a patron reports with VoiceOver on. A passing speech test is the evidence for the VoiceOver behaviour it covers. Needs Xcode 27 and an iOS 27 simulator.
tools: Bash, Read, Edit, Grep, Glob
---

# /voiceover-speech-test - assert what VoiceOver says

## When to use it

Use it for any change or bug where the question is "what does VoiceOver say,
and where does focus go?". The accessibility tree is not proof of speech. The
EPUB reader's tree labelled a footnote reference "Footnote 1" while VoiceOver
said "1 Link" (PP-5669). Unit tests on labels passed that bug, and the in-process audit
(`CriticalScreensVoiceOverAuditTests`) does not reach web content. A speech test turns
VoiceOver on in the simulator, moves focus as a patron does, and asserts the
utterance.

Add or update a speech test when a change touches a VoiceOver label, value,
trait, hint, reading order or focus movement. `current()` returns the last
utterance, which includes an announcement the app posts with
`UIAccessibility.post(.announcement)` while it is spoken; poll it to hear one
(see `BookDetailSpeechTests.utterancesUntilFocusSettles`). A short
announcement can fall between polls, so assert order, not absence. Braille or
a real voice need a device.

## Requirements

- Xcode 27 (the Xcode 27 SDK ships `XCUIDevice.shared.voiceOverService`) and an
  iOS 27.x simulator.
- On an older SDK or runtime, `setUpWithError` throws `XCTSkip`: the test
  reports skipped and never launches the app. A skip is not a pass.
- CI runs Xcode 26.6, so the UI Journeys job reports these tests skipped until
  CI moves to Xcode 27 (PP-5641). Until then the local run is the gate.

## Where things are

All under `PalaceUITests/VoiceOver/`:

- `Support/VoiceOverSpeech.swift` wraps the service: `enable()`, `disable()`,
  `current()` (the element VoiceOver is on now), `next()` (one swipe forward),
  `moveForward(until:maxSteps:)`. Every call adds to `transcript`.
- `Support/VoiceOverSpeechTestCase.swift` is the base class (a
  `JourneyTestCase`): `startVoiceOver()`, `expectSpoken(_:)`,
  `expectSpoken(where:described:)`, `speech`, `defaultMaxSteps` (40).
- `Support/SpokenText.swift` holds every expected utterance, grouped by screen.
- One class per patron flow: `SettingsSpeechTests`, `SignInSpeechTests`,
  `CatalogSpeechTests`, `BookDetailSpeechTests`, `MyBooksSpeechTests`,
  `ReaderFootnoteSpeechTests`. Copy the closest one.

Background: the "VoiceOver speech tests" section of
`docs/Testing/accessibility-audit-coverage.md`.

## Write a test

1. Launch the fixture library and walk to the screen with VoiceOver OFF, using
   the journey helpers (`launch(scenario:resetState:)`, `openTab(_:)`,
   `waitFor(_:_:)`, `tapWhenHittable(_:_:)`, `signInWithLibraryCard()`,
   `borrowFixtureBookFromDetailPage()`). Driving with VoiceOver on is slower and
   changes what taps do.
2. Call `try startVoiceOver()`. It registers the teardown that turns VoiceOver
   off, prints the transcript to the log and attaches it to the result.
3. Move focus and assert:
   - `try expectSpoken(SpokenText.X.y)` swipes forward until the exact
     utterance, and fails with the transcript at the cap or the screen end.
   - `XCTAssertEqual(try speech.next(), SpokenText.X.z)` asserts the very next
     element (reading order).
   - `try speech.current()` reads the focused element after a tap or after
     focus moves.
4. Put each new expected string in `SpokenText.swift`. Record it from a real
   run: the utterance is label, value, traits and hint joined by spaces, for
   example `"Download Only on Wi-Fi Switch button off Double tap to toggle setting."`.
5. Name the test as a behaviour (`testFootnote_FollowedWithVoiceOver_IsAnnouncedAndReturns`)
   with a one or two line doc comment on what the patron hears and why.

The service has no "activate" call. Focus an element with `tap()` and activate
it with `doubleTap()`, as a patron does with VoiceOver on.

A new file goes in the `PalaceUITests` target:
`ruby scripts/pbxproj_add_swift.rb --force-targets --targets PalaceUITests --group PalaceUITests/VoiceOver <file>`
(without `--force-targets` a `*Tests.swift` file goes to `PalaceTests`).

### Reader web content (EPUB)

- In recorded runs, utterances for web text were cut at about 64 characters.
  Assert with `hasPrefix` or `contains`, not equality, for long paragraphs.
- At the end of a screen `moveForward` repeats the last element;
  `moveForward(until:maxSteps:)` stops after two repeats and returns nil.
- Following a link moves focus from page script after the scroll ends, so the
  first `current()` can still be the link. Read again until it changes
  (copy the private `currentAfterFocusSettles()` from `ReaderFootnoteSpeechTests`).
- Set `continueAfterFailure = true` only after `startVoiceOver()`, so each
  speech criterion reports on its own but a failed setup step stops the test.

### Pin known-wrong speech

When VoiceOver says the wrong thing today and the fix is a separate change,
assert the RIGHT text inside a strict expected failure. The example shows the
shape; no test on develop has a pin today, because the footnote fix removed it:

```swift
XCTExpectFailure("VoiceOver reads the bracketed number, not the footnote label") {
    XCTAssertTrue(spoken.contains(SpokenText.Footnote.referenceLabel), "spoke \"\(spoken)\"")
}
```

`XCTExpectFailure` is strict by default: when the fix lands, the assertion
passes, the test fails as an unexpected pass, and the fix PR removes the
wrapper. Never set `isStrict = false` for speech.

## Run it

Use an iOS 27 simulator that no other run is using. One class:

```bash
xcodebuild test -project Palace.xcodeproj -scheme PalaceUITests \
  -destination 'platform=iOS Simulator,name=iPhone 17e,OS=27.2' \
  -only-testing:PalaceUITests/BookDetailSpeechTests \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""
```

Add one `-only-testing:` per extra class. To pick one simulator, use
`-destination 'platform=iOS Simulator,id=<UDID>'`. A local wrapper that picks the
simulator and build folder is fine; keep the `-scheme PalaceUITests` and
`-only-testing` arguments.

Read the result:

- The run ends `** TEST SUCCEEDED **`. Check the `Executed N tests, with M
  failures` line: a count of 0 executed, or every test `skipped`, means the SDK
  or runtime is wrong, not a pass.
- Expected failures are counted apart from failures and do not fail the run.
- Each test prints `VoiceOver transcript for <test>:` followed by numbered
  utterances. On a failure the transcript is attached to the result bundle and
  quoted in the failure message.
- If a run is killed, turn VoiceOver off in the simulator's Settings >
  Accessibility before the next UI test.

To prove the test can fail, change one `SpokenText` value and run again: it
must fail and show the transcript. Revert after.

## Report it on the PR

Quote the utterances on the PR's `Accessibility:` line, with the class, the
simulator runtime and the result, for example:

```
Accessibility: BookDetailSpeechTests on iOS 27.2: "A Field Guide to Quiet Harbors Heading", "June Calloway", "Borrow Button" in order; 2 tests, 0 failures.
```

For a pinned wrong utterance, quote what VoiceOver says now and name the
expected failure. Behaviour the test covers needs no separate device check;
name only what it cannot cover (Braille, a real voice, device-only gestures).
