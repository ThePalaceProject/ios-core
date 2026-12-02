//
//  PositionNetworkAdapter.swift
//  PalaceReadingPosition
//
//  Network seam — concrete implementations live in the Palace target so
//  the SPM package stays free of `URLSession`/`TPPNetworkExecutor`
//  dependencies.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation

/// The network seam between `PositionWriter` and the rest of the app.
///
/// Implementations translate `PositionSnapshot` into whatever wire format
/// the server expects (Open Annotations payload, custom JSON, etc.) and
/// map transport errors into `PositionWriterError`.
public protocol PositionNetworkAdapter: AnyObject, Sendable {
    /// POST the snapshot. Returns the server-assigned identifier on
    /// success.
    func post(_ snapshot: PositionSnapshot) async throws -> ServerPositionID

    /// POST the snapshot. `final` is true when the reader paused, stopped,
    /// closed, went to the background or finished a chapter: this is the
    /// last position for now, so an adapter can keep it for a later retry
    /// if the post fails.
    func post(_ snapshot: PositionSnapshot, final: Bool) async throws -> ServerPositionID

    /// GET the most-recent stored snapshot for a book. Returns `nil` if
    /// the server has nothing stored.
    func fetch(bookID: String) async throws -> PositionSnapshot?
}

extension PositionNetworkAdapter {
    /// Adapters with no retry of their own post a final snapshot like any other.
    // PUBLIC_INTENT: default witness for the public `post(_:final:)` requirement, so adapters outside the package need not implement it.
    public func post(_ snapshot: PositionSnapshot, final: Bool) async throws -> ServerPositionID {
        try await post(snapshot)
    }
}
