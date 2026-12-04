import SwiftUI

/// The non-color cue for a selected option. Options that show their selection
/// with a tint or a fill add a checkmark when the patron turns on
/// Differentiate Without Color, so the selection does not depend on color.
enum SelectionCue {

    static let symbolName = "checkmark"

    /// The symbol to draw beside the option, or nil when color is enough.
    static func symbol(isSelected: Bool, differentiateWithoutColor: Bool) -> String? {
        isSelected && differentiateWithoutColor ? symbolName : nil
    }
}
