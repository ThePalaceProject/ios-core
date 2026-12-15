//
//  UIImage.swift
//  Palace
//
//  Created by Vladimir Fedorov on 13.07.2022.
//  Copyright © 2022 The Palace Project. All rights reserved.
//

import UIKit

extension UIImage {

    /// A solid image with the aspect ratio of `size`, at most `maxSide` pixels on
    /// its longer side. An aspect-fit image view shows it at the page's shape, so
    /// the bitmap does not need the page's full size.
    ///
    /// Drawn with `UIGraphicsImageRenderer`: `UIGraphicsBeginImageContextWithOptions`
    /// raises an exception when the system cannot allocate the bitmap.
    /// - Returns: nil when `size` has no positive, finite width and height.
    static func placeholder(color: UIColor, aspectOf size: CGSize, maxSide: CGFloat = 32) -> UIImage? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return nil
        }
        let scale = maxSide / max(size.width, size.height)
        let pixelSize = CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: pixelSize))
        }
    }
}
