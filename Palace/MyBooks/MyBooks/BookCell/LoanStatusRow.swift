//
//  LoanStatusRow.swift
//  Palace
//
//  A loan line: a label (the due date, or how long the loan lasts) and the
//  time left. Used by the My Books row and the borrow sheet.
//

import SwiftUI

struct LoanStatusRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let label: Text
    let value: String

    init(label: Text, value: String) {
        self.label = label
        self.value = value
    }

    /// `label` is already localized, so it is shown as given.
    init(label: String, value: String) {
        self.init(label: Text(label), value: value)
    }

    var body: some View {
        // At accessibility sizes the label and value each take the full width
        // and keep their full wrapped height, so a container that runs short of
        // height (a sheet, a grid row) cannot cut them to one truncated line.
        // Other sizes keep the label and value side by side, as before.
        let stacked = dynamicTypeSize.isAccessibilitySize
        (stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                 : AnyLayout(HStackLayout(alignment: .bottom, spacing: 10))) {
            label
                .font(.subheadline)
                .foregroundStyle(Color.palaceSecondaryLabel)
                .fixedSize(horizontal: false, vertical: stacked)
            if !stacked { Spacer() }
            Text(value)
                .foregroundStyle(colorScheme == .dark ? Color.palaceSuccessLight : Color.palaceSuccessDark)
                .fixedSize(horizontal: false, vertical: stacked)
        }
    }
}
