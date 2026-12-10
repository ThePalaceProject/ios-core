//
//  BookListRow.swift
//  Palace
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import SwiftUI
import PalaceBookModel
import PalaceUtilities

/// One book in a book list (My Books, Holds, search, catalog lists).
///
/// The row is a Button, so VoiceOver reads the whole cell as one element and
/// the Read, Return and other buttons inside it are not swipe stops. Each
/// button the row shows is therefore also offered as a named custom action
/// (the Actions rotor), with the button's title and handler. On a device
/// (iOS 26) the inner buttons did not reach the rotor by themselves.
struct BookListRow: View {
    @ObservedObject var model: BookCellModel
    /// Observed so a sample's Preview/Close action title follows playback.
    @ObservedObject var samplePreviewManager: SamplePreviewManager
    var previewEnabled: Bool = true
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect, label: {
            BookCell(model: model, previewEnabled: previewEnabled)
        })
        .buttonStyle(.palacePressable)
        .applyBorderStyle()
        .accessibilityLabel(model.book.voiceOverLabel)
        .accessibilityValue(busyValue)
        .accessibilityHint(Strings.Accessibility.opensBookDetails)
        .accessibilityIdentifier(AccessibilityID.BookList.cell(model.book.identifier))
        .accessibilityActions {
            // SwiftUI hands these to VoiceOver last first (seen on iOS 26.5 and
            // 27.2), so they are listed in reverse to be offered in the
            // buttons' order: Read before Return. BookListRowAccessibilityTests
            // and MyBooksSpeechTests pin the order.
            ForEach(actionTypes.reversed(), id: \.self) { type in
                Button(type.title(for: model.book)) {
                    model.callDelegate(for: type)
                }
            }
        }
    }

    /// The row's visible buttons that a patron can use now. A button is
    /// disabled while the row is processing, so it is not offered then.
    /// "Returning" is a progress indicator: its action would start a second
    /// return without the confirmation.
    private var actionTypes: [BookButtonType] {
        BookButtonType.shown(model.buttonTypes, previewEnabled: previewEnabled)
            .filter { $0 != .returning && !model.isProcessing(for: $0) }
    }

    /// Says why the row has no actions while it is busy; empty otherwise.
    private var busyValue: String {
        if model.buttonTypes.contains(.returning) {
            return Strings.BookDetailView.returning
        }
        if model.stableButtonState == .downloadInProgress {
            return Strings.BookCell.downloading
        }
        if model.isLoading {
            return Strings.BookCell.loading
        }
        return ""
    }
}

extension Strings.BookCell {
    static let loading = NSLocalizedString("Loading", comment: "VoiceOver value on a book row while a borrow, return or other action for that book is in progress")
}
