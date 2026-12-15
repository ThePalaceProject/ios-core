import ObjectiveC
import XCTest
@testable import PalaceLogging

/// Format coverage for `Log.formattedTimestamp(_:)` — the internal helper that
/// replaced the public `Log.dateFormatter` (removed in the Swift 6 conversion
/// because a shared mutable `DateFormatter` is non-`Sendable` global state).
/// Lives here, in PalaceLogging's own test target, because the helper is
/// `internal` (reachable via `@testable`); the prior app-target test referenced
/// the now-removed public API.
final class LogFormatTests: XCTestCase {

    func testFormattedTimestamp_producesExpectedFormat() {
        let formatted = Log.formattedTimestamp(Date())

        XCTAssertFalse(formatted.isEmpty, "timestamp should be non-empty")
        XCTAssertEqual(formatted.count, 19,
                       "'yyyy-MM-dd HH:mm:ss' is 19 characters")
        XCTAssertTrue(formatted.contains("-"), "must contain '-' date separators")
        XCTAssertTrue(formatted.contains(":"), "must contain ':' time separators")
    }

    func testFormattedTimestamp_isStableForAFixedDate() {
        // Fixed epoch in UTC-agnostic terms: assert the structural shape (digits +
        // separators in the right positions), not an absolute value (timezone).
        let s = Log.formattedTimestamp(Date(timeIntervalSince1970: 0))
        XCTAssertEqual(s.count, 19)
        // yyyy-MM-dd HH:mm:ss → positions of separators are fixed.
        let chars = Array(s)
        XCTAssertEqual(chars[4], "-")
        XCTAssertEqual(chars[7], "-")
        XCTAssertEqual(chars[10], " ")
        XCTAssertEqual(chars[13], ":")
        XCTAssertEqual(chars[16], ":")
    }

    // MARK: - Bursts from several threads

    /// A burst of failing covers logs about 25 lines a second from several
    /// threads; each line must not build its own formatter.
    func testFormattedTimestamp_BurstFromSeveralThreads_MakesNoFormatterPerLine() throws {
        _ = Log.formattedTimestamp(Date())

        let made = try countingInits(of: DateFormatter.self) {
            DispatchQueue.concurrentPerform(iterations: 200) { i in
                _ = Log.formattedTimestamp(Date(timeIntervalSince1970: TimeInterval(i)))
            }
        }

        XCTAssertLessThan(made, 10, "made \(made) formatters for 200 lines")
    }

    /// The shared formatter gives every thread the same text a serial call gives.
    func testFormattedTimestamp_BurstFromSeveralThreads_MatchesSerialResults() {
        let dates = (0..<64).map { Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval($0) * 3_601) }
        let expected = dates.map { Log.formattedTimestamp($0) }
        let results = ResultBox(count: dates.count * 8)

        DispatchQueue.concurrentPerform(iterations: dates.count * 8) { i in
            results.set(i, Log.formattedTimestamp(dates[i % dates.count]))
        }

        for i in 0..<(dates.count * 8) {
            XCTAssertEqual(results.get(i), expected[i % dates.count], "line \(i)")
        }
    }

    func testPersistentLoggerLines_BurstFromSeveralTasks_MakesNoFormatterPerLine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("log-format-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let logger = PersistentLogger(logsRootURL: root)
        await logger.log(level: .error, tag: "Warm", message: "first")

        let made = try await countingInitsAsync(of: ISO8601DateFormatter.self) {
            await withTaskGroup(of: Void.self) { group in
                for i in 0..<100 {
                    group.addTask { await logger.log(level: .error, tag: "Burst", message: "line \(i)") }
                }
            }
        }

        XCTAssertLessThan(made, 10, "made \(made) formatters for 100 lines")
        let logs = await logger.retrieveAllLogs()
        XCTAssertTrue(logs.contains("line 99"))
        XCTAssertNotNil(logs.range(of: #"\[\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\] \[ERROR\] Burst: line 0"#,
                                   options: .regularExpression),
                        "each line keeps its ISO 8601 UTC time stamp")
    }
}

/// Thread-safe slots for results written from `concurrentPerform`.
private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String?]
    init(count: Int) { values = Array(repeating: nil, count: count) }
    func set(_ i: Int, _ value: String) { lock.withLock { values[i] = value } }
    func get(_ i: Int) -> String? { lock.withLock { values[i] } }
}

private final class InitCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func increment() { lock.withLock { _count += 1 } }
}

/// Replaces `-init` on `cls` for the duration of `body` with a version that
/// counts calls, so a test can see how many instances the code under test makes.
/// Fails when `cls` does not declare `-init` itself: replacing an inherited
/// method would change `init` for every class that inherits it.
private func installInitCounter(on cls: AnyClass) throws -> (InitCounter, () -> Void) {
    var methodCount: UInt32 = 0
    let methods = try XCTUnwrap(class_copyMethodList(cls, &methodCount))
    defer { free(methods) }
    let selector = #selector(NSObject.init)
    let method = try XCTUnwrap((0..<Int(methodCount)).map { methods[$0] }.first { method_getName($0) == selector },
                               "\(cls) does not declare -init")
    typealias InitIMP = @convention(c) (AnyObject, Selector) -> AnyObject
    let original = method_getImplementation(method)
    let callOriginal = unsafeBitCast(original, to: InitIMP.self)
    let counter = InitCounter()
    let counting: @convention(block) (AnyObject) -> AnyObject = { object in
        counter.increment()
        return callOriginal(object, selector)
    }
    method_setImplementation(method, imp_implementationWithBlock(counting))
    return (counter, { method_setImplementation(method, original) })
}

private func countingInits(of cls: AnyClass, during body: () -> Void) throws -> Int {
    let (counter, restore) = try installInitCounter(on: cls)
    defer { restore() }
    body()
    return counter.count
}

private func countingInitsAsync(of cls: AnyClass, during body: () async -> Void) async throws -> Int {
    let (counter, restore) = try installInitCounter(on: cls)
    defer { restore() }
    await body()
    return counter.count
}
