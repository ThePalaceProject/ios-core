//
//  AudiobookDownloadRecordClearing.swift
//  Palace
//
//  Removes the toolkit's per-track download records for a book whose loan
//  has ended.
//

import Foundation
import PalaceAudiobookToolkit

/// Forgets every recorded track download for one book.
///
/// The toolkit records each track download so that a background completion
/// delivered after a relaunch can be moved into place. A download that
/// finishes while the player is open never removes its record, and a launch
/// keeps any record whose file is missing, so without this a returned book's
/// records stay on disk for good and could still finalize audio for it.
protocol AudiobookDownloadRecordClearing {
    func removeDownloadRecords(forBookID bookID: String)
}

extension AudiobookDownloadCoordinator: AudiobookDownloadRecordClearing {
    func removeDownloadRecords(forBookID bookID: String) {
        for record in activeDownloads(forBookID: bookID) {
            removeActiveDownload(sessionIdentifier: record.sessionIdentifier)
        }
    }
}
