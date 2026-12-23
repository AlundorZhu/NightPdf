//
//  SidebarView.swift
//  NightPdf
//

import SwiftUI
internal import NightPdfCore

/// The document's contents, with the section the reader is in marked: beside
/// the page on iPad and the Mac, over all of it on iPhone.
struct SidebarView: View {
    let model: ReaderModel
    /// After the reader went to an entry.
    var didChoose: () -> Void = {}

    @State private var expanded: Set<OutlineEntry.ID> = []
    @ScaledMetric(relativeTo: .subheadline) private var textScale = 1.0

    #if os(macOS)
    private static let font = Font.body
    private static let rowHeight: CGFloat = 28
    #else
    private static let font = Font.subheadline
    private static let rowHeight: CGFloat = 44
    #endif

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.outline.filter { expanded.isSuperset(of: $0.parents) }) { entry in
                        let isCurrent = entry.id == model.currentEntry?.id
                        let isExpanded = expanded.contains(entry.id)
                        HStack(spacing: 2) {
                            Button {
                                withAnimation { expanded.formSymmetricDifference([entry.id]) }
                            } label: {
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                    .frame(width: 20 * max(textScale, 1), height: Self.rowHeight * max(textScale, 1))
                                    .contentShape(.rect)
                            }
                            .opacity(entry.hasChildren ? 1 : 0)
                            .disabled(!entry.hasChildren)
                            .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
                            .accessibilityHidden(!entry.hasChildren)

                            Button {
                                model.go(to: entry)
                                didChoose()
                            } label: {
                                Text(entry.title)
                                    .font(Self.font.weight(isCurrent ? .semibold : .medium))
                                    .foregroundStyle(.primary.opacity(isCurrent ? 1 : 0.7))
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                                    .contentShape(.rect)
                            }
                            .disabled(entry.destination == nil)
                            .accessibilityAddTraits(isCurrent ? .isSelected : [])
                            .accessibilityIdentifier("outline.\(entry.id)")
                            #if os(macOS)
                            .help(entry.title)
                            #endif
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 2 + CGFloat(entry.parents.count) * 14)
                        .padding(.trailing, 10)
                        .background(.primary.opacity(isCurrent ? 0.1 : 0), in: .rect(cornerRadius: 10))
                        .padding(.horizontal, 10)
                    }
                }
            }
            .scrollEdgeEffectHidden(for: .top)
            // Opens at the current entry, then keeps it in view as the reader moves on.
            .onChange(of: model.currentEntry, initial: true) { old, entry in
                guard let entry else { return }
                let isOpening = old == nil || old == entry
                withAnimation(isOpening ? nil : .default) { expanded.formUnion(entry.parents) }
                Task {   // once its row is there
                    withAnimation(isOpening ? nil : .default) {
                        proxy.scrollTo(entry.id, anchor: isOpening ? .center : nil)
                    }
                }
            }
        }
        .overlay {
            if model.outline.isEmpty {
                ContentUnavailableView(
                    "No Contents",
                    systemImage: "list.bullet",
                    description: Text("This document doesn’t have a table of contents.")
                )
                .contentShape(.rect)
                .onTapGesture(perform: didChoose)
            }
        }
    }
}
