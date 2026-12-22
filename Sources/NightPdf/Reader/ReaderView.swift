//
//  ReaderView.swift
//  NightPdf
//

import os
import SwiftUI

struct ReaderView: View {
    let data: Data
    let fileURL: URL?

    @State private var model: ReaderModel?
    /// Identifies the contents `model` was built from.
    @State private var loadedContents: ContentsFingerprint?
    /// Opening the contents DocumentGroup handed over, off the main actor.
    @State private var opening: Task<Void, Never>?

    var body: some View {
        Group {
            if let model {
                if let search = model.search {
                    DocumentReader(model: model, search: search)
                        // A new document starts with fresh views and closed sheets.
                        .id(ObjectIdentifier(model))
                } else {
                    ContentUnavailableView(
                        "Can’t Open PDF",
                        systemImage: "exclamationmark.triangle",
                        description: Text("The file may be damaged, password protected, or not a valid PDF.")
                    )
                }
            } else {
                Color.clear
            }
        }
        // DocumentGroup hands over new data when it hears of a change on disk
        // (iCloud, another app saving); reopen it at the same place.
        .onChange(of: ContentsFingerprint(data), initial: true) { _, _ in
            load(data)
        }
        // It doesn't hear of a file rewritten by a tool, like a LaTeX build,
        // so watch the file as well. The file is read and opened off the
        // main actor; closing the reader cancels it.
        .task(id: fileURL) {
            guard let fileURL else { return }
            for await _ in FileWatcher.changes(at: fileURL) {
                let pageCount = model?.document?.pageCount ?? 0
                guard let reload = await FileReload.settledContents(of: fileURL, pageCount: pageCount),
                      !Task.isCancelled else { continue }
                let contents = ContentsFingerprint(reload.data)
                guard contents != loadedContents else { continue }
                loadedContents = contents
                opening?.cancel()
                show(reload.data, document: reload.document)
            }
        }
        // Renamed or moved while open.
        .onChange(of: fileURL) { _, url in
            model?.fileDidMove(to: url)
        }
        // Closed: SwiftUI may keep a closed window's views, which then hold
        // no reader. Shown again, the file opens again.
        .onAppear {
            load(data)
        }
        .onDisappear {
            opening?.cancel()
            opening = nil
            model?.close()
            model = nil
            loadedContents = nil
        }
    }

    /// Opens `data` off the main actor and shows it, unless it's what's
    /// already showing.
    private func load(_ data: Data) {
        let contents = ContentsFingerprint(data)
        guard contents != loadedContents else { return }
        loadedContents = contents
        opening?.cancel()
        opening = Task {
            let document = await Self.open(data)
            guard !Task.isCancelled else { return }
            show(data, document: document)
        }
    }

    /// The new reader opens where the old one was, at the same zoom.
    private func show(_ data: Data, document: HayroDocument?) {
        model = model?.reopened(with: data, document: document, fileURL: fileURL)
            ?? ReaderModel(data: data, document: document, fileURL: fileURL)
    }

    /// Damaged, password-protected and empty files all open as nil.
    @concurrent private static func open(_ data: Data) async -> HayroDocument? {
        Signposts.signposter.withIntervalSignpost("Load Document") {
            try? HayroDocument(data: data)
        }
    }
}

/// A cheap stand-in for comparing file contents, which can be large: the size
/// and the bytes at each end. A PDF that's rewritten or appended to changes
/// at the end.
struct ContentsFingerprint: Equatable {
    let count: Int
    let head: Int
    let tail: Int

    init(_ data: Data) {
        let length = 8192
        count = data.count
        head = Self.hash(data.prefix(length))
        tail = Self.hash(data.suffix(length))
    }

    /// `Data`'s own hash only looks at its first few bytes.
    private static func hash(_ data: Data) -> Int {
        var hasher = Hasher()
        data.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }
}

/// Back to where the last jump left from; a long press clears the history.
struct ReturnButton: View {
    let model: ReaderModel
    let destination: PageDestination

    var body: some View {
        Button {
            withAnimation { model.returnToPrevious() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.uturn.backward")
                Text("\(destination.pageIndex + 1)")
                    .monospacedDigit()
            }
        }
        .accessibilityLabel("Back to page \(destination.pageIndex + 1)")
        .accessibilityIdentifier("reader.back")
        .contextMenu {
            Button("Clear History", systemImage: "xmark", role: .destructive) {
                withAnimation { model.clearReturnStack() }
            }
        }
    }
}

#if os(iOS)
/// The reader on iPhone and iPad: the page full screen, with floating bars
/// that a tap hides. The Mac's is in ReaderView+macOS.swift.
struct DocumentReader: View {
    let model: ReaderModel
    @Bindable var search: DocumentSearch

    @AppStorage("pageAppearance") private var appearance = PageAppearance.automatic
    @AppStorage("pageLayout") private var layout = PageLayout.continuous
    @AppStorage("sidebarWidth") private var sidebarWidth = 240.0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dismiss) private var dismiss

    @State private var showingContents = false
    @State private var isSwipingSidebar = false
    @State private var showingGoToPage = false
    @State private var showingResults = false
    @State private var showingKnockSettings = false
    @State private var showsPageIndicator = false
    @FocusState private var searchFieldFocused: Bool
    @State private var bottomBarHeight: CGFloat = 56
    @State private var searchBarHeight: CGFloat = 56
    @State private var searchBarWidth: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        reader
            .overlay(alignment: .top) {
                if !model.isChromeHidden {
                    Divider()
                        .background(Color(.systemBackground), ignoresSafeAreaEdges: .top)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .leading) {
                if sizeClass == .regular && !showingContents {
                    Color.clear
                        .frame(width: 20)
                        .contentShape(.rect)
                        .gesture(DragGesture(minimumDistance: 10).onEnded { drag in
                            guard drag.translation.width > 40 else { return }
                            Signposts.begin("Show Contents")
                            withAnimation { showingContents = true }
                        })
                        .ignoresSafeArea()
                }
            }
            .overlay(alignment: .leading) {
                if showsSidebar {
                    HStack(spacing: 0) {
                        SidebarView(model: model, isPresented: $showingContents, staysOpen: true)
                            .frame(width: sidebarWidth)
                            .padding(.top, (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.statusBarManager?.statusBarFrame.height ?? 24)
                            .ignoresSafeArea(.container, edges: .top)
                            .disabled(isSwipingSidebar)
                            .simultaneousGesture(DragGesture(minimumDistance: 30).onChanged { drag in
                                isSwipingSidebar = abs(drag.translation.width) > abs(drag.translation.height)
                            }.onEnded { drag in
                                isSwipingSidebar = false
                                guard drag.translation.width < -60, abs(drag.translation.height) < abs(drag.translation.width) else { return }
                                withAnimation { showingContents = false }
                            })
                        Divider()
                            .ignoresSafeArea()
                            .overlay {
                                Color.clear
                                    .frame(width: 20)
                                    .contentShape(.rect)
                                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                                        sidebarWidth = min(max(drag.location.x, 180), 420)
                                    })
                            }
                    }
                    .background(.ultraThinMaterial, ignoresSafeAreaEdges: .all)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .ignoresSafeArea(.container, edges: .leading)
                    .transition(.move(edge: .leading))
                }
            }
        .toolbar { toolbar }
        .focusedSceneValue(\.readerActions, actions)
        // (`.statusBarHidden` has no effect under DocumentGroup's navigation controller.)
        .persistentSystemOverlays(model.isChromeHidden ? .hidden : .automatic)
        // With the bars hidden, show the page number for a moment as it changes.
        .task(id: model.currentPageIndex) {
            guard model.isChromeHidden else { return }
            withAnimation(.easeOut(duration: 0.2)) { showsPageIndicator = true }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.4)) { showsPageIndicator = false }
        }
        .sheet(isPresented: Binding(get: { showingContents && sizeClass != .regular },
                                    set: { showingContents = $0 })) {
            SidebarView(model: model, isPresented: $showingContents)
        }
        .sheet(isPresented: $showingResults) {
            SearchResultsView(search: search)
        }
        .sheet(isPresented: $showingKnockSettings) {
            KnockSettingsView(knocks: model.knocks, isRegularWidth: sizeClass == .regular)
        }
        // The settings listen too, so the meter works before knocking is turned on.
        // In the background, or in a window that isn't showing, nothing listens.
        .onChange(of: [model.knocks.isEnabled, showingKnockSettings, model.isSceneActive], initial: true) {
            model.listenForKnocks(model.isSceneActive && (model.knocks.isEnabled || showingKnockSettings))
        }
        .onDisappear {
            model.close()
        }
        .goToPageAlert(isPresented: $showingGoToPage, model: model)
    }

    private var showsSidebar: Bool {
        showingContents && sizeClass == .regular
    }

    private var reader: some View {
        ZStack(alignment: .bottom) {
            ReaderCanvas(model: model, layout: layout, invertsPages: appearance.invertsPages(in: colorScheme),
                         highlights: search.highlights, hidesBars: model.isChromeHidden,
                         bottomObscuredHeight: barsHeight,
                         leadingObscuredWidth: showsSidebar ? sidebarWidth : 0)
                .ignoresSafeArea()

            // ⌘F on a hardware keyboard, also while the bars are hidden or a
            // search is open (it puts the focus back in the field). Hidden
            // views lose their shortcuts; an invisible one keeps it.
            Button("Search", action: startSearch)
                .keyboardShortcut("f")
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                if sizeClass != .regular && !model.isChromeHidden && !search.isActive && (model.isCentreLocked || model.isOffCentre) {
                    recentreButton
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 16)
                        .transition(.opacity)
                }
                if search.isActive {
                    searchBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if !model.isChromeHidden {
                    bottomBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if showsPageIndicator {
                    pageIndicator
                        .transition(.opacity)
                }
            }
        }
        // The search bar's width, known before search starts: the bar picks
        // one row or two from it as it appears, so the field it focuses
        // isn't made again a moment later (on an iPad, without the keyboard).
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { searchBarWidth = $0 }
    }

    /// For the menu bar, on iPad with a hardware keyboard.
    private var actions: ReaderActions {
        let canStep = search.isActive && search.count > 0
        return ReaderActions(
            find: { startSearch() },
            findNext: canStep ? { search.next() } : nil,
            findPrevious: canStep ? { search.previous() } : nil,
            goToPage: { showingGoToPage = true },
            zoomIn: { model.zoomIn() },
            zoomOut: { model.zoomOut() },
            actualSize: { model.zoomToActualSize() },
            zoomToFit: { model.zoomToFit() },
            goBack: model.returnStack.isEmpty ? nil : { withAnimation { model.returnToPrevious() } }
        )
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Back", systemImage: "chevron.backward") { dismiss() }
                .accessibilityIdentifier("reader.close")
        }
        .sharedBackgroundVisibility(.hidden)

        if let destination = model.returnStack.last {
            ToolbarItem(placement: .topBarTrailing) {
                ReturnButton(model: model, destination: destination)
            }
            .sharedBackgroundVisibility(.hidden)
        }

        if sizeClass == .regular {
            if model.isCentreLocked || model.isOffCentre {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(model.isCentreLocked ? "Unlock Page Position" : "Center Page",
                           systemImage: model.isCentreLocked ? "lock.fill" : "arrow.left.and.right") {
                        withAnimation { model.lockCentre(!model.isCentreLocked) }
                    }
                    .accessibilityIdentifier("reader.recentre")
                }
                .sharedBackgroundVisibility(.hidden)
            }

            ToolbarItem(placement: .topBarTrailing) {
                Button("Search", systemImage: "magnifyingglass", action: startSearch)
                    .accessibilityIdentifier("reader.search")
            }
            .sharedBackgroundVisibility(.hidden)
        }

        ToolbarItem(placement: .topBarTrailing) {
            moreMenu
                .accessibilityIdentifier("reader.more")
        }
        .sharedBackgroundVisibility(.hidden)
    }

    private func endSearch() {
        guard search.isActive else { return }
        searchFieldFocused = false
        withAnimation(.snappy) { search.end() }
    }

    private func startSearch() {
        withAnimation(.snappy) {
            model.isChromeHidden = false
            search.begin()
        }
        searchFieldFocused = true
    }

    /// The floating bars' type size grows up to here; the buttons show the
    /// large content viewer past it (a long press with a large text size).
    private static let largestTypeSize = DynamicTypeSize.accessibility1

    /// `value` scaled like body text in the bars, whose type stops growing
    /// at `largestTypeSize`.
    private func scaled(_ value: CGFloat) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(min(typeSize, Self.largestTypeSize)))
        return UIFontMetrics(forTextStyle: .body).scaledValue(for: value, compatibleWith: traits)
    }

    /// The side of a round bar button: room for the glyph plus a margin, so
    /// the buttons grow more slowly than the text.
    private var buttonSide: CGFloat {
        scaled(28) + 20
    }

    /// The query's least room in the search field.
    private var fieldMinimumWidth: CGFloat {
        scaled(96)
    }

    /// The search bar is one row from this width; it is narrower in two.
    private var searchBarOneRowWidth: CGFloat {
        scaled(560)
    }

    /// The previous and next buttons, a little narrower than round ones.
    private var stepButtonWidth: CGFloat {
        max(44, buttonSide - 8)
    }

    /// What the shown bar covers above the safe area, for revealing matches clear of it.
    private var barsHeight: CGFloat {
        search.isActive ? searchBarHeight : model.isChromeHidden ? 0 : bottomBarHeight
    }

    /// The page number while the bars are hidden. VoiceOver users can show
    /// the bars instead.
    private var pageIndicator: some View {
        Text("\(model.currentPageIndex + 1) / \(model.pageCount)")
            .font(.subheadline.monospacedDigit())
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .padding(.bottom, 8)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .dynamicTypeSize(...Self.largestTypeSize)
    }

    /// Floating glass controls. DocumentGroup's viewer doesn't show `.bottomBar` items.
    /// Plain buttons only hit-test their drawn content, so each label sets a
    /// content shape; otherwise taps beside the glyph fall through to the page.
    private var bottomBar: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                if sizeClass != .regular {
                    Button {
                        if !showingContents { Signposts.begin("Show Contents") }
                        withAnimation { showingContents.toggle() }
                    } label: {
                        Image(systemName: "list.bullet")
                            .frame(width: buttonSide, height: buttonSide)
                            .contentShape(.circle)
                    }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Contents")
                    .accessibilityIdentifier("reader.contents")
                    .accessibilityShowsLargeContentViewer()
                }

                Spacer(minLength: 0)

                Button {
                    showingGoToPage = true
                } label: {
                    Text("\(model.currentPageIndex + 1) of \(model.pageCount)")
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 16)
                        .frame(minHeight: buttonSide)
                        .contentShape(.capsule)
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                .accessibilityLabel("Page \(model.currentPageIndex + 1) of \(model.pageCount)")
                .accessibilityHint("Go to a page")
                .accessibilityIdentifier("reader.page")

                Spacer(minLength: 0)

                if sizeClass != .regular {
                    Button(action: startSearch) {
                        Image(systemName: "magnifyingglass")
                            .frame(width: buttonSide, height: buttonSide)
                            .contentShape(.circle)
                    }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Search")
                    .accessibilityIdentifier("reader.search")
                    .accessibilityShowsLargeContentViewer()
                }
            }
        }
        .buttonStyle(.plain)
        .font(.body.weight(.medium))
        .imageScale(.large)
        .foregroundStyle(.primary)
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        .dynamicTypeSize(...Self.largestTypeSize)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomBarHeight = $0 + 4 }
    }

    /// Replaces the bottom bar while searching. Return searches and puts the
    /// keyboard away so the matches can be read; tap the field to refine.
    /// In one row where there's room for the field beside the buttons, as on
    /// iPad; otherwise the field gets a row of its own above them, so the
    /// query and the match count always fit.
    private var searchBar: some View {
        GlassEffectContainer(spacing: 10) {
            if searchBarWidth >= searchBarOneRowWidth {
                HStack(spacing: 10) {
                    doneButton
                    searchField
                    stepButtons
                    resultsButton
                }
            } else {
                VStack(spacing: 10) {
                    searchField
                    HStack(spacing: 10) {
                        doneButton
                        Spacer(minLength: 0)
                        stepButtons
                        Spacer(minLength: 0)
                        resultsButton
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .font(.body.weight(.medium))
        .foregroundStyle(.primary)
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        .dynamicTypeSize(...Self.largestTypeSize)
        // Once, as search starts: the field is made again when the bar goes
        // from two rows to one, which mustn't bring the keyboard back.
        .onAppear { searchFieldFocused = true }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { searchBarHeight = $0 + 4 }
    }

    private var recentreButton: some View {
        Button {
            withAnimation { model.lockCentre(!model.isCentreLocked) }
        } label: {
            Image(systemName: model.isCentreLocked ? "lock.fill" : "arrow.left.and.right")
                .frame(width: buttonSide, height: buttonSide)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .imageScale(.large)
        .foregroundStyle(.primary)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(model.isCentreLocked ? "Unlock Page Position" : "Center Page")
        .accessibilityIdentifier("reader.recentre")
        .dynamicTypeSize(...Self.largestTypeSize)
    }

    private var doneButton: some View {
        Button(action: endSearch) {
            Image(systemName: "checkmark")
                .frame(width: buttonSide, height: buttonSide)
                .contentShape(.circle)
        }
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Done")
        .accessibilityIdentifier("search.done")
        .accessibilityShowsLargeContentViewer()
        .keyboardShortcut(.cancelAction)
    }

    private var stepButtons: some View {
        HStack(spacing: 0) {
            Button(action: search.previous) {
                Image(systemName: "chevron.up")
                    .frame(width: stepButtonWidth, height: buttonSide)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Previous Match")
            .accessibilityIdentifier("search.previous")
            .accessibilityShowsLargeContentViewer()
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(!search.canStepBack)

            Button(action: search.next) {
                Image(systemName: "chevron.down")
                    .frame(width: stepButtonWidth, height: buttonSide)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Next Match")
            .accessibilityIdentifier("search.next")
            .accessibilityShowsLargeContentViewer()
            .keyboardShortcut("g")
            .disabled(!search.canStepForward)
        }
        .padding(.horizontal, 2)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var resultsButton: some View {
        Button {
            searchFieldFocused = false
            showingResults = true
        } label: {
            Image(systemName: "list.bullet")
                .frame(width: buttonSide, height: buttonSide)
                .contentShape(.circle)
        }
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("All Results")
        .accessibilityIdentifier("search.results")
        .accessibilityShowsLargeContentViewer()
        .disabled(search.count == 0)
    }

    /// The query, then the match count once searched, and a clear button
    /// whenever there's a query. The field never gets narrower than
    /// `fieldMinimumWidth`; a long count wraps instead.
    private var searchField: some View {
        HStack(spacing: 6) {
            TextField("Search", text: $search.query)
                .accessibilityIdentifier("search.field")
                .focused($searchFieldFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit {
                    search.submit()
                    searchFieldFocused = false
                }
                .frame(minWidth: fieldMinimumWidth, minHeight: buttonSide)
            if !searchFieldFocused {
                searchStatus
                    .layoutPriority(1)
            }
            // Shown while the field isn't being edited too: a tap that ends
            // the editing first must still find the button there.
            if !search.query.isEmpty {
                Button {
                    search.clearQuery()
                    searchFieldFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: buttonSide)
                        .contentShape(.rect)
                }
                .accessibilityLabel("Clear Search")
                .accessibilityIdentifier("search.clear")
            }
        }
        .font(.body)
        .padding(.leading, 16)
        .padding(.trailing, search.query.isEmpty ? 16 : 2)
        // Tinted with the background: through clear glass, the page's text
        // shows behind the query and the count and takes their contrast.
        .glassEffect(.regular.tint(Color(.systemBackground).opacity(0.6)).interactive(), in: .capsule)
    }

    @ViewBuilder
    private var searchStatus: some View {
        let isCurrent = search.isQueryCurrent
        if isCurrent && search.isFinding && search.count == 0 {
            ProgressView()
        } else if isCurrent && !search.searchedQuery.isEmpty {
            Group {
                // The label is the text shown, which the field before it
                // explains: one that says more reads as clipped text.
                if let status = search.statusText {
                    Text(status)
                } else if !search.isFinding {
                    Text("No matches")
                }
            }
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(.primary)
            // Wraps after "of" rather than squeeze the query.
            .lineLimit(2)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("search.status")
        }
    }

    private var moreMenu: some View {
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
    }
}
#endif
