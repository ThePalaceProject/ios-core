import SwiftUI

/// One INFORMATION row: the label in a column beside the value, or above the
/// value at accessibility text sizes, where a label column would push the
/// value past the screen edge.
struct InfoRowLayout<Label: View, Value: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let label: Label
    private let value: Value

    init(@ViewBuilder label: () -> Label, @ViewBuilder value: () -> Value) {
        self.label = label()
        self.value = value()
    }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                label
                value
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                label
                    .frame(minWidth: 100, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                value
            }
        }
    }
}
