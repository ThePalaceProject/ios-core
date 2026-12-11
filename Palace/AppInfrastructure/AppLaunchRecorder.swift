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
import UIKit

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

    init(_ applicationState: UIApplication.State) {
        self = applicationState == .background ? .background : .foreground
    }
}

/// iOS calls `applicationWillTerminate` only when it ends a running app (for
/// example one playing audio in the background). A suspended app that iOS
/// reclaims, or a process that crashes or is killed, never gets the call, so
/// "without willTerminate" names a class of exits, not a crash.
///
/// The line says how long after launch the state was read: a background launch
/// that was suspended and later opened by the patron reads "foreground" after a
/// long delay. A process that iOS ends before the line is written leaves no
/// line, though the next launch still reports this launch's date.
final class AppLaunchRecorder: @unchecked Sendable {

    /// `ErrorLogExporter` prints this key as "Last Launch".
    static let lastLaunchDateKey = "LastAppLaunchDate"
    static let cleanExitKey = "PalacePreviousSessionCalledWillTerminate"

    private let store: AppLaunchStateStore
    private let now: () -> Date
    private let write: (String) -> Void
    private let lock = NSLock()
    private var previousSession: PreviousSession?
    private var hasWrittenLine = false

    private struct PreviousSession {
        let launch: Date?
        let calledWillTerminate: Bool
        let thisLaunch: Date
    }

    /// How long after launch the app delegate reads the state for a launch
    /// that no scene brought to the foreground.
    static let backgroundLaunchCheckDelay: Duration = .seconds(5)

    init(store: AppLaunchStateStore,
         now: @escaping () -> Date = Date.init,
         write: @escaping (String) -> Void = { Log.record("AppLaunch", $0) }) {
        self.store = store
        self.now = now
        self.write = write
    }

    /// Reads the previous session's state, then stores this launch's date and
    /// clears the clean-exit flag. Runs once per process; later calls do nothing.
    func beginLaunch() {
        _ = readPreviousSession()
    }

    /// Writes the launch line once per process, with the state read by
    /// `beginLaunch` (which it runs first if it has not run).
    func recordLaunch(state: AppLaunchState) {
        let previous = readPreviousSession()
        let isFirstLine = lock.withLock {
            defer { hasWrittenLine = true }
            return !hasWrittenLine
        }
        guard isFirstLine else { return }

        let ending: String
        if previous.calledWillTerminate {
            ending = "terminated normally"
        } else if previous.launch != nil {
            ending = "without willTerminate"
        } else {
            ending = "none"
        }
        let previousLaunchText = previous.launch?.ISO8601Format() ?? "none"
        let readAfter = String(format: "%.1f", now().timeIntervalSince(previous.thisLaunch))
        write("App launch: launched in \(state.rawValue), state read \(readAfter) s after launch, "
              + "previous launch \(previousLaunchText), previous session ended \(ending)")
    }

    /// For a launch that no scene brings forward: waits, then writes the line
    /// with the state at that time. A scene that came forward first has
    /// already written it, so this then writes nothing.
    @MainActor
    func recordLaunchIfNoSceneCameForward(after wait: () async -> Void,
                                          applicationState: () -> UIApplication.State) async {
        await wait()
        recordLaunch(state: AppLaunchState(applicationState()))
    }

    private func readPreviousSession() -> PreviousSession {
        lock.withLock {
            if let previousSession { return previousSession }
            let thisLaunch = now()
            let read = PreviousSession(
                launch: store.object(forKey: Self.lastLaunchDateKey) as? Date,
                calledWillTerminate: store.object(forKey: Self.cleanExitKey) as? Bool == true,
                thisLaunch: thisLaunch)
            store.removeObject(forKey: Self.cleanExitKey)
            store.set(thisLaunch, forKey: Self.lastLaunchDateKey)
            previousSession = read
            return read
        }
    }

    func recordWillTerminate() {
        store.set(true, forKey: Self.cleanExitKey)
    }
}
