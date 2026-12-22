//
//  SearchBar+iOS.swift
//  NightPdf
//

#if os(iOS)
import SwiftUI

/// Takes the page number's place while searching. Return searches and puts
/// the keyboard away so the matches can be read; tap the field to refine.
/// In one row where there's room for the field beside the buttons, as on
/// iPad; otherwise the field gets a row of its own above them, so the
/// query and the match count always fit.
struct SearchBar: View {
    @Bindable var search: DocumentSearch
    let isFocused: FocusState<Bool>.Binding
    /// The room there is, known before search starts: the field isn't made
    /// again a moment later (on an iPad, without the keyboard).
    let width: CGFloat
    let showResults: () -> Void

    @ScaledMetric(relativeTo: .body) private var fieldMinimumWidth = 96.0
    @ScaledMetric(relativeTo: .body) private var oneRowWidth = 560.0

    var body: some View {
        let done = button("Done", "checkmark", id: "done") {
            isFocused.wrappedValue = false
            withAnimation(.snappy) { search.end() }
        }
        .keyboardShortcut(.cancelAction)
        .glassEffect(.regular.interactive(), in: .circle)

        let steps = HStack(spacing: 0) {
            button("Previous Match", "chevron.up", id: "previous", isNarrow: true, action: search.previous)
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!search.canStepBack)
            button("Next Match", "chevron.down", id: "next", isNarrow: true, action: search.next)
                .keyboardShortcut("g")
                .disabled(!search.canStepForward)
        }
        .padding(.horizontal, 2)
        .glassEffect(.regular.interactive(), in: .capsule)

        let results = button("All Results", "list.bullet", id: "results") {
            isFocused.wrappedValue = false
            showResults()
        }
        .disabled(search.count == 0)
        .glassEffect(.regular.interactive(), in: .circle)

        GlassEffectContainer(spacing: 10) {
            if width >= oneRowWidth {
                HStack(spacing: 10) {
                    done
                    field
                    steps
                    results
                }
            } else {
                VStack(spacing: 10) {
                    field
                    HStack(spacing: 10) {
                        done
                        Spacer(minLength: 0)
                        steps
                        Spacer(minLength: 0)
                        results
                    }
                }
            }
        }
        // Once, as search starts: the field is made again when the bar goes
        // from two rows to one, which mustn't bring the keyboard back.
        .onAppear { isFocused.wrappedValue = true }
    }

    private func button(_ title: String, _ systemImage: String, id: String, isNarrow: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .barItem(isNarrow: isNarrow)
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier("search.\(id)")
        .accessibilityShowsLargeContentViewer()
    }

    /// The query, then the match count once searched, and a clear button
    /// whenever there's a query. The field never gets narrower than
    /// `fieldMinimumWidth`; a long count wraps instead.
    private var field: some View {
        HStack(spacing: 6) {
            TextField("Search", text: $search.query)
                .accessibilityIdentifier("search.field")
                .focused(isFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit {
                    search.submit()
                    isFocused.wrappedValue = false
                }
                .frame(minWidth: fieldMinimumWidth)
                .barItem()
            if !isFocused.wrappedValue {
                SearchStatus(search: search)
                    .font(.subheadline)
                    // Wraps after "of" rather than squeeze the query.
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
            }
            // Shown while the field isn't being edited too: a tap that ends
            // the editing first must still find the button there.
            if !search.query.isEmpty {
                button("Clear Search", "xmark.circle.fill", id: "clear", isNarrow: true) {
                    search.clearQuery()
                    isFocused.wrappedValue = true
                }
                .foregroundStyle(.secondary)
            }
        }
        .font(.body)
        .padding(.leading, 16)
        .padding(.trailing, search.query.isEmpty ? 16 : 2)
        // Tinted with the background: through clear glass, the page's text
        // shows behind the query and the count and takes their contrast.
        .glassEffect(.regular.tint(Color(.systemBackground).opacity(0.6)).interactive(), in: .capsule)
    }
}

/// The size every item in the floating bars has, or more: room for a glyph
/// plus a margin, so the bars grow more slowly than the text. All of it
/// takes taps: plain buttons only take them on what they draw, and others
/// would fall through to the page.
private struct BarItem: ViewModifier {
    let isNarrow: Bool

    @ScaledMetric(relativeTo: .body) private var glyphSide = 28.0

    func body(content: Content) -> some View {
        let side = glyphSide + 20
        content
            .frame(minWidth: isNarrow ? max(44, side - 8) : side, minHeight: side)
            .contentShape(.rect)
    }
}

extension View {
    func barItem(isNarrow: Bool = false) -> some View {
        modifier(BarItem(isNarrow: isNarrow))
    }
}
#endif
