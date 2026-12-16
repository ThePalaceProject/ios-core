//
//  CriticalScreensVoiceOverAuditTests.swift
//  PalaceTests
//
//  VoiceOver audit of the catalog lane, book detail, EPUB reader chrome and
//  audiobook player: every expected control is reachable, labelled, and a
//  double-tap reaches its handler, proven by a witness rather than the
//  activation call's return value. Shaped after #819 (double-tap that did
//  nothing) and #811 (missing narrator label). Not covered: WKWebView page
//  content, swipe order, rotors, anything behind sign-in.
//

import XCTest
import SwiftUI
import UIKit
import ReadiumShared
import PalaceAudiobookToolkit
@testable import Palace
import PalaceBookModel
import PalaceUtilities

@MainActor
final class CriticalScreensVoiceOverAuditTests: XCTestCase {

    private var host: AccessibilityAuditHost?

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func tearDown() {
        host?.tearDown()
        host = nil
        // No NoNetworkURLProtocol enable/disable here: PalaceTestSetup registers
        // it once for the whole run, and a disable() would unregister it for
        // every test that follows.
        super.tearDown()
    }

    // MARK: - Catalog lane

    func testCatalogLane_everyControlIsReachableLabeledAndDoubleTapOpensItsOwnBook() {
        let gatsby = TPPBookMocker.mockBook(identifier: "a11y-lane-gatsby", title: "The Great Gatsby", authors: "F. Scott Fitzgerald")
        let audiobook = TPPBookMocker.snapshotAudiobook()
        let untitled = TPPBookMocker.mockBook(identifier: "a11y-lane-untitled", title: "Untitled Work", authors: nil)
        var selected: [String] = []
        var moreTapped: [String] = []

        let lane = CatalogLaneRowView(
            title: "Staff Picks",
            books: [gatsby, audiobook, untitled],
            moreURL: URL(string: "https://example.com/lanes/staff-picks"),
            onSelect: { selected.append($0.identifier) },
            onMoreTapped: { title, _ in moreTapped.append(title) }
        )
        let host = mount(UIHostingController(rootView: lane))

        let moreLabel = String(format: Strings.Generic.moreBooksInLane, "Staff Picks")
        let report = assertEveryControlIsReachableAndActivates(
            "Catalog lane",
            host: host,
            witnesses: [
                moreLabel: { moreTapped == ["Staff Picks"] },
                gatsby.voiceOverLabel: { selected.last == gatsby.identifier },
                audiobook.voiceOverLabel: { selected.last == audiobook.identifier },
                untitled.voiceOverLabel: { selected.last == untitled.identifier }
            ]
        )

        XCTAssertEqual(selected, [gatsby.identifier, audiobook.identifier, untitled.identifier],
                       "each cover's double-tap must open that cover's book, once, in lane order")
        let heading = report.element(labeled: "Staff Picks")
        XCTAssertNotNil(heading, "the lane title must be reachable")
        XCTAssertTrue(heading?.traits.contains(.header) ?? false,
                      "the lane title must be a heading so the VoiceOver heading rotor can jump between lanes")
    }

    // MARK: - Book detail

    func testBookDetail_everyControlIsReachableLabeledAndActivates() {
        let (container, coordinator) = makeDetailContainer()
        coordinator.push(.catalogLaneMore(title: "Staff Picks", url: URL(string: "https://example.com/lanes/staff-picks")!))
        let book = TPPBookMocker.snapshotEPUB()
        // Long enough to overflow the collapsed description, so More is offered.
        book.summary = String(repeating: "A timeless classic of the Jazz Age, told by a narrator who moves next door. ", count: 12)

        let root = NavigationStack { BookDetailView(book: book) }
            .environment(\.appContainer, container)
        let host = mount(UIHostingController(rootView: root))
        host.settle(0.6)

        let helpLabel = "Get Help — chat with our support bot"
        assertEveryControlIsReachableAndActivates(
            "Book detail",
            host: host,
            witnesses: [
                Strings.BookDetailView.more.capitalized: {
                    AccessibilityTraversalAudit.traverse(host.window)
                        .contains { $0.label == Strings.BookDetailView.less.capitalized }
                },
                Strings.Generic.goBack: { coordinator.path.isEmpty },
                helpLabel: { host.window.rootViewController?.presentedViewController != nil }
            ],
            // `BookDetailView(book:)` builds its view model from
            // `AppContainer.production()`, whose download center uses its own
            // URLSession: a double-tap on Borrow would start a real borrow and
            // download. Borrow is still checked for reachability, label and
            // frame; its activation is not fired.
            notFired: [Strings.BookButton.borrow],
            resetAfterActivation: { host.dismissPresented() }
        )
    }

    /// A description that fits the collapsed height is drawn at full opacity
    /// with no More button: the fade is only for text that continues.
    func testBookDetail_shortDescription_offersNoMoreButton() {
        let (container, _) = makeDetailContainer()
        let book = TPPBookMocker.snapshotEPUB()
        book.summary = "A timeless classic."
        let root = NavigationStack { BookDetailView(book: book) }
            .environment(\.appContainer, container)
        let host = mount(UIHostingController(rootView: root))
        host.settle(0.6)

        let labels = AccessibilityTraversalAudit.traverse(host.window).map(\.label)
        XCTAssertTrue(labels.contains { $0.contains("A timeless classic.") },
                      "the description must be in the tree, or the absence below proves nothing: \(labels)")
        XCTAssertFalse(labels.contains(Strings.BookDetailView.more.capitalized), "\(labels)")
    }

    // MARK: - Book detail at the largest text size

    /// At the largest size INFORMATION is a VoiceOver heading read as the plain word, kept
    /// at the full headline size and wrapped onto a second line inside the text column.
    func testBookDetail_atLargestTextSize_informationHeadingIsAFullSizeWrappedHeading() throws {
        let host = mountLargestTextDetail(book: TPPBookMocker.snapshotEPUB())
        let column: CGFloat = 402 - 60
        let lineHeight = UIFont.preferredFont(
            forTextStyle: .headline,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        ).lineHeight

        let elements = AccessibilityTraversalAudit.traverse(host.window)
        let heading = try XCTUnwrap(elements.first { $0.label == Strings.BookDetailView.information.uppercased() },
                                    "no INFORMATION heading in the tree")

        XCTAssertTrue(heading.traits.contains(.header), "INFORMATION is not a heading")
        XCTAssertGreaterThanOrEqual(heading.frame.height, lineHeight * 1.8, "the heading is \(heading.frame.height) points tall")
        XCTAssertLessThanOrEqual(heading.frame.width, column)
    }

    /// At the largest size, once the header collapses, its colored background reaches below
    /// the collapsed title, author and buttons.
    func testBookDetail_atLargestTextSize_collapsedHeaderBackgroundCoversItsContent() throws {
        let book = TPPBookMocker.snapshotEPUB()
        let host = mountLargestTextDetail(book: book)
        let scrollView = try XCTUnwrap(host.window.firstSubview(of: UIScrollView.self))

        for offset in stride(from: CGFloat(100), through: 1200, by: 100) {
            scrollView.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            host.settle(0.1)
        }
        host.settle(0.6)

        let elements = AccessibilityTraversalAudit.traverse(host.window)
        let collapsedTitle = try XCTUnwrap(elements.filter { $0.label == book.title }.min { $0.frame.minY < $1.frame.minY })
        let headerContent = elements.filter {
            $0.frame.minY >= collapsedTitle.frame.minY - 1 && $0.frame.minY < collapsedTitle.frame.maxY + 200
                && ($0.label == book.title || $0.label == book.authors || $0.isActionable)
        }
        let contentBottom = try XCTUnwrap(headerContent.map(\.frame.maxY).max())
        let backgroundBottom = try XCTUnwrap(headerBackgroundBottom(in: host.window))

        XCTAssertGreaterThanOrEqual(backgroundBottom, contentBottom - 1,
                                    "the collapsed header's content runs below its background: \(headerContent.map(\.displayName))")
    }

    private func mountLargestTextDetail(book: TPPBook) -> AccessibilityAuditHost {
        let (container, _) = makeDetailContainer()
        let root = NavigationStack { BookDetailView(book: book) }
            .environment(\.appContainer, container)
            .environment(\.dynamicTypeSize, .accessibility5)
        let host = mount(UIHostingController(rootView: root))
        host.settle(0.6)
        return host
    }

    /// The first row, scanning down the window's left edge, drawn in the page's background
    /// color (read at the bottom-left corner): the bottom of the colored header background.
    private func headerBackgroundBottom(in window: UIWindow) -> CGFloat? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { context in
            window.layer.render(in: context.cgContext)
        }
        guard let cgImage = image.cgImage, let data = cgImage.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return nil }
        let rowBytes = cgImage.bytesPerRow, pixelBytes = cgImage.bitsPerPixel / 8
        func pixel(_ y: Int) -> [UInt8] {
            let start = y * rowBytes + 1 * pixelBytes
            return (0..<3).map { bytes[start + $0] }
        }
        let page = pixel(cgImage.height - 2)
        for y in 1..<cgImage.height where pixel(y) == page {
            return CGFloat(y)
        }
        return nil
    }

    // MARK: - Book covers

    /// The detail cover and badge are decorative, so VoiceOver has no stop on them.
    /// Without its hidden flag the `.ignore` cover container is an unlabeled cover-sized stop, hence the empty-label check.
    func testBookDetail_audiobookCover_isNotAVoiceOverStop() {
        let (container, _) = makeDetailContainer()
        let book = TPPBookMocker.snapshotAudiobook()
        book.coverImage = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { context in
            UIColor.gray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }
        let root = NavigationStack { BookDetailView(book: book) }
            .environment(\.appContainer, container)
        let host = mount(UIHostingController(rootView: root))
        host.settle(0.6)

        let elements = AccessibilityTraversalAudit.traverse(host.window)
        let tree = elements.map { "\($0.displayName) traits=\($0.traits.rawValue) frame=\($0.frame.integral)" }
            .joined(separator: "\n")

        XCTAssertTrue(elements.contains { $0.label.contains(book.title) },
                      "the detail screen must be in the tree, or the absence below proves nothing")
        let badge = Strings.Generic.audiobook
        let coverStops = elements.filter {
            $0.label.isEmpty || $0.label == badge || $0.label.hasPrefix("Cover image for") || $0.traits.contains(.image)
        }
        XCTAssertEqual(coverStops.map(\.displayName), [],
                       "the cover or badge is a VoiceOver stop (unlabeled, labelled as cover or badge, or an image)\n\(tree)")
    }

    // MARK: - EPUB reader chrome

    func testEPUBReaderChrome_withVoiceOverChromeShown_everyControlIsReachableLabeledAndActivates() throws {
        let hub = NavigationCoordinatorHub(tabRouterHub: nil)
        let coordinator = NavigationCoordinator()
        hub.register(coordinator, for: nil)
        coordinator.push(.catalogLaneMore(title: "Staff Picks", url: URL(string: "https://example.com/lanes/staff-picks")!))

        let publication = Publication(manifest: Manifest(
            metadata: Metadata(title: "Reader Chrome Fixture", languages: ["en"]),
            readingOrder: [Link(href: "chapter1.xhtml", mediaType: .xhtml)]
        ))
        let reader = try ChapterTapRecordingReader(
            publication: publication,
            book: TPPBookMocker.snapshotEPUB(),
            initialLocation: nil,
            navigationHub: hub
        )
        let nav = UINavigationController(rootViewController: reader)
        let mountedAt = Date()
        let host = mount(nav)
        // A sighted tap reveals the navigation bar; VoiceOver adds the
        // previous/next chapter toolbar. `UIAccessibility.isVoiceOverRunning`
        // cannot be set from a test, so both are driven through the same
        // entry points the reader uses.
        reader.toggleNavigationBar()
        reader.updateViewsForVoiceOver(isRunning: true)
        host.settle(0.6)
        reader.manualNavigationPending = false
        reader.didStartManualNavigation = false

        let bookmarkStrings = Strings.TPPBaseReaderViewController.self
        assertEveryControlIsReachableAndActivates(
            "EPUB reader chrome",
            host: host,
            witnesses: [
                // Previous/next chapter hand off to the Readium navigator
                // asynchronously; their handlers mark a manual navigation
                // before doing so, which is the witness (the one-chapter
                // fixture has nowhere to turn to). The reader clears that mark
                // on every location change, and its first one can arrive during
                // this check, so the witness is the recorded mark.
                bookmarkStrings.previousChapter: { reader.didStartManualNavigation },
                bookmarkStrings.nextChapter: { reader.didStartManualNavigation },
                Strings.Generic.goBack: { coordinator.path.isEmpty },
                Strings.Generic.searchInBook: { reader.presentedViewController != nil },
                Strings.Generic.tableOfContents: { nav.viewControllers.count == 2 },
                Strings.TPPEPUBViewController.readerSettings: { reader.presentedViewController != nil },
                // The fixture book is not in the registry, so saving the
                // bookmark fails and the reader shows its "Bookmarking Error"
                // alert. Either that alert or the flipped label proves the
                // double-tap reached `toggleBookmark`.
                bookmarkStrings.addBookmark: {
                    host.settle(0.7)
                    return nav.presentedViewController is UIAlertController
                        || AccessibilityTraversalAudit.traverse(host.window)
                            .contains { $0.label == bookmarkStrings.removeBookmark }
                }
            ],
            resetAfterActivation: {
                reader.manualNavigationPending = false
                reader.didStartManualNavigation = false
                host.dismissPresented()
                nav.popToRootViewController(animated: false)
                host.settle(0.2)
                // Returning from the table of contents re-hides the bar (the
                // reader's immersive default). VoiceOver keeps it visible via
                // `isVoiceOverRunning`, which a test cannot set, so show it the
                // way a tap would.
                for _ in 0..<2 where nav.isNavigationBarHidden {
                    reader.toggleNavigationBar()
                    host.settle(0.1)
                }
                reader.updateViewsForVoiceOver(isRunning: true)
            },
            stateWhenNotObserved: {
                // The Add Bookmark check has failed on busy CI machines for a reason
                // that is not known, so a failure reports what the reader had reached.
                let presented = nav.presentedViewController.map { "\(type(of: $0))" } ?? "nothing"
                let showsRemoveBookmark = AccessibilityTraversalAudit.traverse(host.window)
                    .contains { $0.label == bookmarkStrings.removeBookmark }
                return """
                has a location: \(reader.navigator.currentLocation != nil), \
                shows Remove Bookmark: \(showsRemoveBookmark), \
                presents: \(presented), \
                chapter change pending: \(reader.manualNavigationPending), \
                seconds since mount: \(String(format: "%.1f", Date().timeIntervalSince(mountedAt)))
                """
            }
        )
    }

    // MARK: - Audiobook player

    func testAudiobookFullPlayer_everyControlIsReachableLabeledAndActivates() {
        let (presenter, session) = makeAudiobookPresenter()
        presenter.expand()
        let host = mountPlayer(presenter, session)
        host.settle(0.8)

        let generic = Strings.Generic.self
        assertEveryControlIsReachableAndActivates(
            "Audiobook player (full)",
            host: host,
            checkTouchTargets: true,
            witnesses: [
                generic.close: { session.stopPlaybackCallCount == 1 },
                generic.minimizePlayer: { !presenter.isPlayerExpanded },
                generic.tableOfContents: { host.window.rootViewController?.presentedViewController != nil },
                generic.skipBackSeconds(Self.backSkip): { session.skipBackCallCount == 1 },
                generic.playAudiobook: { session.togglePlayPauseCallCount == 1 },
                generic.skipForwardSeconds(Self.forwardSkip): { session.skipForwardCallCount == 1 },
                generic.playbackSpeedValue(PlaybackRate.normalTime.displayLabel): { host.window.rootViewController?.presentedViewController != nil },
                generic.sleepTimer: { host.window.rootViewController?.presentedViewController != nil },
                generic.addBookmark: {
                    AccessibilityTraversalAudit.traverse(host.window).contains { $0.label == generic.bookmarkAdded }
                }
            ],
            // AirPlay is the system `AVRoutePickerView`; firing it opens the
            // system route picker, which the test cannot dismiss. It is still
            // checked for reachability, label and frame.
            notFired: [generic.airplay],
            resetAfterActivation: {
                host.dismissPresented()
                presenter.expand()
            }
        )
    }

    func testAudiobookMiniPlayer_everyControlIsReachableLabeledAndActivates() {
        let (presenter, session) = makeAudiobookPresenter()
        presenter.minimize()
        let host = mountPlayer(presenter, session)
        host.settle(0.8)

        let generic = Strings.Generic.self
        let book = TPPBookMocker.snapshotAudiobook()
        let nowPlaying = String(format: generic.nowPlayingLabelTitleAndAuthor, book.title, book.authors ?? "")
        let report = assertEveryControlIsReachableAndActivates(
            "Audiobook player (mini)",
            host: host,
            checkTouchTargets: true,
            witnesses: [
                // Closing from the mini bar asks for confirmation first.
                generic.closeAudiobookPlayer: { host.window.rootViewController?.presentedViewController is UIAlertController },
                nowPlaying: { presenter.isPlayerExpanded },
                generic.skipBackSeconds(Self.backSkip): { session.skipBackCallCount == 1 },
                generic.playAudiobook: { session.togglePlayPauseCallCount == 1 },
                generic.skipForwardSeconds(Self.forwardSkip): { session.skipForwardCallCount == 1 }
            ],
            resetAfterActivation: {
                host.dismissPresented()
                presenter.minimize()
            }
        )
        // What activating it does is the hint, read after a pause.
        XCTAssertEqual(report.element(labeled: nowPlaying)?.object.accessibilityHint, generic.expandPlayerHint)
    }

    /// A book with no author still gets a title-only label with no instruction
    /// in it, and the same expand hint.
    func testAudiobookMiniPlayer_withNoAuthor_labelsTheTitleAloneAndHintsTheExpand() throws {
        try assertMiniPlayerLabelsTheTitleAlone(authors: nil)
    }

    /// An empty author string takes the same title-only label, not "by " with nothing after it.
    func testAudiobookMiniPlayer_withAnEmptyAuthor_labelsTheTitleAlone() throws {
        try assertMiniPlayerLabelsTheTitleAlone(authors: "")
    }

    private func assertMiniPlayerLabelsTheTitleAlone(authors: String?) throws {
        let (presenter, session) = makeAudiobookPresenter()
        presenter.adoptBook(TPPBookMocker.mockBook(identifier: "a11y-mini-no-author", title: "Untitled Work", authors: authors))
        presenter.minimize()
        let host = mountPlayer(presenter, session)

        let label = String(format: Strings.Generic.nowPlayingCompactLabel, "Untitled Work")
        let element = try XCTUnwrap(AccessibilityTraversalAudit.traverse(host.window).first { $0.label == label },
                                    "the mini player must read \"\(label)\"")
        XCTAssertNil(AccessibilityTraversalAudit.hintPhrase(in: element.label))
        XCTAssertEqual(element.object.accessibilityHint, Strings.Generic.expandPlayerHint)
    }

    /// The seek bar is the one way to move within a chapter. A VoiceOver user
    /// moves it by swiping up or down, which needs the `.adjustable` trait and
    /// an adjustable action that seeks the player.
    func testAudiobookFullPlayer_seekBarIsAdjustableWithVoiceOverSwipes() {
        let (presenter, session) = makeAudiobookPresenter()
        presenter.expand()
        let host = mountPlayer(presenter, session)
        host.settle(0.8)

        let seekBar = AccessibilityTraversalAudit.traverse(host.window)
            .first { $0.label == Strings.Generic.playbackPosition }
        XCTAssertNotNil(seekBar, "the seek bar must be reachable")
        guard let seekBar else { return }

        XCTAssertTrue(seekBar.traits.contains(.adjustable),
                      "VoiceOver users seek by swiping up/down on an adjustable element; traits were \(seekBar.traits.rawValue)")
        let spokenBefore = seekBar.object.accessibilityValue
        seekBar.object.accessibilityIncrement()
        host.settle(0.2)
        XCTAssertEqual(session.seekFractions.count, 1, "a VoiceOver swipe up must seek the player once")
        XCTAssertGreaterThan(session.seekFractions.last ?? 0, 0, "a swipe up from the chapter start must seek forward")
        let refreshed = AccessibilityTraversalAudit.traverse(host.window)
            .first { $0.label == Strings.Generic.playbackPosition }
        XCTAssertNotEqual(refreshed?.object.accessibilityValue, spokenBefore,
                          "the spoken value must follow the step, not wait for playback to catch up")
    }

    /// A 10:00 chapter with forward 45 s and back 10 s. Playback reports 4:50
    /// while the published fraction still reads 0.50 (the two are published
    /// separately), so the live-timecode and target branches of the spoken
    /// value differ. Swipe up moves +45 s, swipe down −10 s, and VoiceOver
    /// reads each target at once.
    func testAudiobookFullPlayer_seekBarSwipes_stepByEachDirectionsIntervalAndSpeakTheTarget() throws {
        let (presenter, session) = makeAudiobookPresenter()
        presenter.progress.chapterOffset = 290
        presenter.progress.chapterTimeLeft = 310
        presenter.progress.chapterProgress = 0.5
        presenter.expand()
        let host = mountPlayer(presenter, session)

        XCTAssertEqual(try seekBarValue(in: host), "50%, 4:50", "idle: VoiceOver reads the live timecode")

        let up = 0.5 + Double(Self.forwardSkip) / 600
        try seekBar(in: host).object.accessibilityIncrement()
        host.settle(0.2)
        XCTAssertEqual(session.seekFractions.first ?? -1, up, accuracy: 0.000_001, "swipe up moves by the forward interval")
        XCTAssertEqual(try seekBarValue(in: host), "57%, 5:45", "VoiceOver reads the target, not 4:50")

        let down = up - Double(Self.backSkip) / 600
        try seekBar(in: host).object.accessibilityDecrement()
        host.settle(0.2)
        XCTAssertEqual(session.seekFractions.count, 2)
        XCTAssertEqual(session.seekFractions.last ?? -1, down, accuracy: 0.000_001, "swipe down moves by the back interval")
        XCTAssertEqual(try seekBarValue(in: host), "55%, 5:35", "the target, rounded to the nearest second")
    }

    /// Before the chapter length is known there is no honest timecode, so
    /// VoiceOver reads the percentage alone rather than a made-up 0:00.
    func testAudiobookFullPlayer_seekBar_withUnknownChapterLength_speaksOnlyThePercentage() throws {
        let (presenter, session) = makeAudiobookPresenter()
        presenter.progress.chapterProgress = 0.5
        presenter.expand()
        let host = mountPlayer(presenter, session)

        XCTAssertEqual(try seekBarValue(in: host), "50%")
        try seekBar(in: host).object.accessibilityIncrement()
        host.settle(0.2)
        XCTAssertEqual(try seekBarValue(in: host), "55%", "the 5% fallback step, spoken without a timecode")
    }

    // MARK: - Helpers

    private func mount(_ controller: UIViewController) -> AccessibilityAuditHost {
        let host = AccessibilityAuditHost(controller)
        self.host = host
        return host
    }

    /// Audits one screen and fails the test for every violation, every
    /// expected control that is not reachable, and every fired control whose
    /// witness did not observe its effect.
    ///
    /// - Parameters:
    ///   - checkTouchTargets: also fail every actionable element under 44x44 pt.
    ///   - witnesses: expected actionable labels, each with a check that its
    ///     double-tap had the intended effect. Evaluated right after that
    ///     element is activated.
    ///   - notFired: expected actionable labels that are checked for
    ///     reachability, label and frame but not activated.
    ///   - resetAfterActivation: returns the screen to its audited state so
    ///     the next element is still on screen.
    ///   - stateWhenNotObserved: describes the screen for the failure message,
    ///     read right after a witness did not observe its effect.
    @discardableResult
    private func assertEveryControlIsReachableAndActivates(
        _ screen: String,
        host: AccessibilityAuditHost,
        checkTouchTargets: Bool = false,
        witnesses: [String: () -> Bool],
        notFired: Set<String> = [],
        resetAfterActivation: @escaping () -> Void = {},
        stateWhenNotObserved: (() -> String)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> AXAuditReport {
        var observed: [String: Bool] = [:]
        var stateAtMiss: [String: String] = [:]
        let report = AccessibilityTraversalAudit.audit(
            screen: screen,
            root: host.window,
            window: host.window,
            checkTouchTargets: checkTouchTargets,
            activate: { !notFired.contains($0.label) },
            afterEachActivation: { element in
                host.settle(0.3)
                if let witness = witnesses[element.label] {
                    let wasObserved = witness()
                    observed[element.label] = wasObserved
                    if !wasObserved { stateAtMiss[element.label] = stateWhenNotObserved?() }
                }
                resetAfterActivation()
                host.settle(0.3)
            }
        )

        if report.elements.isEmpty {
            XCTFail("[\(screen)] the accessibility tree is empty; nothing was audited", file: file, line: line)
        }
        for violation in report.violations {
            XCTFail("\(violation)\n--- accessibility tree ---\n\(report.dump)", file: file, line: line)
        }

        let reachable = Set(report.actionable.map(\.label))
        for label in (Array(witnesses.keys) + Array(notFired)).sorted() where !reachable.contains(label) {
            XCTFail("[\(screen)] \"\(label)\" is not reachable as an actionable VoiceOver element\n--- accessibility tree ---\n\(report.dump)",
                    file: file, line: line)
        }

        for label in witnesses.keys.sorted() where reachable.contains(label) && observed[label] != true {
            let state = stateAtMiss[label].map { " (\($0))" } ?? ""
            XCTFail("[\(screen)] double-tap on \"\(label)\" did not produce its effect\(state)", file: file, line: line)
        }
        return report
    }

    private func makeDetailContainer() -> (AppContainer, NavigationCoordinator) {
        let base = makeTestAppContainer()
        let flags = MockFeatureFlagProvider()
        flags.isTriageBotEnabled = true
        let hub = NavigationCoordinatorHub(tabRouterHub: nil)
        let coordinator = NavigationCoordinator()
        hub.register(coordinator, for: nil)
        let container = AppContainer(
            bookRegistry: base.bookRegistry,
            networkExecutor: base.networkExecutor,
            networkQueue: base.networkQueue,
            reachability: base.reachability,
            accountsManager: base.accountsManager,
            settings: base.settings,
            featureFlags: flags,
            downloadCenter: base.downloadCenter,
            downloadAnnouncementService: base.downloadAnnouncementService,
            debugSettings: base.debugSettings,
            imageCache: base.imageCache,
            imageLoader: base.imageLoader,
            userAccountPublisher: base.userAccountPublisher,
            opdsFeedService: base.opdsFeedService,
            readerService: base.readerService,
            navigationCoordinatorHub: hub,
            tabRouterHub: base.tabRouterHub,
            drmAuthorizerProvider: base.drmAuthorizerProvider,
            authCoordinator: base.authCoordinator
        )
        return (container, coordinator)
    }

    private func makeAudiobookPresenter() -> (AudiobookSessionPresenter, SpyShimSession) {
        let session = SpyShimSession()
        let presenter = AudiobookSessionPresenter(sessionManager: session)
        presenter.adoptBook(TPPBookMocker.snapshotAudiobook())
        return (presenter, session)
    }

    /// Skip intervals pinned for every player test, distinct so a swapped
    /// forward/back argument cannot pass.
    private static let forwardSkip = 45
    private static let backSkip = 10

    /// Mounts the player with its `@AppStorage` reading an isolated suite
    /// holding `forwardSkip` / `backSkip`, never `UserDefaults.standard`.
    private func mountPlayer(_ presenter: AudiobookSessionPresenter, _ session: SpyShimSession) -> AccessibilityAuditHost {
        let suite = "a11y-audit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(Self.forwardSkip, forKey: AudiobookSkipIntervalSettings.forwardKey)
        defaults.set(Self.backSkip, forKey: AudiobookSkipIntervalSettings.backKey)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = AudiobookMorphingPlayerView(
            presenter: presenter, progress: presenter.progress, audiobookSession: session)
            .defaultAppStorage(defaults)
        let host = mount(UIHostingController(rootView: player))
        host.settle(0.8)
        return host
    }

    private func seekBar(in host: AccessibilityAuditHost) throws -> AXAuditElement {
        try XCTUnwrap(AccessibilityTraversalAudit.traverse(host.window)
            .first { $0.label == Strings.Generic.playbackPosition }, "the seek bar must be reachable")
    }

    private func seekBarValue(in host: AccessibilityAuditHost) throws -> String? {
        try seekBar(in: host).object.accessibilityValue
    }
}

private extension AccessibilityAuditHost {
    func dismissPresented() {
        window.rootViewController?.presentedViewController?.dismiss(animated: false)
        settle(0.2)
    }
}

private extension UIView {
    /// The first view of the given type in a depth-first walk of this view's subviews.
    func firstSubview<T: UIView>(of type: T.Type) -> T? {
        for subview in subviews {
            if let match = subview as? T ?? subview.firstSubview(of: type) { return match }
        }
        return nil
    }
}

/// Remembers that a control started a manual navigation after the reader has
/// cleared `manualNavigationPending`.
private final class ChapterTapRecordingReader: TPPEPUBViewController {
    var didStartManualNavigation = false

    override var manualNavigationPending: Bool {
        didSet {
            if manualNavigationPending { didStartManualNavigation = true }
        }
    }
}
