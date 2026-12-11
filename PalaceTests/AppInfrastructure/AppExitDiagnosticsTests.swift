//
//  AppExitDiagnosticsTests.swift
//  PalaceTests
//
//  The device-log lines built from MetricKit exit counts and diagnostics,
//  which say why iOS ended the app when no crash report exists.
//

import MetricKit
import XCTest
@testable import Palace

final class AppExitDiagnosticsTests: XCTestCase {

    private struct ExitPayload: AppExitCountsProviding {
        var timeRangeStart = Date(timeIntervalSince1970: 1_796_947_200) // 2026-12-11T00:00:00Z
        var timeRangeEnd = Date(timeIntervalSince1970: 1_797_033_600)   // 2026-12-12T00:00:00Z
        var backgroundExitCounts: AppBackgroundExitCounts?
    }

    private struct DiagnosticPayload: AppDiagnosticsProviding {
        var cpuExceptions: [AppCPUExceptionSummary] = []
        var crashes: [AppCrashSummary] = []
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.withLock { stored.append(line) } }
        var all: [String] { lock.withLock { stored } }
    }

    private var lines: Lines!
    private var diagnostics: AppExitDiagnostics!

    override func setUp() {
        super.setUp()
        lines = Lines()
        let lines = self.lines!
        diagnostics = AppExitDiagnostics(write: { lines.append($0) })
    }

    // MARK: - Exit counts

    func testRecordExitMetrics_AllZero_WritesNothing() {
        diagnostics.record(exitMetrics: [ExitPayload(backgroundExitCounts: AppBackgroundExitCounts())])

        XCTAssertEqual(lines.all, [])
    }

    func testRecordExitMetrics_PayloadWithoutExitMetrics_WritesNothing() {
        diagnostics.record(exitMetrics: [ExitPayload(backgroundExitCounts: nil)])

        XCTAssertEqual(lines.all, [])
    }

    func testRecordExitMetrics_CPULimit_WritesTheCountAndTimeRange() {
        var counts = AppBackgroundExitCounts()
        counts.cpuResourceLimit = 3

        diagnostics.record(exitMetrics: [ExitPayload(backgroundExitCounts: counts)])

        XCTAssertEqual(lines.all, ["App background exits 2026-12-11T00:00:00Z to 2026-12-12T00:00:00Z: CPU resource limit 3"])
    }

    func testRecordExitMetrics_SeveralCounts_ListsOnlyNonZeroInFixedOrder() {
        var counts = AppBackgroundExitCounts()
        counts.abnormal = 2
        counts.normal = 5
        counts.watchdog = 1

        diagnostics.record(exitMetrics: [ExitPayload(backgroundExitCounts: counts)])

        XCTAssertEqual(lines.all, ["App background exits 2026-12-11T00:00:00Z to 2026-12-12T00:00:00Z: normal 5, watchdog 1, abnormal 2"])
    }

    /// Every MetricKit background exit field maps to its own label.
    func testRecordExitMetrics_EachField_MapsToItsLabel() {
        let table: [(WritableKeyPath<AppBackgroundExitCounts, Int>, String)] = [
            (\.normal, "normal"),
            (\.memoryResourceLimit, "memory resource limit"),
            (\.cpuResourceLimit, "CPU resource limit"),
            (\.memoryPressure, "memory pressure"),
            (\.watchdog, "watchdog"),
            (\.suspendedWithLockedFile, "suspended with locked file"),
            (\.backgroundTaskAssertionTimeout, "background task assertion timeout"),
            (\.abnormal, "abnormal")
        ]
        for (field, label) in table {
            let lines = Lines()
            var counts = AppBackgroundExitCounts()
            counts[keyPath: field] = 7

            AppExitDiagnostics(write: { lines.append($0) })
                .record(exitMetrics: [ExitPayload(backgroundExitCounts: counts)])

            XCTAssertEqual(lines.all, ["App background exits 2026-12-11T00:00:00Z to 2026-12-12T00:00:00Z: \(label) 7"], label)
        }
    }

    func testRecordExitMetrics_TwoPayloads_WritesOneLineEach() {
        var first = AppBackgroundExitCounts()
        first.memoryPressure = 1
        var second = AppBackgroundExitCounts()
        second.backgroundTaskAssertionTimeout = 4

        diagnostics.record(exitMetrics: [ExitPayload(backgroundExitCounts: first),
                                         ExitPayload(backgroundExitCounts: AppBackgroundExitCounts()),
                                         ExitPayload(backgroundExitCounts: second)])

        XCTAssertEqual(lines.all, [
            "App background exits 2026-12-11T00:00:00Z to 2026-12-12T00:00:00Z: memory pressure 1",
            "App background exits 2026-12-11T00:00:00Z to 2026-12-12T00:00:00Z: background task assertion timeout 4"
        ])
    }

    // MARK: - Registration

    /// A second registration would deliver every payload twice.
    func testStartReceiving_CalledTwice_AddsOneSubscriber() {
        let added = Lines()
        let diagnostics = AppExitDiagnostics(write: { _ in }, addSubscriber: { added.append(String(describing: type(of: $0))) })

        diagnostics.startReceivingMetricKitPayloads()
        diagnostics.startReceivingMetricKitPayloads()

        XCTAssertEqual(added.all.count, 1)
    }

    // MARK: - Diagnostics

    func testRecordDiagnostics_CPUException_WritesCPUAndSampledTimes() {
        let payload = DiagnosticPayload(cpuExceptions: [AppCPUExceptionSummary(totalCPUTimeSeconds: 92.44,
                                                                               totalSampledTimeSeconds: 180)])

        diagnostics.record(diagnostics: [payload])

        XCTAssertEqual(lines.all, ["App diagnostic: CPU exception, CPU time 92.4 s, sampled time 180.0 s"])
    }

    func testRecordDiagnostics_Crash_WritesTypeSignalAndReason() {
        let payload = DiagnosticPayload(crashes: [AppCrashSummary(exceptionType: 1, signal: 11,
                                                                  terminationReason: "Namespace SIGNAL, Code 11")])

        diagnostics.record(diagnostics: [payload])

        XCTAssertEqual(lines.all, ["App diagnostic: crash, exception type 1, signal 11, termination reason Namespace SIGNAL, Code 11"])
    }

    func testRecordDiagnostics_CrashWithoutValues_SaysUnknown() {
        let payload = DiagnosticPayload(crashes: [AppCrashSummary(exceptionType: nil, signal: nil, terminationReason: nil)])

        diagnostics.record(diagnostics: [payload])

        XCTAssertEqual(lines.all, ["App diagnostic: crash, exception type unknown, signal unknown, termination reason unknown"])
    }

    /// A multi-line termination reason stays on one log line.
    func testRecordDiagnostics_ReasonWithNewlines_IsOneLine() {
        let payload = DiagnosticPayload(crashes: [AppCrashSummary(exceptionType: 10, signal: 9,
                                                                  terminationReason: "watchdog\ntransgression\r\nexhausted")])

        diagnostics.record(diagnostics: [payload])

        XCTAssertEqual(lines.all, ["App diagnostic: crash, exception type 10, signal 9, termination reason watchdog transgression exhausted"])
    }

    func testRecordDiagnostics_SeveralEntries_WritesOneLineEach() {
        let payload = DiagnosticPayload(
            cpuExceptions: [AppCPUExceptionSummary(totalCPUTimeSeconds: 1, totalSampledTimeSeconds: 2)],
            crashes: [AppCrashSummary(exceptionType: 1, signal: 11, terminationReason: nil),
                      AppCrashSummary(exceptionType: 6, signal: 6, terminationReason: nil)])

        diagnostics.record(diagnostics: [payload, DiagnosticPayload()])

        XCTAssertEqual(lines.all, [
            "App diagnostic: CPU exception, CPU time 1.0 s, sampled time 2.0 s",
            "App diagnostic: crash, exception type 1, signal 11, termination reason unknown",
            "App diagnostic: crash, exception type 6, signal 6, termination reason unknown"
        ])
    }
}
