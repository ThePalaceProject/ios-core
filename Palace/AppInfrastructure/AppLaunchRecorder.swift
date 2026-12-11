//
//  AppLaunchRecorder.swift
//  Palace
//
//  Writes one line to the device log at each launch: whether the app started
//  in the foreground or the background, when it last launched, and whether
//  the previous process got `applicationWillTerminate`.
//

import Foundation
import PalaceLogging

/// The `UserDefaults` calls the launch recorder makes, so tests use a dictionary.
protocol AppLaunchStateStore: AnyObject {
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
    func removeObject(forKey defaultName: String)
}

extension UserDefaults: AppLaunchStateStore {}

enum AppLaunchState: String {
    case foreground
    case background
}

/// iOS calls `applicationWillTerminate` only when it ends a running app (for
/// example one playing audio in the background). A suspended app that iOS
/// reclaims, or a process that crashes or is killed, never gets the call, so
/// "without willTerminate" names a class of exits, not a crash.
final class AppLaunchRecorder: @unchecked Sendable {

    /// `ErrorLogExporter` prints this key as "Last Launch".
    static let lastLaunchDateKey = "LastAppLaunchDate"
    static let cleanExitKey = "PalacePreviousSessionCalledWillTerminate"

    private let store: AppLaunchStateStore
    private let now: () -> Date
    private let write: (String) -> Void
    private let lock = NSLock()
    private var hasRecordedLaunch = false

    init(store: AppLaunchStateStore,
         now: @escaping () -> Date = Date.init,
         write: @escaping (String) -> Void = { Log.error("AppLaunch", $0) }) {
        self.store = store
        self.now = now
        self.write = write
    }

    /// Writes the launch line once per process, then stores this launch's date
    /// and clears the clean-exit flag for the next launch to read.
    func recordLaunch(state: AppLaunchState) {
        let isFirstCall = lock.withLock {
            defer { hasRecordedLaunch = true }
            return !hasRecordedLaunch
        }
        guard isFirstCall else { return }

        let previousLaunch = store.object(forKey: Self.lastLaunchDateKey) as? Date
        let previousCalledWillTerminate = store.object(forKey: Self.cleanExitKey) as? Bool == true
        store.removeObject(forKey: Self.cleanExitKey)
        store.set(now(), forKey: Self.lastLaunchDateKey)

        let previousSession: String
        if previousCalledWillTerminate {
            previousSession = "terminated normally"
        } else if previousLaunch != nil {
            previousSession = "without willTerminate"
        } else {
            previousSession = "none"
        }
        let previousLaunchText = previousLaunch.map { ISO8601DateFormatter().string(from: $0) } ?? "none"
        write("App launch: launched in \(state.rawValue), previous launch \(previousLaunchText), previous session ended \(previousSession)")
    }

    func recordWillTerminate() {
        store.set(true, forKey: Self.cleanExitKey)
    }
}
