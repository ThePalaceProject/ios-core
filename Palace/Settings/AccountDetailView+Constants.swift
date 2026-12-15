//
//  AccountDetailView+Constants.swift
//  Palace
//
//  Copyright © 2025 The Palace Project. All rights reserved.
//

import SwiftUI

extension AccountDetailView {
    enum Layout {
        static let logoSize: CGFloat = 44
        static let logoSizeList: CGFloat = 50
        static let logoSpacing: CGFloat = 16
        static let logoSpacingList: CGFloat = 12
        static let horizontalPadding: CGFloat = 25
        static let verticalPaddingLarge: CGFloat = 40
        static let verticalPaddingSmall: CGFloat = 8
        static let verticalPaddingMedium: CGFloat = 12
        static let verticalPaddingInput: CGFloat = 2
        /// Extra height above and below the PIN row's Show label that still takes taps.
        static let showButtonTapPadding: CGFloat = 12
        static let separatorHeight: CGFloat = 0.5
        static let buttonHeight: CGFloat = 50
        static let buttonWidth: CGFloat = 100
        static let barcodeHeight: CGFloat = 100
        static let barcodeBottomPadding: CGFloat = 8
        static let buttonCornerRadius: CGFloat = 8
        static let buttonIDPSpacing: CGFloat = 12
    }

    enum Typography {
        static let libraryNameSize: CGFloat = 19
        static let messageSize: CGFloat = 14
        static let buttonSize: CGFloat = 17
        static let headerSize: CGFloat = 18
    }
}
