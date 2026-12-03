//
//  UnboundedWaitCompletionTests.swift
//  PalaceTests
//
//  Waits that used to park forever when the thing they waited for never came:
//  a joined sign-in request, an LCP content load that ended without a result,
//  an alert that was never shown, an Adobe read that never finishes, a mail
//  composer that was never presented, and a registry feed with endless pages.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceCatalog
import PalacePreferences
import TriageBotCore
import TriageBotIOS
@testable import Palace

// MARK: - Sign-in request gate

@MainActor
final class SignInModalRequestGateTests: XCTestCase {

    /// Requests that arrive while a modal is up complete when it closes, after the first one, in arrival order.
    func testClose_runsTheFirstCompletionThenJoinedOnesInOrder() {
        let gate = SignInModalRequestGate()
        var order: [String] = []

        XCTAssertTrue(gate.admit(nil))
        XCTAssertFalse(gate.admit { order.append("second") })
        XCTAssertFalse(gate.admit { order.append("third") })
        gate.close { order.append("first") }

        XCTAssertEqual(order, ["first", "second", "third"])
    }

    /// The gate is open again before completions run, so a completion can ask for a new modal.
    func testClose_opensTheGateBeforeCompletionsRun() {
        let gate = SignInModalRequestGate()
        var readmitted: Bool?

        _ = gate.admit(nil)
        gate.close { readmitted = gate.admit(nil) }

        XCTAssertEqual(readmitted, true)
    }

    /// Joined completions run once; a later close does not run them again.
    func testClose_doesNotRunJoinedCompletionsTwice() {
        let gate = SignInModalRequestGate()
        var joinedRuns = 0

        _ = gate.admit(nil)
        _ = gate.admit { joinedRuns += 1 }
        gate.close(running: nil)
        _ = gate.admit(nil)
        gate.close(running: nil)

        XCTAssertEqual(joinedRuns, 1)
    }
}

// MARK: - LCP content-dictionary completion

final class LCPContentDictionaryCompletionTests: XCTestCase {

    /// A load that ends without a result still answers its caller, with a cancellation error.
    func testRelease_withoutFire_deliversCancellationOnce() {
        let recorder = DeliveryRecorder()
        var completion: LCPContentDictionaryCompletion? = LCPContentDictionaryCompletion { json, error in recorder.record(json, error) }
        withExtendedLifetime(completion) {}

        completion = nil

        XCTAssertEqual(recorder.deliveries.count, 1)
        XCTAssertNil(recorder.deliveries.first?.json)
        XCTAssertEqual(recorder.deliveries.first?.errorCode, NSUserCancelledError)
    }

    /// A delivered result is the only delivery; releasing afterwards adds nothing.
    func testFire_thenRelease_deliversOnlyTheResult() {
        let recorder = DeliveryRecorder()
        var completion: LCPContentDictionaryCompletion? = LCPContentDictionaryCompletion { json, error in recorder.record(json, error) }

        completion?.fire(["k": "v"], nil)
        completion?.fire(nil, nil)
        completion = nil

        XCTAssertEqual(recorder.deliveries.count, 1)
        XCTAssertEqual(recorder.deliveries.first?.json, "v")
    }
}

/// Records deliveries from any thread.
private final class DeliveryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(json: String?, errorCode: Int?)] = []
    var deliveries: [(json: String?, errorCode: Int?)] { lock.withLock { recorded } }
    func record(_ json: NSDictionary?, _ error: NSError?) {
        lock.withLock { recorded.append((json?["k"] as? String, error?.code)) }
    }
}

// MARK: - Triage bot mail composer

@MainActor
final class EmailTicketGatewayPresenterTests: XCTestCase {

    /// A presenter that is already showing something cannot show the composer, so the ticket goes to the fallback.
    func testSubmit_whenPresenterIsBusy_usesTheFallback() async {
        let fallback = ReceiptGateway()
        let gateway = EmailTicketGateway(supportEmail: "support@example.org",
                                         fallback: fallback,
                                         presenter: { BusyViewController() },
                                         canSendMail: { true })
        let draft = TicketDraft(userDescription: "it spins", category: .audiobook, matchedEntryId: nil,
                                context: ContextSnapshot(appVersion: "1", appBuild: "1", osVersion: "26", deviceModel: "sim"),
                                helpspotTags: [], priority: .normal)
        let submit = Task { @MainActor () -> String in
            (try? await gateway.submit(draft))?.ticketId ?? "error"
        }

        let ticket = await valueWithinNet(submit)

        XCTAssertEqual(ticket, "fallback", "nil means the submit was still waiting on a composer that was never shown")
    }

    /// Without a mail account and without a fallback, the submit reports that mail is unavailable.
    func testSubmit_whenMailUnavailableWithoutFallback_throwsMailUnavailable() async {
        let gateway = EmailTicketGateway(supportEmail: "support@example.org",
                                         fallback: nil,
                                         presenter: { BusyViewController() },
                                         canSendMail: { false })
        let draft = TicketDraft(userDescription: "it spins", category: .audiobook, matchedEntryId: nil,
                                context: ContextSnapshot(appVersion: "1", appBuild: "1", osVersion: "26", deviceModel: "sim"),
                                helpspotTags: [], priority: .normal)
        let submit = Task { @MainActor () -> String in
            do { _ = try await gateway.submit(draft); return "sent" } catch { return "\(error)" }
        }

        let outcome = await valueWithinNet(submit)

        XCTAssertEqual(outcome, "\(EmailGatewayError.mailUnavailable)")
    }
}

private final class BusyViewController: UIViewController {
    private let shown = UIViewController()
    override var presentedViewController: UIViewController? { shown }
}

private struct ReceiptGateway: TicketGateway {
    func submit(_ draft: TicketDraft) async throws -> TicketReceipt { TicketReceipt(ticketId: "fallback") }
}

// MARK: - Registry crawl page budget

final class CrawlerPageBudgetTests: XCTestCase {

    /// A feed with an endless run of new pages stops at the page budget and fails, keeping the cached registry.
    func testCrawlRemainingPages_whenPagesNeverEnd_stopsAtTheBudget() async throws {
        let stateDir = FileManager.default.temporaryDirectory.appendingPathComponent("crawl_budget_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let fetcher = EndlessPagesFetcher()
        let crawler = LibraryRegistryCrawler(fetcher: fetcher, hash: "h", stateDirectory: stateDir,
                                             currentAppVersion: nil, maxPages: 5)
        let firstPage = try OPDS2CatalogsFeed.fromData(EndlessPagesFetcher.page(offset: 0))

        let crawl = Task { () -> String in
            let result = await crawler.crawlRemainingPages(firstPage: firstPage,
                                                           baseURL: URL(string: "https://registry.example.com/libraries")!,
                                                           existingPublications: [], feedMetadata: nil)
            if case .failure = result { return "failure" }
            return "\(result)"
        }

        let outcome = await valueWithinNet(crawl)

        XCTAssertEqual(outcome, "failure", "nil means the crawl was still fetching new pages")
        XCTAssertEqual(fetcher.fetchCount, 5)
    }

    /// The full crawl stops at a next link back to a page it already read.
    func testCrawl_whenNextLinkLoopsBack_fails() async throws {
        let stateDir = FileManager.default.temporaryDirectory.appendingPathComponent("crawl_loop_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let fetcher = LoopingFetcher()
        let crawler = LibraryRegistryCrawler(fetcher: fetcher, hash: "h", stateDirectory: stateDir, currentAppVersion: nil)

        let crawl = Task { () -> String in
            let result = await crawler.crawl(baseURL: URL(string: "https://registry.example.com/libraries")!,
                                             existingPublications: [], feedMetadata: nil)
            if case .failure = result { return "failure" }
            return "\(result)"
        }

        let outcome = await valueWithinNet(crawl)

        XCTAssertEqual(outcome, "failure", "nil means the crawl was still following the looping link")
        XCTAssertLessThanOrEqual(fetcher.fetchCount, 3)
    }
}

/// Every page links to a new next page.
private final class EndlessPagesFetcher: CrawlerNetworkFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var fetchCount: Int { lock.withLock { count } }

    static func page(offset: Int) throws -> Data {
        let pub = OPDS2Publication(links: [], metadata: .init(id: "lib-\(offset)", title: "Library \(offset)"), images: nil)
        let raw = try XCTUnwrap(LibraryCatalogMerger.serializeAsCatalogsFeed(
            publications: [pub], metadata: .init(adobe_vendor_id: "v", title: "Libraries", numberOfItems: nil)))
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        root["links"] = [["rel": "next", "href": "https://registry.example.com/libraries/crawlable?offset=\(offset + 1)",
                          "type": "application/opds+json"]]
        return try JSONSerialization.data(withJSONObject: root)
    }

    func fetchData(from url: URL) async throws -> (Data, HTTPURLResponse?) {
        let n = lock.withLock { () -> Int in count += 1; return count }
        return (try Self.page(offset: n), nil)
    }
}

/// Every request returns a page whose next link is the crawlable start URL.
private final class LoopingFetcher: CrawlerNetworkFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var fetchCount: Int { lock.withLock { count } }

    func fetchData(from url: URL) async throws -> (Data, HTTPURLResponse?) {
        lock.withLock { count += 1 }
        let pub = OPDS2Publication(links: [], metadata: .init(id: "lib", title: "Library"), images: nil)
        let raw = try XCTUnwrap(LibraryCatalogMerger.serializeAsCatalogsFeed(
            publications: [pub], metadata: .init(adobe_vendor_id: "v", title: "Libraries", numberOfItems: nil)))
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let loop = LibraryRegistryCrawler.crawlableURL(from: URL(string: "https://registry.example.com/libraries")!)
        root["links"] = [["rel": "next", "href": loop.absoluteString, "type": "application/opds+json"]]
        return (try JSONSerialization.data(withJSONObject: root), nil)
    }
}

#if FEATURE_DRM_CONNECTOR
// MARK: - Adobe run-loop wait

final class AdobeRunLoopWaitTests: XCTestCase {

    /// A read that never finishes ends at the deadline, computed once from the clock.
    func testPump_whenNeverDone_returnsFalseAtTheDeadline() {
        var clock = Date(timeIntervalSince1970: 0)
        let finished = AdobeRunLoopWait.pump(until: { false }, timeout: 10,
                                             now: { defer { clock.addTimeInterval(4) }; return clock },
                                             slice: 0.001)
        XCTAssertFalse(finished)
    }

    /// A read that finishes returns true without waiting for the deadline.
    func testPump_whenDone_returnsTrue() {
        XCTAssertTrue(AdobeRunLoopWait.pump(until: { true }, timeout: 10))
    }

    /// A read that finishes before the deadline returns true.
    func testPump_whenDoneBeforeTheDeadline_returnsTrue() {
        var checks = 0
        var clock = Date(timeIntervalSince1970: 0)
        let finished = AdobeRunLoopWait.pump(until: { checks += 1; return checks >= 3 }, timeout: 10,
                                             now: { defer { clock.addTimeInterval(1) }; return clock },
                                             slice: 0.001)
        XCTAssertTrue(finished)
    }

    /// Reaching the deadline exactly ends the wait; it does not run one more slice.
    func testPump_atExactlyTheDeadline_returnsFalse() {
        var checks = 0
        var times = [Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 10)]
        let finished = AdobeRunLoopWait.pump(until: { checks += 1; return checks >= 2 }, timeout: 10,
                                             now: { times.count > 1 ? times.removeFirst() : times[0] },
                                             slice: 0.001)
        XCTAssertFalse(finished)
    }
}
#endif

#if LCP
// MARK: - LCP passphrase alert

@MainActor
final class LCPPassphraseAlertTests: XCTestCase {

    /// When the alert cannot be shown, the passphrase request returns nil instead of waiting for a tap that cannot come.
    func testAskForPassphrase_whenAlertIsNotShown_returnsNil() async {
        let service = LCPPassphraseAuthenticationService(
            bookRegistry: TPPBookRegistryMock(),
            accountsManager: makeTestAppContainer().accountsManager,
            networkExecutor: TPPNetworkExecutor(cachingStrategy: .ephemeral, sessionConfiguration: .ephemeral),
            settings: TPPSettings(defaults: Self.testUserDefaults()),
            presentAlert: { _, completion in completion() })
        let ask = Task { @MainActor () -> String in (await service.askForPassphrase(hint: "hint")) ?? "nil" }

        let answer = await valueWithinNet(ask)

        XCTAssertEqual(answer, "nil", "Swift nil means the request was still waiting on the alert")
    }
}
#endif

/// Returns the task's value, or nil if it is still running after the safety net.
/// It returns at the net even when the task cannot be cancelled (a parked
/// continuation), so a regression fails by name instead of hanging the run.
private func valueWithinNet<T: Sendable>(_ task: Task<T, Never>, seconds: UInt64 = 10) async -> T? {
    let once = ResumeOnce<T?>()
    let result = await withCheckedContinuation { continuation in
        once.arm(continuation)
        Task { once.resume(with: await task.value) }
        Task {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            once.resume(with: nil)
        }
    }
    if result == nil { task.cancel() }
    return result
}

/// Resumes a continuation exactly once, from whichever caller comes first.
/// `arm` runs inside `withCheckedContinuation` before either racer starts.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    func arm(_ continuation: CheckedContinuation<T, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume(with value: T) {
        let pending = lock.withLock { () -> CheckedContinuation<T, Never>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}
