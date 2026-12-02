//
//  AudiobookPositionAdapter.swift
//  Palace
//
//  Bridge between `PalaceReadingPosition.PositionWriter` and the existing
//  audiobook `AnnotationsManager` surface. Lives in the Palace target so
//  the `PalaceReadingPosition` SPM stays free of `URLSession` /
//  `TPPNetworkExecutor` / `TPPAnnotations` dependencies.
//
//  `fetch(bookID:)` returns nil: audiobook conflict resolution reads the
//  local registry, not the server.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation
import PalaceReadingPosition
import PalaceBookRegistry

/// Network adapter for audiobook position writes. Wraps an
/// `AnnotationsManager` and translates `PositionSnapshot` calls into
/// `postListeningPosition` calls. One `AnnotationPostFailureEpisodes` spans
/// all of the book's posts, so an outage reports 902 once.
final class AudiobookPositionAdapter: PositionNetworkAdapter, @unchecked Sendable {
    private let annotations: AnnotationsManager
    private let failureEpisodes: AnnotationPostFailureEpisodes

    init(annotations: AnnotationsManager, failureEpisodes: AnnotationPostFailureEpisodes = AnnotationPostFailureEpisodes()) {
        self.annotations = annotations
        self.failureEpisodes = failureEpisodes
    }

    func post(_ snapshot: PositionSnapshot) async throws -> ServerPositionID {
        try await post(snapshot, final: false)
    }

    /// Maps the post's outcome to the error the writer paces on: a 5xx keeps
    /// its status code and a timeout is `.timedOut`, so both back off.
    func post(_ snapshot: PositionSnapshot, final: Bool) async throws -> ServerPositionID {
        guard let selectorValue = String(data: snapshot.payload, encoding: .utf8) else {
            throw PositionWriterError.malformedSnapshot
        }

        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<ReadingPositionPostOutcome, Never>) in
            annotations.postListeningPosition(
                forBook: snapshot.bookID,
                selectorValue: selectorValue,
                isFinal: final,
                failureEpisodes: failureEpisodes
            ) { outcome in
                continuation.resume(returning: outcome)
            }
        }

        switch outcome {
        case .succeeded(let response):
            guard let serverID = response.serverId, !serverID.isEmpty else {
                throw PositionWriterError.serverError(statusCode: -1, body: nil)
            }
            return serverID
        case .notSent:
            throw PositionWriterError.serverError(statusCode: -1, body: nil)
        case .queuedForRetry(let timedOut):
            throw timedOut ? PositionWriterError.timedOut : PositionWriterError.networkUnavailable
        case .failed(let statusCode):
            throw PositionWriterError.serverError(statusCode: statusCode ?? -1, body: nil)
        }
    }

    func fetch(bookID: String) async throws -> PositionSnapshot? {
        // No remote load for audiobooks; see the file header.
        nil
    }
}
