import SwiftUI
import PalaceLogging
import PalaceBookModel

@MainActor
final class SamplePreviewManager: ObservableObject {
    @Published private(set) var currentBookID: String?
    @Published private(set) var toolbar: AudiobookSampleToolbar?

    private let activityPolicy: ActivityPolicy

    init(activityPolicy: ActivityPolicy) {
        self.activityPolicy = activityPolicy
    }

    func isShowingPreview(for book: TPPBook) -> Bool {
        currentBookID == book.identifier && toolbar != nil
    }

    func toggle(for book: TPPBook) {
        if isShowingPreview(for: book) {
            close()
            return
        }

        if book.sampleAcquisition?.type == "text/html" {
            Log.info(#file, "Book '\(book.title)' has text/html preview; " +
                     "web previews should be opened via a web view, not the audio toolbar")
            return
        }

        close()

        guard let toolbarView = AudiobookSampleToolbar(book: book, activityPolicy: activityPolicy) else {
            Log.warn(#file, "Could not create sample toolbar for '\(book.title)' " +
                     "(contentType=\(book.defaultBookContentType.rawValue), " +
                     "sampleAcq=\(book.sampleAcquisition?.type ?? "nil"), " +
                     "previewLink=\(book.previewLink?.type ?? "nil"))")
            return
        }

        toolbar = toolbarView
        currentBookID = book.identifier
        try? toolbar?.player.playAudiobook()
    }

    func close() {
        if let player = toolbar?.player {
            player.pauseAudiobook()
        }
        toolbar = nil
        currentBookID = nil
    }
}

struct SamplePreviewBarView: View {
    @ObservedObject private var manager: SamplePreviewManager
    private let onHeightChange: (CGFloat) -> Void

    /// The bar is drawn over the screen it belongs to. `onHeightChange` reports the
    /// height it covers, 0 once it closes, so that screen can add room for it.
    init(
        manager: SamplePreviewManager = AppContainer.production().samplePreviewManager,
        onHeightChange: @escaping (CGFloat) -> Void = { _ in }
    ) {
        self.manager = manager
        self.onHeightChange = onHeightChange
    }

    var body: some View {
        SwiftUI.Group {
            if let toolbar = manager.toolbar {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    toolbar
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
                        .onDisappear { onHeightChange(0) }
                }
            } else {
                EmptyView()
            }
        }
    }
}
