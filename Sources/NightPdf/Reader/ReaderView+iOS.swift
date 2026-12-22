//
//  ReaderView+iOS.swift
//  NightPdf
//

#if os(iOS)
import SwiftUI

/// The reader on iPhone and iPad: the page full screen, with floating bars
/// that a tap hides, and the contents a swipe from the left edge away. The
/// Mac's is in ReaderView+macOS.swift.
struct DocumentReader: View {
    let model: ReaderModel
    let search: DocumentSearch

    @AppStorage("pageAppearance") private var appearance = PageAppearance.automatic
    @AppStorage("pageLayout") private var layout = PageLayout.continuous
    @AppStorage("sidebarWidth") private var sidebarWidth = 240.0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dismiss) private var dismiss

    @State private var showingSidebar = false
    @GestureState private var isSwipingSidebar = false
    @State private var showingGoToPage = false
    @State private var showingResults = false
    @State private var showingKnockSettings = false
    @State private var showsPageIndicator = false
    @FocusState private var searchFieldFocused: Bool
    @State private var width: CGFloat = 0
    @State private var barHeight: CGFloat = 0

    /// On iPhone, and in a window as narrow; otherwise it's beside the page.
    private var sidebarFillsScreen: Bool {
        sizeClass != .regular || UIDevice.current.userInterfaceIdiom == .phone
    }

    var body: some View {
        page
            .overlay(alignment: .top) {
                if !model.hidesBars {
                    Divider()
                        .background(Color(.systemBackground), ignoresSafeAreaEdges: .top)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .leading) {
                if showingSidebar {
                    sidebar
                        .transition(.move(edge: .leading))
                } else {
                    Color.clear
                        .frame(width: 20)
                        .contentShape(.rect)
                        .gesture(DragGesture().onEnded { drag in
                            if drag.translation.width > 40 { showingSidebar = true }
                        })
                        .ignoresSafeArea()
                }
            }
            .animation(.default, value: showingSidebar)
            .toolbar { toolbar.sharedBackgroundVisibility(.hidden) }
            .focusedSceneValue(\.readerActions, ReaderActions(model: model, search: search, find: startSearch,
                                                              goToPage: { showingGoToPage = true }))
            // (`.statusBarHidden` has no effect under DocumentGroup's navigation controller.)
            .persistentSystemOverlays(model.hidesBars ? .hidden : .automatic)
            // With the bars hidden, show the page number for a moment as it changes.
            .task(id: model.currentPageIndex) {
                guard model.hidesBars else { return }
                withAnimation(.easeOut(duration: 0.2)) { showsPageIndicator = true }
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                withAnimation(.easeIn(duration: 0.4)) { showsPageIndicator = false }
            }
            .sheet(isPresented: $showingResults) {
                SearchResultsView(search: search)
            }
            .sheet(isPresented: $showingKnockSettings) {
                KnockSettingsView(knocks: model.knocks, isRegularWidth: sizeClass == .regular)
            }
            .goToPageAlert(isPresented: $showingGoToPage, model: model)
            // The settings listen too, so the meter works before knocking is turned on.
            // In the background, or in a window that isn't showing, nothing listens.
            .onChange(of: model.isSceneActive && (model.knocks.isEnabled || showingKnockSettings), initial: true) { _, listens in
                model.listenForKnocks(listens)
            }
            .onDisappear {
                model.close()
            }
    }

    private func startSearch() {
        withAnimation(.snappy) {
            model.hidesBars = false
            search.begin()
        }
        searchFieldFocused = true
    }

    // MARK: - Page and bars

    private var page: some View {
        ZStack(alignment: .bottom) {
            ReaderCanvas(model: model, layout: layout, invertsPages: appearance.invertsPages(in: colorScheme),
                         highlights: search.highlights,
                         hidesBars: model.hidesBars || (showingSidebar && sidebarFillsScreen),
                         bottomObscuredHeight: model.hidesBars && !search.isActive ? 0 : barHeight,
                         sidebarWidth: showingSidebar && !sidebarFillsScreen ? sidebarWidth : 0)
                .ignoresSafeArea()

            // ⌘F on a hardware keyboard, also while the bars are hidden or a
            // search is open (it puts the focus back in the field). Hidden
            // views lose their shortcuts; an invisible one keeps it.
            Button("Search", action: startSearch)
                .keyboardShortcut("f")
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)

            // DocumentGroup's viewer doesn't show `.bottomBar` items.
            ZStack(alignment: .bottom) {
                if search.isActive {
                    SearchBar(search: search, isFocused: $searchFieldFocused, width: width,
                              showResults: { showingResults = true })
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if !model.hidesBars {
                    Button {
                        showingGoToPage = true
                    } label: {
                        Text("\(model.currentPageIndex + 1) of \(model.pageCount)")
                            .monospacedDigit()
                            .lineLimit(1)
                            .padding(.horizontal, 16)
                            .barItem()
                    }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .accessibilityLabel("Page \(model.currentPageIndex + 1) of \(model.pageCount)")
                    .accessibilityHint("Go to a page")
                    .accessibilityIdentifier("reader.page")
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if showsPageIndicator {
                    // VoiceOver users can show the bars instead.
                    Text("\(model.currentPageIndex + 1) / \(model.pageCount)")
                        .font(.subheadline.monospacedDigit())
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.bottom, 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .buttonStyle(.plain)
            .font(.body.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
            // The buttons show the large content viewer past this size.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Back", systemImage: "chevron.backward") { dismiss() }
                .accessibilityIdentifier("reader.close")
        }

        if let destination = model.returnStack.last {
            ToolbarItem(placement: .topBarTrailing) {
                ReturnButton(model: model, destination: destination)
            }
        }

        if model.isCentreLocked || model.isOffCentre {
            ToolbarItem(placement: .topBarTrailing) {
                Button(model.isCentreLocked ? "Unlock Page Position" : "Center Page",
                       systemImage: model.isCentreLocked ? "lock.fill" : "arrow.left.and.right") {
                    withAnimation { model.isCentreLocked.toggle() }
                }
                .accessibilityIdentifier("reader.recentre")
            }
        }

        ToolbarItem(placement: .topBarTrailing) {
            Button("Search", systemImage: "magnifyingglass", action: startSearch)
                .accessibilityIdentifier("reader.search")
        }

        ToolbarItem(placement: .topBarTrailing) {
            Menu("More", systemImage: "ellipsis") {
                Button("Go to Page…", systemImage: "number") {
                    showingGoToPage = true
                }

                Section {
                    DisplaySettingsPickers(layout: $layout, appearance: $appearance)

                    Button {
                        showingKnockSettings = true
                    } label: {
                        Label("Knock to Scroll…", systemImage: "hand.tap")
                        Text(model.knocks.isEnabled ? "On" : "Off")
                    }
                }

                Section {
                    if let url = model.fileURL {
                        ShareLink(item: url)
                    }
                }
            }
            .accessibilityIdentifier("reader.more")
        }
    }

    // MARK: - Sidebar

    /// Beside the page and its navigation bar, as tall as the screen, and as
    /// wide as its edge is dragged; or the whole screen, until an entry is
    /// chosen. A swipe to the left closes it.
    private var sidebar: some View {
        // The window's leave the navigation bar out: the sidebar goes up beside it.
        let safeArea = model.view?.window?.safeAreaInsets ?? .zero
        return HStack(spacing: 0) {
            SidebarView(model: model) {
                if sidebarFillsScreen { showingSidebar = false }
            }
            .frame(width: sidebarFillsScreen ? nil : sidebarWidth)
            .padding(EdgeInsets(top: safeArea.top, leading: safeArea.left, bottom: 0, trailing: safeArea.right))
            .disabled(isSwipingSidebar)   // the finger lifting mustn't choose an entry
            .simultaneousGesture(DragGesture(minimumDistance: 30)
                .updating($isSwipingSidebar) { drag, isSwiping, _ in
                    isSwiping = abs(drag.translation.width) > abs(drag.translation.height)
                }
                .onEnded { drag in
                    if drag.translation.width < -max(60, abs(drag.translation.height)) { showingSidebar = false }
                })

            if !sidebarFillsScreen {
                Divider()
                    .overlay {
                        Color.clear
                            .frame(width: 20)
                            .contentShape(.rect)
                            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                                sidebarWidth = min(max(drag.location.x, 180), 420)
                            })
                    }
            }
        }
        .background(sidebarFillsScreen ? AnyShapeStyle(.background) : AnyShapeStyle(.ultraThinMaterial),
                    ignoresSafeAreaEdges: .all)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ignoresSafeArea(.container, edges: [.top, .horizontal])
    }
}
#endif
