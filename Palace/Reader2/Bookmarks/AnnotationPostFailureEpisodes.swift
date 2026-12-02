//
//  AnnotationPostFailureEpisodes.swift
//  Palace
//
//  Groups failed listening-position posts into episodes, so a server outage
//  reports "Error posting annotation" (902) once instead of once a minute.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation

/// How one reading-position post ended, for the caller that paces the posts.
enum ReadingPositionPostOutcome: Sendable {
    case succeeded(AnnotationResponse)
    /// Sync is off or the library has no annotations URL; nothing was sent.
    case notSent
    /// The connection failed and the offline queue holds the write.
    case queuedForRetry(timedOut: Bool)
    /// The server refused the post, or the transport failed and nothing
    /// queued it. `statusCode` is the server's answer when there was one.
    case failed(statusCode: Int?)

    /// The legacy completion value: the server's response on success, else nil.
    var response: AnnotationResponse? {
        if case let .succeeded(response) = self { return response }
        return nil
    }
}

/// Consecutive failed posts per book. The first failure opens an episode and
/// is reported; the next success closes it with one recovery record.
///
/// `@unchecked Sendable`: all mutable state is guarded by `lock`.
final class AnnotationPostFailureEpisodes: @unchecked Sendable {

    /// The episode a success closed.
    struct Recovery: Equatable {
        let failureCount: Int
        let duration: TimeInterval
    }

    private let lock = NSLock()
    private let clock: @Sendable () -> Date
    private var open: [String: (start: Date, failures: Int)] = [:]

    init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
    }

    /// Counts a failure. Returns the failures in the book's episode so far;
    /// 1 means this failure opened it.
    func recordFailure(forBook bookID: String) -> Int {
        let now = clock()
        return lock.withLock {
            var episode = open[bookID] ?? (start: now, failures: 0)
            episode.failures += 1
            open[bookID] = episode
            return episode.failures
        }
    }

    /// Closes the book's episode, if one is open.
    func recordSuccess(forBook bookID: String) -> Recovery? {
        let now = clock()
        return lock.withLock {
            guard let episode = open.removeValue(forKey: bookID) else { return nil }
            return Recovery(failureCount: episode.failures, duration: now.timeIntervalSince(episode.start))
        }
    }
}
