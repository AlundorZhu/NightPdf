//
//  TextSelectionTests+iOS.swift
//  NightPdfTests
//

#if os(iOS)
import Testing
import UIKit
@testable import NightPdf

/// The iOS text selection (`TextSelectionView`, the system's
/// `UITextInteraction` on top) in a document view in a real window: words
/// under a point, positions across pages, rectangles through zooms, Copy,
/// taps, the paged layout and the pointer.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct TextSelectionTests {
    typealias Host = DocumentViewTests.Host

    /// The quad of a word on a page of the sample, from a separate copy of
    /// the document (so the view's own document needn't load the text).
    static func quad(of word: String, page: Int) async throws -> (quad: Quad, range: NSRange) {
        let reference = try HayroDocument(data: TestPDF.sample())
        let text = try await reference.text(onPage: page, lane: .interactive)
        let range = text.string.range(of: word)
        #expect(range.location != NSNotFound)
        return (try #require(text.quads(for: range).first), range)
    }

    static func range(page: Int, _ range: NSRange) -> PageTextRange {
        PageTextRange(PageTextPosition(page: page, offset: range.location),
                      PageTextPosition(page: page, offset: NSMaxRange(range)))
    }

    static func selectionView(_ host: Host) throws -> TextSelectionView {
        try #require(host.view.ios.selectionView)
    }

    // MARK: - Words and positions

    @Test func aPressSelectsTheWordUnderItLoadingThePageIfNeeded() async throws {
        let (quad, _) = try await Self.quad(of: "consectetuer", page: 1)
        let host = try Host()
        let view = host.view
        view.go(toPage: 1, addsToHistory: false)
        host.layout()
        let selection = try Self.selectionView(host)
        #expect(selection.superview === view.ios.scrollView && selection.frame == view.ios.scrollView.contentView.frame)
        // In the right half of the word's last letter: still that word.
        let inWord = try host.viewPoint(CGPoint(x: quad.bounds.maxX - 1, y: quad.bounds.midY), page: 1)
        host.document.trim()
        #expect(host.document.textIfLoaded(onPage: 1) == nil, "the press comes before the prefetch")
        let word = try #require(selection.characterRange(at: selection.convert(inWord, from: view)))
        #expect(selection.text(in: word) == "consectetuer")
        #expect(host.document.textIfLoaded(onPage: 1) != nil)

        // Far into the margin: the nearest text, never nothing.
        let margin = try host.viewPoint(CGPoint(x: 5, y: quad.bounds.midY), page: 1)
        let nearest = try #require(selection.closestPosition(to: selection.convert(margin, from: view)) as? PageTextPosition)
        #expect(nearest.page == 1)
    }

    @Test func positionsWalkAcrossPagesWithOneLineBreakBetween() async throws {
        let host = try Host()
        let selection = try Self.selectionView(host)
        let first = try await host.document.text(onPage: 0, lane: .interactive)
        let second = try await host.document.text(onPage: 1, lane: .interactive)
        let end0 = PageTextPosition(page: 0, offset: first.string.length)
        let start1 = PageTextPosition(page: 1, offset: 0)
        #expect(selection.offset(from: end0, to: start1) == 1)
        #expect(selection.offset(from: start1, to: end0) == -1)
        #expect(selection.position(from: end0, offset: 1) as? PageTextPosition == start1)
        #expect(selection.position(from: start1, offset: -3) as? PageTextPosition
                == PageTextPosition(page: 0, offset: first.string.length - 2))
        #expect(selection.compare(end0, to: start1) == .orderedAscending)
        #expect(selection.position(from: selection.beginningOfDocument, offset: -1) == nil)

        let from = PageTextPosition(page: 0, offset: first.string.length - 5)
        let to = PageTextPosition(page: 1, offset: 5)
        let range = try #require(selection.textRange(from: to, to: from) as? PageTextRange, "either order")
        #expect(range.from == from && range.to == to)
        let expected = first.string.substring(from: first.string.length - 5) + "\n" + second.string.substring(to: 5)
        #expect(selection.text(in: range) == expected)
        #expect(selection.offset(from: from, to: to) == 11)
        #expect((selection.tokenizer as? UITextInputStringTokenizer) != nil)
    }

    // MARK: - Geometry

    @Test func selectionRectsLieOnTheTextAndFollowTheZoom() async throws {
        let host = try Host()
        let view = host.view
        view.go(toPage: 1, addsToHistory: false)
        host.layout()
        let selection = try Self.selectionView(host)
        let text = try await host.document.text(onPage: 1, lane: .interactive)
        let word = text.string.range(of: "consectetuer")
        selection.setSelection(Self.range(page: 1, word))
        #expect(view.selectedText == "consectetuer")

        func check(_ tolerance: CGFloat) throws {
            let rects = selection.selectionRects(for: try #require(selection.selectedRange))
            #expect(rects.count == 1 && rects[0].containsStart && rects[0].containsEnd && !rects[0].isVertical)
            let quad = try #require(text.quads(for: word).first)
            let topLeft = try host.viewPoint(CGPoint(x: quad.bounds.minX, y: quad.bounds.maxY), page: 1)
            let bottomRight = try host.viewPoint(CGPoint(x: quad.bounds.maxX, y: quad.bounds.minY), page: 1)
            let shown = selection.convert(rects[0].rect, to: view)
            #expect(abs(shown.minX - topLeft.x) < tolerance && abs(shown.minY - topLeft.y) < tolerance,
                    "\(shown) vs \(topLeft)")
            #expect(abs(shown.maxX - bottomRight.x) < tolerance && abs(shown.maxY - bottomRight.y) < tolerance)
        }
        try check(0.5)
        // A tap there is the selection's (its menu), not the page's.
        let quad = try #require(text.quads(for: word).first)
        let onWord = try host.viewPoint(CGPoint(x: quad.bounds.midX, y: quad.bounds.midY), page: 1)
        #expect(selection.selectionContains(selection.convert(onWord, from: view)))
        let margin = try host.viewPoint(CGPoint(x: 600, y: quad.bounds.midY), page: 1)
        #expect(!selection.selectionContains(selection.convert(margin, from: view)))
        let fitWidth = selection.selectionRects(for: try #require(selection.selectedRange))[0].rect.width

        // An animated zoom hides the selection, then puts it back over the zoomed pages.
        view.platformSetZoom(2 * view.zoom, centeredAt: nil, animated: true)
        #expect(selection.isHidden, "hidden while the zoom runs")
        for _ in 0..<400 where selection.isHidden || view.platformIsAnimatingZoom {
            await DocumentViewTests.wait(0.05)
        }
        #expect(!selection.isHidden)
        #expect(selection.frame == view.ios.scrollView.contentView.frame)
        try check(0.5)
        let zoomedWidth = selection.selectionRects(for: try #require(selection.selectedRange))[0].rect.width
        #expect(abs(zoomedWidth - 2 * fitWidth) < 0.5, "\(zoomedWidth) vs 2 × \(fitWidth)")
        #expect(view.selectedText == "consectetuer", "a zoom keeps the selection")

        // Lines: one rectangle each, the first with the start, the last with the end.
        let lines = NSRange(location: word.location, length: 200)
        selection.setSelection(Self.range(page: 1, lines))
        let rects = selection.selectionRects(for: try #require(selection.selectedRange))
        #expect(rects.count == text.quads(for: lines).count && rects.count > 1)
        #expect(rects.first?.containsStart == true && rects.first?.containsEnd == false)
        #expect(rects.last?.containsEnd == true && rects.last?.containsStart == false)
        let caret = selection.caretRect(for: PageTextPosition(page: 1, offset: word.location))
        #expect(abs(caret.midX - rects[0].rect.minX) < 1.5 && caret.height > 4)
    }

    /// On dark pages the selection also gets a band of its own on the page,
    /// under the system's faint highlight; light pages have only the system's.
    @Test func darkPagesGetABandUnderTheSelection() async throws {
        let host = try Host(before: { $0.invertsPages = true })
        let view = host.view
        let selection = try Self.selectionView(host)
        let text = try await host.document.text(onPage: 0, lane: .interactive)
        let layer = try #require(view.livePageLayers[0])
        selection.setSelection(Self.range(page: 0, NSRange(location: 0, length: 8)))
        let band = try #require(layer.selection.path?.boundingBoxOfPath)
        let quad = try #require(text.quads(for: NSRange(location: 0, length: 8)).first)
        #expect(!band.isEmpty && band.insetBy(dx: -1, dy: -1).contains(quad.bounds.applying(host.document.pages[0].toDisplay)))
        #expect(layer.selection.fillColor == PageLayer.nightSelectionColor)

        view.invertsPages = false
        #expect(layer.selection.fillColor == nil, "light pages: the system's highlight alone")
        view.clearSelection()
        #expect(layer.selection.path == nil || layer.selection.path?.isEmpty == true)
    }

    // MARK: - Copy and the edit menu

    @Test func copyWritesTheSelection() async throws {
        let pasteboard = try #require(UIPasteboard(name: UIPasteboard.Name("NightPdfTests.selection"), create: true))
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let host = try Host()
        let selection = try Self.selectionView(host)
        selection.pasteboard = pasteboard
        let first = try await host.document.text(onPage: 0, lane: .interactive)
        _ = try await host.document.text(onPage: 1, lane: .interactive)
        let across = PageTextRange(PageTextPosition(page: 0, offset: first.string.length - 4),
                                   PageTextPosition(page: 1, offset: 3))
        selection.setSelection(across)
        #expect(selection.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
        #expect(!selection.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
        #expect(!selection.canPerformAction(#selector(UIResponderStandardEditActions.selectAll(_:)), withSender: nil))
        selection.copy(nil)
        #expect(pasteboard.string == selection.text(in: across))
        #expect(pasteboard.string?.contains("\n") == true, "pages joined by a line break")

        // The system's Look Up and Share are kept; without them, ours are added.
        let system = [UIMenu(options: .displayInline, children: [UICommand(title: "Copy", action: #selector(UIResponderStandardEditActions.copy(_:)))]),
                      UIMenu(title: "", identifier: .lookup, children: []), UIMenu(title: "", identifier: .share, children: [])]
        #expect(selection.editMenu(for: across, suggestedActions: system)?.children.count == 3)
        let added = selection.editMenu(for: across, suggestedActions: [])?.children.compactMap { ($0 as? UIAction)?.title }
        #expect(added == ["Look Up", "Share…"])
    }

    // MARK: - Responder, taps, layouts

    @Test func selectingBringsUpNoKeyboardAndATapOnlyClearsIt() async throws {
        let host = try Host()
        let view = host.view
        let selection = try Self.selectionView(host)
        var backgroundTaps = 0
        view.onBackgroundTap = { backgroundTaps += 1 }
        #expect(selection.accessibilityElementsHidden && !selection.isAccessibilityElement)
        #expect(!selection.isEditable && selection.inputView == nil)
        #expect(selection.inputAssistantItem.leadingBarButtonGroups.isEmpty
                && selection.inputAssistantItem.trailingBarButtonGroups.isEmpty)
        #expect(view.ios.singleTap.state == .possible)

        let text = try await host.document.text(onPage: 0, lane: .interactive)
        selection.setSelection(Self.range(page: 0, NSRange(location: 0, length: 8)))
        #expect(selection.becomeFirstResponder())
        #expect(selection.isFirstResponder)
        #expect(view.selectedText == text.string.substring(with: NSRange(location: 0, length: 8)))

        let margin = try host.viewPoint(CGPoint(x: 600, y: 400), page: 0)
        view.handleTap(at: margin)
        #expect(view.selectedText == nil && !selection.isFirstResponder)
        #expect(backgroundTaps == 0, "the tap only cleared the selection")
        view.handleTap(at: margin)
        #expect(backgroundTaps == 1)

        // A layout switch drops the selection with the text it was in.
        selection.setSelection(Self.range(page: 0, NSRange(location: 0, length: 8)))
        view.layoutMode = .paged
        host.layout()
        #expect(view.selectedText == nil)
    }

    @Test func pagedLayoutSelectsOnThePageShown() async throws {
        let host = try Host(mode: .paged)
        let view = host.view
        let selection = try Self.selectionView(host)
        let cell = try #require(view.ios.pager?.cell(showing: 0))
        #expect(selection.superview === cell && selection.frame == cell.contentView.frame)
        let (quad, _) = try await Self.quad(of: "Contents", page: 0)
        let point = try host.viewPoint(CGPoint(x: quad.bounds.midX, y: quad.bounds.midY), page: 0)
        let word = try #require(selection.characterRange(at: selection.convert(point, from: view)))
        #expect(selection.text(in: word) == "Contents")
        selection.setSelection(word as? PageTextRange)

        view.go(toPage: 3, addsToHistory: false)
        host.layout()
        #expect(view.selectedText == nil, "a page turn drops the selection")
        let next = try #require(view.ios.pager?.cell(showing: 3))
        #expect(selection.superview === next && selection.frame == next.contentView.frame)
        #expect(selection.selectionRects(for: try #require(word as? PageTextRange)).isEmpty,
                "a page not shown has no rectangles")
    }

    // MARK: - Pointer

    @Test func thePointerShowsABeamOverTextAndTheLinkOverLinks() async throws {
        let host = try Host()
        let view = host.view
        let text = try await host.document.text(onPage: 0, lane: .interactive)
        let figures = try #require(text.quads(for: text.string.range(of: "Figures")).first)
        let linkPoint = try host.viewPoint(CGPoint(x: figures.bounds.midX, y: figures.bounds.midY), page: 0)
        let link = try #require(view.pointerTarget(at: linkPoint))
        #expect(link.id.hasPrefix("link.0.") && link.rect.contains(linkPoint))

        let title = try #require(text.quads(for: text.string.range(of: "Contents")).first)
        let textPoint = try host.viewPoint(CGPoint(x: title.bounds.midX, y: title.bounds.midY), page: 0)
        let line = try #require(view.pointerTarget(at: textPoint))
        #expect(line.id.hasPrefix("line.0.") && line.rect.contains(textPoint))
        #expect(abs(line.rect.height - title.bounds.height * view.zoom) < 1, "a beam as tall as the line")

        let margin = try host.viewPoint(CGPoint(x: 600, y: 400), page: 0)
        #expect(view.pointerTarget(at: margin) == nil)
    }
}
#endif
