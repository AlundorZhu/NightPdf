//
//  ReaderCommands.swift
//  NightPdf
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

/// What the menu bar's commands do in the focused document window. The reader
/// publishes it with `focusedSceneValue`, since its search and Go to Page
/// state live in the view.
struct ReaderActions {
    var find: () -> Void
    /// Nil when there are no matches to step through.
    var findNext: (() -> Void)?
    var findPrevious: (() -> Void)?
    var goToPage: () -> Void
    var zoomIn: () -> Void
    var zoomOut: () -> Void
    var actualSize: () -> Void
    var zoomToFit: () -> Void
    /// Nil when there's no jump to go back from.
    var goBack: (() -> Void)?

    /// The menu bar keeps the last window's actions after it closes, so they
    /// hold the reader and its search weakly. `find` and `goToPage` set the
    /// view's state, and on the Mac must not hold the view.
    @MainActor init(model: ReaderModel, search: DocumentSearch, find: @escaping () -> Void,
                    goToPage: @escaping () -> Void) {
        let canStep = search.isActive && search.count > 0
        self.find = find
        findNext = canStep ? { [weak search] in search?.next() } : nil
        findPrevious = canStep ? { [weak search] in search?.previous() } : nil
        self.goToPage = goToPage
        zoomIn = { [weak model] in model?.view?.zoomIn() }
        zoomOut = { [weak model] in model?.view?.zoomOut() }
        actualSize = { [weak model] in model?.view?.zoomToActualSize() }
        zoomToFit = { [weak model] in model?.view?.zoomToFit() }
        goBack = model.returnStack.isEmpty ? nil : { [weak model] in withAnimation { model?.returnToPrevious() } }
    }
}

extension FocusedValues {
    @Entry var readerActions: ReaderActions?
}

/// The reader's menu bar items: Find, Go to Page, Back, zoom and the display
/// settings. They show on iPad with a hardware keyboard too.
struct ReaderCommands: Commands {
    @FocusedValue(\.readerActions) private var actions

    #if os(macOS)
    private static let findPlacement = CommandGroupPlacement.toolbar
    #else
    /// In place of the text Find submenu, which searches a text view, not the document.
    private static let findPlacement = CommandGroupPlacement.textEditing
    #endif

    var body: some Commands {
        #if os(macOS)
        // In place of New, which a viewer can't do.
        CommandGroup(replacing: .newItem) {
            Button("Open…") { NSDocumentController.shared.openDocument(nil) }
                .keyboardShortcut("o")
        }

        // In place of Save, Duplicate, Rename, Move To and Revert, which share a
        // group with Close. A viewer has nothing to save, and a duplicate is an
        // unsaved document that asks to be saved on close.
        CommandGroup(replacing: .saveItem) {
            Button("Close") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w")
            Button("Close All") {
                NSDocumentController.shared.closeAllDocuments(withDelegate: nil, didCloseAllSelector: nil, contextInfo: nil)
            }
            .keyboardShortcut("w", modifiers: [.command, .option])
        }

        // No Edit menu: a viewer has nothing to edit. Find is in the View menu.
        CommandGroup(replacing: .undoRedo) {}
        CommandGroup(replacing: .pasteboard) {}
        CommandGroup(replacing: .textEditing) {}
        #endif

        CommandGroup(replacing: Self.findPlacement) {
            Button("Find…") { actions?.find() }
                .menuShortcut("f")
                .disabled(actions == nil)
            Button("Find Next") { actions?.findNext?() }
                .menuShortcut("g")
                .disabled(actions?.findNext == nil)
            Button("Find Previous") { actions?.findPrevious?() }
                .menuShortcut("g", modifiers: [.command, .shift])
                .disabled(actions?.findPrevious == nil)
        }

        CommandGroup(after: .toolbar) {
            Section {
                Button("Zoom In") { actions?.zoomIn() }
                    .keyboardShortcut("+")
                Button("Zoom Out") { actions?.zoomOut() }
                    .keyboardShortcut("-")
                Button("Actual Size") { actions?.actualSize() }
                    .keyboardShortcut("0")
                Button("Zoom to Fit") { actions?.zoomToFit() }
                    .keyboardShortcut("9")
            }
            .disabled(actions == nil)
            DisplaySettingsButtons()
        }

        CommandMenu("Go") {
            Button("Back") { actions?.goBack?() }
                .keyboardShortcut("[")
                .disabled(actions?.goBack == nil)
            Button("Go to Page…") { actions?.goToPage() }
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled(actions == nil)
        }
    }
}

private extension View {
    /// A shortcut the menu bar owns on the Mac. On iPhone and iPad the bar
    /// buttons keep it, so it isn't claimed twice.
    func menuShortcut(_ key: KeyEquivalent, modifiers: EventModifiers = .command) -> some View {
        #if os(macOS)
        keyboardShortcut(key, modifiers: modifiers)
        #else
        self
        #endif
    }
}

/// Switches the layout and the page color, each named for what it changes to:
/// for the Mac's toolbar, the View menu, and the More menu on iPhone and iPad.
struct DisplaySettingsButtons: View {
    private var display = DisplaySettings()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let layout = display.layout == .horizontal ? PageLayout.continuous : .horizontal
        Button(layout.title, systemImage: layout.systemImage) { display.layout = layout }
            .help(layout.title)
            .accessibilityIdentifier("reader.layout")
        let darkens = !display.appearance.invertsPages(in: colorScheme)
        Button(darkens ? "Dark Pages" : "Light Pages", systemImage: darkens ? "moon" : "sun.max") {
            // Back to following the system when it already has that color.
            display.appearance = darkens == (colorScheme == .dark) ? .automatic : darkens ? .dark : .light
        }
        .help(darkens ? "Dark Pages" : "Light Pages")
        .accessibilityIdentifier("reader.appearance")
    }
}

extension View {
    /// Asks for a page number and goes there: an alert on the Mac, a small
    /// sheet on iPhone and iPad (see `GoToPageSheet`).
    func goToPageAlert(isPresented: Binding<Bool>, model: ReaderModel) -> some View {
        #if os(iOS)
        sheet(isPresented: isPresented) {
            GoToPageSheet(model: model)
        }
        #else
        modifier(GoToPageAlert(model: model, isPresented: isPresented))
        #endif
    }

    /// Keeps a number field's text to digits, as there may be no number pad
    /// to limit what's typed. Put back into the state, so the field shows
    /// the change.
    fileprivate func digitsOnly(_ text: Binding<String>) -> some View {
        onChange(of: text.wrappedValue) { _, typed in
            let digits = typed.filter { $0.isASCII && $0.isNumber }
            if digits != typed { text.wrappedValue = digits }
        }
    }
}

private extension ReaderModel {
    /// The page whose number was typed, if the document has it.
    func pageIndex(entered text: String) -> Int? {
        Int(text).flatMap { (0..<pageCount).contains($0 - 1) ? $0 - 1 : nil }
    }
}

#if os(iOS)
/// Go to Page on iPhone and iPad. Not an alert: with a hardware keyboard,
/// the tap on an alert's Go brings the on-screen keyboard back while the
/// alert's field gives it up, and UIKit throws there (after a touch on the
/// page). A sheet's field takes and gives up the keyboard like the search
/// field. The iPad's number pad is a popover over the sheet that takes the
/// first touch outside it, so Go and Cancel took two: there the field asks
/// for the keyboard's numbers and keeps only the digits typed.
private struct GoToPageSheet: View {
    let model: ReaderModel

    @Environment(\.dismiss) private var dismiss
    @State private var pageText = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .accessibilityIdentifier("goToPage.cancel")
                Spacer()
                Button("Go", action: goToEnteredPage)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.pageIndex(entered: pageText) == nil)
                    .accessibilityIdentifier("goToPage.go")
            }
            .overlay {
                Text("Go to Page")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField("Page", text: $pageText)
                    .keyboardType(onPad ? .numbersAndPunctuation : .numberPad)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFocused)
                    .submitLabel(.go)
                    .onSubmit(goToEnteredPage)
                    .accessibilityIdentifier("goToPage.field")
                Text("Enter a page number between 1 and \(model.pageCount).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("goToPage.hint")
            }
        }
        .padding(20)
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents(onPad ? [.large] : [.medium])
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .onAppear { isFocused = true }
        .digitsOnly($pageText)
    }

    /// On the iPad the sheet is a form as tall as what it shows (a medium
    /// detent cuts it to half that) and there's no number pad.
    private var onPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func goToEnteredPage() {
        guard let index = model.pageIndex(entered: pageText) else { return }
        dismiss()
        model.go(toPage: index)
    }
}
#else
private struct GoToPageAlert: ViewModifier {
    let model: ReaderModel
    @Binding var isPresented: Bool

    @State private var pageText = ""

    func body(content: Content) -> some View {
        content
            .alert("Go to Page", isPresented: $isPresented) {
                TextField("Page", text: $pageText)
                Button("Go") {
                    if let index = model.pageIndex(entered: pageText) { model.go(toPage: index) }
                }
                .disabled(model.pageIndex(entered: pageText) == nil)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter a page number between 1 and \(model.pageCount).")
            }
            .digitsOnly($pageText)
            // Cleared on the way out, so the field is empty the next time.
            .onChange(of: isPresented) { _, isPresented in
                if !isPresented { pageText = "" }
            }
    }
}
#endif
