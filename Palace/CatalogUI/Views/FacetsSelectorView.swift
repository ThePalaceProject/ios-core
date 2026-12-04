import SwiftUI

struct FacetsSelectorView: View {
    let facetGroups: [CatalogFilterGroup]
    let onSelect: (CatalogFilter) -> Void
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(facetGroups, id: \.id) { group in
                    HStack(spacing: 8) {
                        ForEach(group.filters, id: \.id) { facet in
                            FacetChip(title: facet.title,
                                      isActive: facet.active,
                                      differentiateWithoutColor: differentiateWithoutColor) {
                                onSelect(facet)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}

/// One catalog facet. The active facet has a filled capsule, and with
/// Differentiate Without Color on, a checkmark as well.
struct FacetChip: View {
    let title: String
    let isActive: Bool
    let differentiateWithoutColor: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action, label: {
            HStack(spacing: 4) {
                if let symbol = SelectionCue.symbol(isSelected: isActive,
                                                    differentiateWithoutColor: differentiateWithoutColor) {
                    Image(systemName: symbol)
                        .font(.footnote.weight(.semibold))
                        .accessibilityHidden(true)
                }
                Text(title)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(isActive ? Color.gray.opacity(0.3) : Color.clear)
            .clipShape(Capsule())
            .contentShape(Capsule())
        })
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

// MARK: - Entry Points (Grouped feed filtering)

struct EntryPointsSelectorView: View {
    let entryPoints: [CatalogFilter]
    let onSelect: (CatalogFilter) -> Void
    @State private var selectionIndex: Int = 0
    @State private var pendingIndex: Int = 0

    var body: some View {
        HStack {
            Picker("", selection: $selectionIndex) {
                ForEach(entryPoints.indices, id: \.self) { idx in
                    Text(entryPoints[idx].title).tag(idx)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 44)
        }
        .frame(maxWidth: 700)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 12)
        .accessibilityLabel(Strings.Generic.catalogFilter)
        .onAppear {
            if let idx = entryPoints.firstIndex(where: { $0.active }) {
                selectionIndex = idx
                pendingIndex = idx
            } else {
                selectionIndex = min(selectionIndex, max(entryPoints.count - 1, 0))
                pendingIndex = selectionIndex
            }
        }
        .onChange(of: selectionIndex) { _, idx in
            guard entryPoints.indices.contains(idx) else { return }
            pendingIndex = idx
            // Debounce slight delay to avoid double reloads when tabs change
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if pendingIndex == idx, entryPoints.indices.contains(idx) {
                    onSelect(entryPoints[idx])
                }
            }
        }
        .onChange(of: entryPoints.count) { _, _ in
            if let idx = entryPoints.firstIndex(where: { $0.active }) {
                selectionIndex = idx
                pendingIndex = idx
            } else {
                selectionIndex = min(selectionIndex, max(entryPoints.count - 1, 0))
                pendingIndex = selectionIndex
            }
        }
    }
}

private extension NSObject {
    @objc var _uuid: String { String(ObjectIdentifier(self).hashValue) }
}
