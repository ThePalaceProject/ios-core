//
//  AppExitDiagnostics.swift
//  Palace
//
//  Writes MetricKit's exit counts and crash and CPU diagnostics to the device
//  log, so an exported log says why iOS ended the app when no crash report
//  exists. Counts arrive at most once a day; they name the class of exit,
//  not the minute. No call stacks are written.
//

import Foundation
import MetricKit
import PalaceLogging

/// The background exit counts in one MetricKit payload.
struct AppBackgroundExitCounts: Equatable {
    var normal = 0
    var memoryResourceLimit = 0
    var cpuResourceLimit = 0
    var memoryPressure = 0
    var watchdog = 0
    var suspendedWithLockedFile = 0
    var backgroundTaskAssertionTimeout = 0
    var abnormal = 0
}

/// One metric payload's exit counts. MetricKit payload types cannot be built
/// in a test, so the recorder reads them through this protocol.
protocol AppExitCountsProviding {
    var timeRangeStart: Date { get }
    var timeRangeEnd: Date { get }
    /// nil when the payload has no exit metrics.
    var backgroundExitCounts: AppBackgroundExitCounts? { get }
}

struct AppCPUExceptionSummary: Equatable {
    var totalCPUTimeSeconds: Double
    var totalSampledTimeSeconds: Double
}

struct AppCrashSummary: Equatable {
    var exceptionType: Int?
    var signal: Int?
    var terminationReason: String?
}

/// One diagnostic payload's CPU exceptions and crashes, without call stacks.
protocol AppDiagnosticsProviding {
    var cpuExceptions: [AppCPUExceptionSummary] { get }
    var crashes: [AppCrashSummary] { get }
}

final class AppExitDiagnostics: @unchecked Sendable {

    private let write: @Sendable (String) -> Void
    private let addSubscriber: @Sendable (any MXMetricManagerSubscriber) -> Void
    private let lock = NSLock()
    private var subscriber: MetricKitSubscriber?

    init(write: @escaping @Sendable (String) -> Void = { Log.error("AppExitDiagnostics", $0) },
         addSubscriber: @escaping @Sendable (any MXMetricManagerSubscriber) -> Void = { MXMetricManager.shared.add($0) }) {
        self.write = write
        self.addSubscriber = addSubscriber
    }

    /// Adds one MetricKit subscriber, however often it is called, that forwards
    /// payloads to this recorder. MetricKit delivers them on a background queue.
    func startReceivingMetricKitPayloads() {
        let added: MetricKitSubscriber? = lock.withLock {
            guard subscriber == nil else { return nil }
            let new = MetricKitSubscriber(diagnostics: self)
            subscriber = new
            return new
        }
        if let added {
            addSubscriber(added)
        }
    }

    func record(exitMetrics payloads: [any AppExitCountsProviding]) {
        for payload in payloads {
            guard let counts = payload.backgroundExitCounts else { continue }
            let fields: [(String, Int)] = [
                ("normal", counts.normal),
                ("memory resource limit", counts.memoryResourceLimit),
                ("CPU resource limit", counts.cpuResourceLimit),
                ("memory pressure", counts.memoryPressure),
                ("watchdog", counts.watchdog),
                ("suspended with locked file", counts.suspendedWithLockedFile),
                ("background task assertion timeout", counts.backgroundTaskAssertionTimeout),
                ("abnormal", counts.abnormal)
            ]
            let nonZero = fields.filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }
            guard !nonZero.isEmpty else { continue }
            let formatter = ISO8601DateFormatter()
            write("App background exits \(formatter.string(from: payload.timeRangeStart)) to "
                  + "\(formatter.string(from: payload.timeRangeEnd)): \(nonZero.joined(separator: ", "))")
        }
    }

    func record(diagnostics payloads: [any AppDiagnosticsProviding]) {
        for payload in payloads {
            for cpu in payload.cpuExceptions {
                write("App diagnostic: CPU exception, CPU time \(Self.seconds(cpu.totalCPUTimeSeconds)), "
                      + "sampled time \(Self.seconds(cpu.totalSampledTimeSeconds))")
            }
            for crash in payload.crashes {
                let reason = crash.terminationReason?
                    .components(separatedBy: .newlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                write("App diagnostic: crash, exception type \(Self.text(crash.exceptionType)), "
                      + "signal \(Self.text(crash.signal)), termination reason \(reason ?? "unknown")")
            }
        }
    }

    private static func seconds(_ value: Double) -> String {
        String(format: "%.1f s", value)
    }

    private static func text(_ value: Int?) -> String {
        value.map(String.init) ?? "unknown"
    }
}

/// Private, so the generated Objective-C header does not name a MetricKit
/// protocol: the app's Objective-C files import that header without MetricKit.
private final class MetricKitSubscriber: NSObject, MXMetricManagerSubscriber {
    private let diagnostics: AppExitDiagnostics

    init(diagnostics: AppExitDiagnostics) {
        self.diagnostics = diagnostics
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        diagnostics.record(exitMetrics: payloads)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        diagnostics.record(diagnostics: payloads)
    }
}

extension MXMetricPayload: AppExitCountsProviding {
    var timeRangeStart: Date { timeStampBegin }
    var timeRangeEnd: Date { timeStampEnd }

    var backgroundExitCounts: AppBackgroundExitCounts? {
        guard let exits = applicationExitMetrics?.backgroundExitData else { return nil }
        return AppBackgroundExitCounts(
            normal: exits.cumulativeNormalAppExitCount,
            memoryResourceLimit: exits.cumulativeMemoryResourceLimitExitCount,
            cpuResourceLimit: exits.cumulativeCPUResourceLimitExitCount,
            memoryPressure: exits.cumulativeMemoryPressureExitCount,
            watchdog: exits.cumulativeAppWatchdogExitCount,
            suspendedWithLockedFile: exits.cumulativeSuspendedWithLockedFileExitCount,
            backgroundTaskAssertionTimeout: exits.cumulativeBackgroundTaskAssertionTimeoutExitCount,
            abnormal: exits.cumulativeAbnormalExitCount)
    }
}

extension MXDiagnosticPayload: AppDiagnosticsProviding {
    var cpuExceptions: [AppCPUExceptionSummary] {
        (cpuExceptionDiagnostics ?? []).map {
            AppCPUExceptionSummary(
                totalCPUTimeSeconds: $0.totalCPUTime.converted(to: .seconds).value,
                totalSampledTimeSeconds: $0.totalSampledTime.converted(to: .seconds).value)
        }
    }

    var crashes: [AppCrashSummary] {
        (crashDiagnostics ?? []).map {
            AppCrashSummary(exceptionType: $0.exceptionType?.intValue,
                            signal: $0.signal?.intValue,
                            terminationReason: $0.terminationReason)
        }
    }
}
