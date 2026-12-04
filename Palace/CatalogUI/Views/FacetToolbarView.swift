import SwiftUI

struct FacetToolbarView: View {
    let title: String?
    let showFilter: Bool
    let onSort: (() -> Void)?
    let onFilter: () -> Void
    let currentSortTitle: String?
    var appliedFiltersCount: Int = 0

    var body: some View {
        HStack(spacing: 10) {
            if let title {
                Text(title)
                    .palaceFont(size: 18)
                    .bold()
            }
            Spacer()
            if let onSort = onSort, let currentSortTitle = currentSortTitle {
                Button(action: onSort) {
                    HStack(spacing: 2) {
                        ImageProviders.MyBooksView.sort
                        Text(currentSortTitle)
                    }
                    .palaceFont(size: 14)
                    .frame(minWidth: Self.minimumTouchTarget, minHeight: Self.minimumTouchTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(format: Strings.Generic.sortByFormat, currentSortTitle))
            }
            if showFilter {
                Button(action: onFilter) {
                    HStack(spacing: 3) {
                        ImageProviders.MyBooksView.filter
                        if appliedFiltersCount > 0 {
                            Text("\(Strings.Catalog.filter) (\(appliedFiltersCount))")
                        } else {
                            Text(Strings.Catalog.filter)
                        }
                    }
                    .palaceFont(size: 14)
                    .frame(minWidth: Self.minimumTouchTarget, minHeight: Self.minimumTouchTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(appliedFiltersCount > 0 ? String(format: Strings.Generic.filterWithCount, appliedFiltersCount) : Strings.Generic.filter)
            }
        }
        .padding(.horizontal, 12)
    }

    /// Apple's minimum touch target, in points, for the sort and filter buttons.
    private static let minimumTouchTarget: CGFloat = 44
}
