//
//  LastSessionCrashProbe.swift
//  Palace
//
//  "Did the previous session crash?" for the rating prompt, which must not
//  ask for a rating right after a crash: the app's own clean-exit marker,
//  combined with Crashlytics.
//

import Foundation

/// A file that exists while the main window scene is active. If the process
/// ends while it exists, the next launch finds it and treats that as a crash.
///
/// It is cleared on resign-active, so a force-quit from the app switcher (the
/// app is inactive, not active, when it is killed) and every iOS background
/// stop leave it clear. A file create or remove is a direct system call, so
/// the state is on disk before a crash a moment later.
final class CleanExitMarker {

  private let fileURL: URL
  private let fileManager: FileManager

  /// Whether the previous process left the marker set. Read once, at init,
  /// before this process changes it.
  let wasSetAtLaunch: Bool

  init(fileURL: URL, fileManager: FileManager = .default) {
    self.fileURL = fileURL
    self.fileManager = fileManager
    self.wasSetAtLaunch = fileManager.fileExists(atPath: fileURL.path)
  }

  /// The main window scene became active.
  func markActive() {
    guard !fileManager.fileExists(atPath: fileURL.path) else { return }
    fileManager.createFile(atPath: fileURL.path, contents: Data())
  }

  /// The main window scene stopped being active, or the app is terminating.
  func markInactive() {
    try? fileManager.removeItem(at: fileURL)
  }

  /// The marker's location in Application Support.
  static func defaultFileURL(fileManager: FileManager = .default) -> URL {
    let base = (try? fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true))
      ?? fileManager.temporaryDirectory
    return base.appendingPathComponent("PalaceCleanExitMarker")
  }
}

/// Answers the rating prompt's "was the last session crash-free?" question.
///
/// Only the first session of a process can follow a crash: a later session in
/// the same process follows one that plainly did not end in a crash.
final class LastSessionCrashProbe {

  private let crashlyticsSaysPreviousRunCrashed: () -> Bool
  private let markerWasSetAtLaunch: () -> Bool
  private var hasAnswered = false

  init(crashlyticsSaysPreviousRunCrashed: @escaping () -> Bool,
       markerWasSetAtLaunch: @escaping () -> Bool) {
    self.crashlyticsSaysPreviousRunCrashed = crashlyticsSaysPreviousRunCrashed
    self.markerWasSetAtLaunch = markerWasSetAtLaunch
  }

  /// The app's probe: Crashlytics' "was the last session crash-free?" answer,
  /// and the marker's reading from this launch.
  static func make(crashlyticsSaysLastSessionCrashFree: @escaping () -> Bool,
                   marker: CleanExitMarker) -> LastSessionCrashProbe {
    LastSessionCrashProbe(
      crashlyticsSaysPreviousRunCrashed: { !crashlyticsSaysLastSessionCrashFree() },
      markerWasSetAtLaunch: { marker.wasSetAtLaunch })
  }

  func wasLastSessionCrashFree() -> Bool {
    guard !hasAnswered else { return true }
    hasAnswered = true
    return !(crashlyticsSaysPreviousRunCrashed() || markerWasSetAtLaunch())
  }
}

/// The order of work in `applicationWillTerminate`. The clean-exit record and
/// the marker come first, because on iPad-on-Mac the method ends in `_exit(0)`.
enum AppTerminationSequence {
  static func run(recordCleanExit: () -> Void,
                  clearCleanExitMarker: () -> Void,
                  cleanUp: () -> Void,
                  exitIfNeeded: () -> Void) {
    recordCleanExit()
    clearCleanExitMarker()
    cleanUp()
    exitIfNeeded()
  }
}
