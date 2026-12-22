//
//  SidebarView.swift
//  NightPdf
//

import SwiftUI

/// The outline or the page grid: a sheet on iPhone, a sidebar on iPad and the Mac.
enum SidebarTab: String, CaseIterable, Identifiable {
    case outline = "Contents"
    case pages = "Pages"

    var id: Self { self }

    /// The outline when there is one.
    @MainActor static func initial(for model: ReaderModel) -> Self {
        model.outline.isEmpty ? .pages : .outline
    }
}

#if os(iOS)
struct SidebarView: View {
    let model: ReaderModel
    @Binding var isPresented: Bool
    var staysOpen = false

    @State private var tab: SidebarTab?

    private var selectedTab: Binding<SidebarTab> {
        Binding(
            get: { tab ?? .initial(for: model) },
            set: { tab = $0 }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            // A NavigationStack here would inherit DocumentGroup's back button.
            if !staysOpen {
                ZStack(alignment: .trailing) {
                    Picker("View", selection: selectedTab) {
                        ForEach(SidebarTab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("contents.tab")
                    Button("Done", systemImage: "xmark", role: .close) { withAnimation { isPresented = false } }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .labelStyle(.iconOnly)
                        .controlSize(.large)
                        .accessibilityIdentifier("contents.done")
                }
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 8)
            }

            switch staysOpen ? .outline : selectedTab.wrappedValue {
            case .outline:
                OutlineList(model: model, showsPages: !staysOpen) { destination in
                    model.go(to: destination)
                    if !staysOpen { isPresented = false }
                }
            case .pages:
                PagesGrid(model: model) { index in
                    model.go(toPage: index)
                    if !staysOpen { isPresented = false }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.medium, .large])
        // Solid at half height too: on the glass, over the page, small text
        // loses its contrast.
        .presentationBackground(Color(.systemBackground))
        .onAppear { Signposts.end("Show Contents") }
    }
}
#endif

/// The document's outline, with the section the reader is in highlighted.
struct OutlineList: View {
    let model: ReaderModel
    var showsPages = true
    let select: (PageDestination) -> Void

    /// IDs of the current section and the entries above it.
    @State private var currentPath: [Int] = []
    @State private var hasScrolled = false
    /// The entry last chosen. It stays selected while the reader is on its
    /// page, even if another entry starts on the same page.
    @State private var chosen: OutlineNode.ID?
    /// The section the reader was in when `chosen` was set.
    @State private var chosenAt: OutlineNode.ID?
    @State private var expanded: Set<OutlineNode.ID> = []

    var body: some View {
        if model.outline.isEmpty {
            ContentUnavailableView(
                "No Contents",
                systemImage: "list.bullet",
                description: Text("This document doesn’t have a table of contents.")
            )
        } else {
            ScrollViewReader { proxy in
                Group {
                    #if os(macOS)
                    List(selection: selection) {
                        ForEach(model.outline) { entry(for: $0) }
                    }
                    .listStyle(.sidebar)
                    #else
                    List {
                        ForEach(model.outline) { entry(for: $0) }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .scrollEdgeEffectHidden(true, for: .top)
                    .environment(\.defaultMinListRowHeight, 44)
                    #endif
                }
                // Again as the reader moves on while it stays open (the Mac's sidebar).
                .task(id: [model.currentPageIndex, model.currentOutlineID ?? -1]) {
                    if chosen != nil, model.currentOutlineID != chosenAt {
                        chosen = nil   // read on past it
                    }
                    let path = model.currentOutlinePath().map(\.id)
                    if path != currentPath { expanded.formUnion(path.dropLast()) }
                    let target = path.last, shown = currentPath.last
                    currentPath = path
                    guard let target else { return }
                    if !hasScrolled {
                        await Task.yield()
                        proxy.scrollTo(target, anchor: .center)
                        hasScrolled = true
                    } else if target != shown {
                        withAnimation { proxy.scrollTo(target) }   // only as far as it takes to show it
                    }
                }
            }
        }
    }

    /// The sections the reader is in are bold: text in the accent color is too
    /// faint on the sheet's white for small type.
    private func row(for node: OutlineNode) -> some View {
        HStack {
            Text(node.title)
                #if os(macOS)
                .fontWeight(currentPath.contains(node.id) ? .semibold : .regular)
                .foregroundStyle(.primary)
                #else
                .font(.subheadline)
                .fontWeight(node.id == (chosen ?? currentPath.last) ? .semibold : .medium)
                .foregroundStyle(Color.primary.opacity(node.id == (chosen ?? currentPath.last) ? 1 : 0.7))
                .lineLimit(1)
                .truncationMode(.tail)
                #endif
            Spacer()
            if showsPages, let page = model.pageIndex(of: node) {
                Text("\(page + 1)")
                    .monospacedDigit()
                    #if os(macOS)
                    .foregroundStyle(.primary)
                    #else
                    .foregroundStyle(.secondary)
                    #endif
            }
        }
    }

    private func entry(for node: OutlineNode, depth: Int = 0) -> AnyView {
        #if os(macOS)
        let item = row(for: node)
            .contentShape(.rect)
            // A click on the selected entry doesn't change the
            // selection, but still goes to the entry's start.
            .simultaneousGesture(TapGesture().onEnded {
                guard let destination = node.destination else { return }
                chosen = node.id
                select(destination)
                chosenAt = model.currentOutlineID
            })
            .selectionDisabled(node.destination == nil)
            .tag(node.id)
            .accessibilityIdentifier("outline.\(node.id)")
            .id(node.id)
        guard let children = node.children else { return AnyView(item) }
        let isExpanded = Binding(
            get: { expanded.contains(node.id) },
            set: { if $0 { expanded.insert(node.id) } else { expanded.remove(node.id) } }
        )
        return AnyView(DisclosureGroup(isExpanded: isExpanded) {
            ForEach(children) { entry(for: $0) }
        } label: {
            item
        })
        #else
        let isCurrent = node.id == (chosen ?? currentPath.last)
        let isExpanded = expanded.contains(node.id)
        let item = HStack(spacing: 2) {
            Button {
                withAnimation { expanded.formSymmetricDifference([node.id]) }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 20, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .opacity(node.children == nil ? 0 : 1)
            .disabled(node.children == nil)
            .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
            .accessibilityHidden(node.children == nil)
            Button {
                if let destination = node.destination {
                    chosen = node.id
                    select(destination)
                    chosenAt = model.currentOutlineID
                }
            } label: {
                row(for: node)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(node.destination == nil)
            .accessibilityAddTraits(isCurrent ? .isSelected : [])
            .accessibilityIdentifier("outline.\(node.id)")
        }
        .padding(.leading, CGFloat(depth) * 14)
        .padding(.trailing, 20)
        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 0))
        .listRowBackground(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(isCurrent ? 0.1 : 0)).padding(.horizontal, 10))
        .listRowSeparator(.hidden)
        .id(node.id)
        guard let children = node.children, isExpanded else { return AnyView(item) }
        return AnyView(Group {
            item
            ForEach(children) { entry(for: $0, depth: depth + 1) }
        })
        #endif
    }

    #if os(macOS)
    /// The current section; choosing another, by click or arrow keys, goes there.
    private var selection: Binding<OutlineNode.ID?> {
        Binding(
            get: { chosen ?? currentPath.last },
            set: { id in
                guard let id, let destination = Self.node(id, in: model.outline)?.destination else { return }
                chosen = id
                select(destination)
                chosenAt = model.currentOutlineID
            }
        )
    }

    private static func node(_ id: OutlineNode.ID, in nodes: [OutlineNode]) -> OutlineNode? {
        for node in nodes {
            if node.id == id { return node }
            if let found = Self.node(id, in: node.children ?? []) { return found }
        }
        return nil
    }
    #endif
}

/// A thumbnail of every page, with the current one marked.
struct PagesGrid: View {
    let model: ReaderModel
    let select: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            Group {
                #if os(macOS)
                // One column, like Preview's sidebar. The list's selection marks the
                // current page, and arrow keys move through the pages.
                List(0..<model.pageCount, id: \.self, selection: selection) { index in
                    PageThumbnail(model: model, index: index, isCurrent: false)
                        .accessibilityIdentifier("thumbnail.\(index + 1)")
                        .frame(maxWidth: 130)
                        .frame(maxWidth: .infinity)
                        .contentShape(.rect)
                        // The current page too: a click goes to its top.
                        .simultaneousGesture(TapGesture().onEnded { select(index) })
                        .padding(.vertical, 4)
                        .id(index)
                }
                .listStyle(.sidebar)
                #else
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 16)], spacing: 20) {
                        ForEach(0..<model.pageCount, id: \.self) { index in
                            Button {
                                select(index)
                            } label: {
                                PageThumbnail(model: model, index: index, isCurrent: index == model.currentPageIndex)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("thumbnail.\(index + 1)")
                            .id(index)
                        }
                    }
                    .padding()
                }
                #endif
            }
            .onAppear {
                proxy.scrollTo(model.currentPageIndex, anchor: .center)
            }
            // Keeps up with the reader while the grid stays open (the Mac's sidebar).
            .onChange(of: model.currentPageIndex) { _, index in
                withAnimation { proxy.scrollTo(index) }   // only as far as it takes to show it
            }
        }
    }

    #if os(macOS)
    private var selection: Binding<Int?> {
        Binding(
            get: { model.currentPageIndex },
            set: { index in
                if let index { select(index) }
            }
        )
    }
    #endif
}

private struct PageThumbnail: View {
    let model: ReaderModel
    let index: Int
    let isCurrent: Bool

    @Environment(\.displayScale) private var displayScale
    @State private var image: PlatformImage?
    @State private var width: CGFloat = 0

    private struct RenderID: Equatable {
        let size: CGSize?
        let scale: CGFloat
        let inverts: Bool
    }

    /// The cell's width, rounded up to one of a few sizes so cells a few
    /// points apart share cached thumbnails.
    private var renderSize: CGSize? {
        guard width > 0 else { return nil }
        let bucket: CGFloat = width <= 130 ? 130 : width <= 160 ? 160 : 240
        return CGSize(width: bucket, height: bucket * 170 / 130)
    }

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    Rectangle()
                        .fill(.fill.tertiary)
                        .aspectRatio(8.5 / 11, contentMode: .fit)
                }
            }
            .clipShape(.rect(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(isCurrent ? Color.accentColor : Color.secondary.opacity(0.3),
                                  lineWidth: isCurrent ? 2.5 : 0.5)
            }

            // Medium: the contrast check reads a thin caption digit as faint.
            Text("\(index + 1)")
                .font(.caption.monospacedDigit())
                .fontWeight(isCurrent ? .bold : .medium)
                .foregroundStyle(.primary)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // Drawn again for a screen with another scale, e.g. a window moved to a non-Retina display.
        .task(id: RenderID(size: renderSize, scale: displayScale, inverts: model.invertsPages)) {
            guard let renderSize else { return }
            image = await model.thumbnail(forPage: index, fitting: renderSize, scale: displayScale)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(index + 1)")
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }
}
