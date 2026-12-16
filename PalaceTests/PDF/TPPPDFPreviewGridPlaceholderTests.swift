//
//  TPPPDFPreviewGridPlaceholderTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace

/// The grid shows a placeholder in each cell until the page preview renders.
@MainActor
final class TPPPDFPreviewGridPlaceholderTests: XCTestCase {

    private var window: UIWindow?

    override func tearDown() async throws {
        window?.rootViewController = nil
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    /// A page-size bitmap per cell is what fails to allocate on a low-memory iPad;
    /// the placeholder keeps the page's shape in a small bitmap instead.
    func testCellPlaceholder_KeepsPageShapeInASmallBitmap() throws {
        let grid = show(TPPPDFPreviewGridController(
            document: TPPPDFDocument(data: AppCacheSizesTests.makePDFData(pageCount: 2)),
            indices: nil,
            byteCounter: CacheByteCounter()
        ))

        // Read before the run loop turns: the rendered preview arrives on a later main-queue hop.
        let cell = try XCTUnwrap(grid.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? TPPPDFPreviewGridCell)
        let placeholder = try XCTUnwrap(cell.imageView.image?.cgImage)

        XCTAssertLessThanOrEqual(max(placeholder.width, placeholder.height), 32)
        XCTAssertEqual(Double(placeholder.width) / Double(placeholder.height), 612.0 / 792.0, accuracy: 0.05)
    }

    func testPlaceholder_ForAWidePage_KeepsItsShape() throws {
        let image = try XCTUnwrap(UIImage.placeholder(color: .white, aspectOf: CGSize(width: 1_600, height: 400))?.cgImage)

        XCTAssertEqual(image.width, 32)
        XCTAssertEqual(image.height, 8)
    }

    func testPlaceholder_ForAThinPage_IsAtLeastOnePixelWide() throws {
        let image = try XCTUnwrap(UIImage.placeholder(color: .white, aspectOf: CGSize(width: 1, height: 10_000))?.cgImage)

        XCTAssertEqual(image.width, 1)
        XCTAssertEqual(image.height, 32)
    }

    /// The placeholder reads as a blank page: every pixel is the given color, with no alpha channel to blend.
    func testPlaceholder_IsAnOpaqueFillOfTheColor() throws {
        let image = try XCTUnwrap(UIImage.placeholder(color: .white, aspectOf: CGSize(width: 612, height: 792))?.cgImage)

        XCTAssertTrue([.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo), "alphaInfo \(image.alphaInfo.rawValue)")
        for (x, y) in [(0, 0), (image.width - 1, image.height - 1), (image.width / 2, image.height / 2)] {
            XCTAssertEqual(try rgba(of: image, x: x, y: y), [255, 255, 255, 255], "pixel (\(x), \(y))")
        }
    }

    /// A page with no usable size gets no placeholder rather than a failed draw.
    func testPlaceholder_ForAnEmptyOrInvalidSize_IsNil() {
        XCTAssertNil(UIImage.placeholder(color: .white, aspectOf: .zero))
        XCTAssertNil(UIImage.placeholder(color: .white, aspectOf: CGSize(width: 0, height: 100)))
        XCTAssertNil(UIImage.placeholder(color: .white, aspectOf: CGSize(width: 100, height: 0)))
        XCTAssertNil(UIImage.placeholder(color: .white, aspectOf: CGSize(width: 100, height: -1)))
        XCTAssertNil(UIImage.placeholder(color: .white, aspectOf: CGSize(width: CGFloat.nan, height: 100)))
        XCTAssertNil(UIImage.placeholder(color: .white, aspectOf: CGSize(width: CGFloat.infinity, height: 100)))
    }

    private func rgba(of image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            return true
        }
        XCTAssertTrue(drawn, "could not make a 1-pixel context")
        return pixel
    }

    private func show(_ grid: TPPPDFPreviewGridController) -> TPPPDFPreviewGridController {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = grid
        window.isHidden = false
        grid.collectionView.layoutIfNeeded()
        self.window = window
        return grid
    }
}
