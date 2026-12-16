//
//  CarPlayImageProvider.swift
//  Palace
//
//  Created for CarPlay audiobook support.
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import CarPlay
import UIKit
import PalaceLogging
import PalaceBookModel

/// Provides artwork images for CarPlay audiobook display
/// Handles async loading, caching, and placeholder generation
///
/// `@MainActor`: every rendering path touches main-actor UIKit — `UIScreen.main`,
/// `UIGraphicsImageRenderer`, `NYPLTenPrintCoverView`, `CPImageSet` — and its
/// consumers (`CarPlayTemplateBuilder`, `CarPlayTemplateManager`) are already
/// main-actor CarPlay UI builders. Hoisting the isolation to the type is the
/// `complete`-mode fix for the "main-actor API from nonisolated context" warnings
/// in `processForCarPlay`/`generatePlaceholder`, and makes `self` a `Sendable`
/// main-actor reference so the async `Task` in `artwork(for:)` no longer needs the
/// completion-box hop. `loadArtwork`'s image loader await runs fine on the main
/// actor (it suspends, it doesn't block).
@MainActor
final class CarPlayImageProvider {

    // MARK: - Constants

    private enum Layout {
        static let artworkSize = CGSize(width: 90, height: 90)
        static let largeArtworkSize = CGSize(width: 300, height: 300)
        static let cornerRadius: CGFloat = 8
    }

    // MARK: - Properties

    private let imageLoader: ImageLoading

    // MARK: - Initialization

    init(imageLoader: ImageLoading) {
        self.imageLoader = imageLoader
    }

    // MARK: - Public Methods

    /// Fetches artwork for a book asynchronously
    /// - Parameters:
    ///   - book: The book to fetch artwork for
    ///   - completion: Called with the artwork. While the cover loads it is
    ///     first called with an image the book already holds, if there is one.
    func artwork(for book: TPPBook, completion: @escaping (UIImage?) -> Void) {
        let cacheKey = carPlayCacheKey(for: book)

        // Check cache first
        if let cached = imageLoader.get(for: cacheKey) {
            completion(cached)
            return
        }

        // `coverImage` is not used here: it can hold a lane's thumbnail, and the
        // artwork is cached, so it would stay blurred after the cover loads.
        if let fullCover = book.fullCoverImage {
            let processed = processForCarPlay(fullCover)
            imageLoader.set(processed, for: cacheKey)
            completion(processed)
            return
        }

        // The cover can take several seconds, so the row shows what is in memory.
        let interim = inMemoryArtwork(for: book)
        if let interim {
            completion(processForCarPlay(interim))
        }

        // Load asynchronously on the main actor (the type is `@MainActor`, so the
        // Task inherits that isolation and `self` is a Sendable main-actor ref —
        // no completion-box hop needed). `loadArtwork`'s image loader await
        // suspends without blocking main; the completion is invoked on main.
        Task { @MainActor in
            let artwork = await loadArtwork(for: book)
            // The book can release its images during the load, so a failed cover
            // keeps the image that the row already shows.
            let image = artwork.isCover ? artwork.image : interim ?? artwork.image
            let processed = processForCarPlay(image ?? generatePlaceholder(for: book))

            // Artwork drawn from a placeholder or a thumbnail is not cached, so
            // the real cover is asked for again the next time.
            if artwork.isCover {
                imageLoader.set(processed, for: cacheKey)
            }

            completion(processed)
        }
    }

    /// Creates a CPImageSet for CarPlay templates
    /// - Parameter book: The book to create an image set for
    /// - Returns: CPImageSet for light and dark mode
    func imageSet(for book: TPPBook) async -> CPImageSet? {
        let image = await loadArtwork(for: book).image ?? generatePlaceholder(for: book)
        let processed = processForCarPlay(image)

        // CarPlay uses same image for both light and dark variants
        return CPImageSet(lightContentImage: processed, darkContentImage: processed)
    }

    // MARK: - Private Methods

    private func carPlayCacheKey(for book: TPPBook) -> String {
        "carplay_\(book.identifier)"
    }

    /// The book's artwork, and whether it is the real cover rather than a stand-in.
    private func loadArtwork(for book: TPPBook) async -> (image: UIImage?, isCover: Bool) {
        if let fullCover = book.fullCoverImage {
            return (fullCover, true)
        }

        // The loader reads the decoded and downloaded-bytes disk caches before
        // the network, so a cover released from memory still shows offline.
        guard book.imageURL != nil || book.imageThumbnailURL != nil else {
            return (inMemoryArtwork(for: book), false)
        }
        // The completion form is called here on the main actor; the async form
        // would send the non-Sendable loader off it.
        let loaded: UIImage? = await withCheckedContinuation { continuation in
            imageLoader.coverImage(for: book) { image in
                continuation.resume(returning: image)
            }
        }
        if let loaded, !loaded.isGeneratedCoverPlaceholder, !loaded.isThumbnailFallback {
            return (loaded, true)
        }
        return (inMemoryArtwork(for: book) ?? loaded, false)
    }

    /// The best image the book already holds, for when the cover cannot load.
    private func inMemoryArtwork(for book: TPPBook) -> UIImage? {
        [book.coverImage, book.thumbnailImage].compactMap { $0 }.first { !$0.isGeneratedCoverPlaceholder }
    }

    private func processForCarPlay(_ image: UIImage) -> UIImage {
        // Scale and add corner radius for CarPlay display
        let targetSize = Layout.artworkSize

        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        format.opaque = false

        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)

        return renderer.image { _ in
            let rect = CGRect(origin: .zero, size: targetSize)

            // Create rounded rect path
            let path = UIBezierPath(roundedRect: rect, cornerRadius: Layout.cornerRadius)
            path.addClip()

            // Draw scaled image
            image.draw(in: rect)
        }
    }

    private func generatePlaceholder(for book: TPPBook) -> UIImage {
        let size = Layout.artworkSize

        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale

        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            // Use TenPrint cover generation for consistent visual style
            if let tenPrintView = NYPLTenPrintCoverView(
                frame: CGRect(origin: .zero, size: size),
                withTitle: book.title,
                withAuthor: book.authors ?? "Unknown Author",
                withScale: 0.4
            ) {
                tenPrintView.layer.render(in: context.cgContext)
            } else {
                // Fallback: simple colored placeholder
                let rect = CGRect(origin: .zero, size: size)
                UIColor.systemGray4.setFill()
                context.fill(rect)

                // Draw audiobook icon
                let iconConfig = UIImage.SymbolConfiguration(pointSize: 32, weight: .medium)
                if let icon = UIImage(systemName: "headphones", withConfiguration: iconConfig) {
                    let iconSize = icon.size
                    let iconOrigin = CGPoint(
                        x: (size.width - iconSize.width) / 2,
                        y: (size.height - iconSize.height) / 2
                    )
                    icon.withTintColor(.systemGray2).draw(at: iconOrigin)
                }
            }
        }
    }
}
