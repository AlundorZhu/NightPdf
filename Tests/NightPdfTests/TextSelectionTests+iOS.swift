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
/// under a point, positions across pages, rectangles through zooms, Copy and
/// the copy permission, taps, the paged layout, the pointer, and how long a
/// page's text keeps a press waiting while the pages render.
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

    @Test func copyWritesTheSelectionIfTheDocumentAllowsIt() async throws {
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

        // A document that forbids copying: no Copy, no Share, the pasteboard untouched.
        pasteboard.string = "before"
        let noCopy = try HayroDocument(data: TestPDF.encrypted(user: nil, owner: "owner", allowsCopying: false))
        let locked = try Host(document: noCopy)
        let lockedSelection = try Self.selectionView(locked)
        lockedSelection.pasteboard = pasteboard
        let text = try await noCopy.text(onPage: 0, lane: .interactive)
        lockedSelection.setSelection(Self.range(page: 0, NSRange(location: 0, length: min(5, text.string.length))))
        #expect(locked.view.selectedText != nil, "selecting still works")
        #expect(!lockedSelection.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
        #expect(!lockedSelection.canPerformAction(NSSelectorFromString("share:"), withSender: nil))
        lockedSelection.copy(nil)
        #expect(pasteboard.string == "before")
        let lockedMenu = lockedSelection.editMenu(for: try #require(lockedSelection.selectedRange), suggestedActions: [])
        #expect(lockedMenu?.children.compactMap { ($0 as? UIAction)?.title } == ["Look Up"])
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
        view.layoutMode = .twoUp
        host.layout()
        #expect(view.selectedText == nil)
    }

    /// A hardware keyboard's shortcuts (the reader's ⌘F) need a first
    /// responder in the reader: the view takes the keyboard in every layout,
    /// never from a text field or the selection, and takes it back after.
    @Test func theViewTakesTheKeyboardInEveryLayoutButNotFromAField() async throws {
        for mode in [PageLayout.continuous, .twoUp, .paged] {
            let host = try Host(mode: mode)
            host.window.makeKey()
            let view = host.view
            #expect(view.isFirstResponder, "\(mode): once in a window")

            let field = UITextField(frame: CGRect(x: 20, y: 100, width: 200, height: 40))
            host.controller.view.addSubview(field)
            #expect(field.becomeFirstResponder())
            view.layoutMode = mode == .paged ? .continuous : .paged
            host.layout()
            view.layoutMode = mode
            host.layout()
            #expect(field.isFirstResponder, "\(mode): a layout change leaves the field alone")
            field.resignFirstResponder()
            await DocumentViewTests.wait(0.1)
            #expect(view.isFirstResponder, "\(mode): back once the field lets go")

            let page = view.layoutPages.lowerBound
            _ = try await host.document.text(onPage: page, lane: .interactive)
            let selection = try Self.selectionView(host)
            selection.setSelection(Self.range(page: page, NSRange(location: 0, length: 8)))
            #expect(selection.becomeFirstResponder())
            #expect(!view.isFirstResponder)
            selection.clearSelection()
            #expect(view.isFirstResponder, "\(mode): back once the selection goes")

            view.layoutMode = mode == .paged ? .continuous : .paged
            host.layout()
            #expect(view.isFirstResponder, "\(mode): kept through a layout change")
        }
    }

    /// What is presented over the reader (a sheet's list) keeps the keyboard
    /// through the reader's layout changes and clearing its selection.
    @Test func aSheetOverTheReaderKeepsTheKeyboard() async throws {
        let host = try Host(mode: .continuous)
        host.window.makeKey()
        let view = host.view
        #expect(view.isFirstResponder)
        let sheet = UIViewController()
        let list = KeyboardHolder(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        sheet.view.addSubview(list)
        host.controller.present(sheet, animated: false)
        await DocumentViewTests.wait(0.1)
        #expect(list.becomeFirstResponder())
        for mode in [PageLayout.paged, .twoUp, .continuous] {
            view.layoutMode = mode
            host.layout()
        }
        view.clearSelection()
        #expect(list.isFirstResponder)
        sheet.dismiss(animated: false)
    }

    final class KeyboardHolder: UIView {
        override var canBecomeFirstResponder: Bool { true }
    }

    /// A system text field presented over the reader (here an alert's),
    /// after a selection made and cleared: while it takes the keyboard and
    /// gives it up, no view of the reader's holds the keyboard with an input
    /// view of its own (the system installs a responder's input view as the
    /// keyboard comes and goes), and the view takes the keyboard back only
    /// once the presentation has gone.
    @Test func anAlertsFieldGetsTheKeyboardWithNothingOfOursInTheWay() async throws {
        for mode in [PageLayout.continuous, .twoUp, .paged] {
            let host = try Host(mode: mode)
            host.window.makeKey()
            let view = host.view
            let selection = try Self.selectionView(host)
            let page = view.layoutPages.lowerBound
            _ = try await host.document.text(onPage: page, lane: .interactive)
            selection.setSelection(Self.range(page: page, NSRange(location: 0, length: 8)))
            #expect(selection.becomeFirstResponder())
            #expect(!selection.isEditable && selection.inputView == nil, "\(mode): the selection brings no keyboard")
            view.handleTap(at: try host.viewPoint(CGPoint(x: 600, y: 400), page: page))
            #expect(view.isFirstResponder && !selection.isFirstResponder, "\(mode): a tap cleared the selection")

            var holders: [String] = []
            func note() {
                for responder in [view, selection] as [UIResponder]
                where responder.isFirstResponder && (responder.inputView != nil || responder.inputViewController != nil) {
                    holders.append("\(type(of: responder))")
                }
            }
            let center = NotificationCenter.default
            let observers = [UITextField.textDidBeginEditingNotification, UITextField.textDidEndEditingNotification,
                             UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillHideNotification,
                             UIResponder.keyboardDidHideNotification].map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { note() } }
            }
            defer { observers.forEach(center.removeObserver) }

            let alert = UIAlertController(title: "Go to Page", message: nil, preferredStyle: .alert)
            alert.addTextField { $0.keyboardType = .numberPad }
            alert.addAction(UIAlertAction(title: "Go", style: .default))
            host.controller.present(alert, animated: true)
            for _ in 0..<100 where alert.textFields?.first?.isFirstResponder != true { await DocumentViewTests.wait(0.02) }
            #expect(alert.textFields?.first?.isFirstResponder == true, "\(mode): the alert's field has the keyboard")
            #expect(!view.isFirstResponder)

            // Go: the alert goes, its field lets go of the keyboard, and the
            // view hears that the field stopped editing while the alert is
            // still on its way out.
            alert.dismiss(animated: true)
            alert.textFields?.first?.resignFirstResponder()
            view.takeKeyboardIfFree()
            #expect(!view.isFirstResponder, "\(mode): not while the alert goes")
            for _ in 0..<100 where host.controller.presentedViewController != nil || !view.isFirstResponder {
                await DocumentViewTests.wait(0.02)
            }
            #expect(view.isFirstResponder, "\(mode): back once the alert has gone")
            note()
            #expect(holders.isEmpty, "\(mode): held the keyboard with an input view: \(holders)")
        }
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

    // MARK: - Waiting for a page's text

    /// A press on a page whose text isn't loaded loads it on the main
    /// thread, ahead of the tiles waiting to be drawn. Scrolls a 90-page
    /// document like a fling (a page every five frames, so the prefetch never
    /// gets to run) and presses on the page coming on screen, 30 times. Every
    /// press finds tiles of that page waiting for the core's threads: Core
    /// Animation's own when they happen to be, and always a screenful's
    /// worth more, asked for from other threads just before, as a tiled
    /// layer does.
    @Test(.timeLimit(.minutes(2))) func textForAPressWaitsLittleWhileTheTilesDraw() async throws {
        let document = try HayroDocument(data: Self.repeatedSample(times: 10))
        let host = try Host(document: document)
        let view = host.view
        let scrollView = view.ios.scrollView
        let selection = try Self.selectionView(host)
        let frame = (view.layout.frames[1].minY - view.layout.frames[0].minY) * view.zoom / 5
        let end = scrollView.contentSize.height - scrollView.bounds.height
        func flingFrame() async throws {
            scrollView.contentOffset.y = min(scrollView.contentOffset.y + frame, end)
            try await Task.sleep(for: .milliseconds(16))
        }
        // The tiles of a screenful at the render scale, as many as the core
        // has threads and then some, so some of them wait.
        let scale = view.platformBackingScale * view.zoom * 1.01
        let side = Int(TiledPageLayer.tileSide)
        let tileCount = HayroDocument.workerCount * 2 + 2
        let columns = max(1, Int(612 * scale) / side)
        let presses = 30
        var waits: [Double] = []
        var queuedAtPress: [Int] = []
        var unloaded = 0
        // Blocks for the tiles still drawing (a synchronous wait, as the
        // press is).
        func finish(_ tiles: DispatchGroup) { tiles.wait() }
        let clock = ContinuousClock()
        while waits.count < presses, scrollView.contentOffset.y < end {
            for _ in 0..<5 { try await flingFrame() }
            let page = min(view.currentPageIndex + 1, document.pageCount - 1)
            // Pages the first layout's prefetch loaded don't make a press wait.
            guard document.textIfLoaded(onPage: page) == nil else { continue }
            let tiles = (0..<tileCount).map { index in
                HayroDocument.Tile(pageIndex: page, scale: scale,
                                   origin: CGPoint(x: (index % columns) * side, y: (index / columns) * side),
                                   width: side, height: side, night: false)
            }
            // A thread of its own for each, so all of them ask at once (the
            // global queues add threads for blocked work only gradually).
            let drawn = DispatchGroup()
            for tile in tiles {
                drawn.enter()
                let thread = Thread {
                    _ = document.renderTile(tile)
                    drawn.leave()
                }
                thread.qualityOfService = .userInitiated
                thread.start()
            }
            // Pressed once every thread is busy and tiles wait for one.
            // Polled from the main thread without yielding to it, so nothing
            // of the view's runs in between while the queue drains; with a
            // pause between looks, or the main thread's polling keeps the
            // core's queue lock from the threads queueing the tiles.
            let deadline = clock.now + .seconds(5)
            var queued = HayroDocument.queuedJobCount
            while queued < 2, clock.now < deadline {
                usleep(100)
                queued = HayroDocument.queuedJobCount
            }
            // Rarely the threads drain the tiles faster than they arrive: no
            // press then, try again on the next page.
            guard queued >= 2 else {
                finish(drawn)
                unloaded += 1
                continue
            }
            queuedAtPress.append(queued)
            let start = clock.now
            _ = selection.pageText(page, loading: true)
            let elapsed = clock.now - start
            waits.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
            finish(drawn)
        }
        let sorted = waits.sorted()
        print("Text for a press during a fling: \(waits.count) presses behind \(queuedAtPress) queued jobs "
              + "(\(unloaded) pages without), median "
              + "\(sorted.isEmpty ? 0 : sorted[sorted.count / 2]) ms, worst \(sorted.last ?? 0) ms: "
              + "\(waits.map { ($0 * 10).rounded() / 10 })")
        #expect(waits.count == presses)
        #expect(unloaded <= 3, "\(unloaded) pages found no tiles waiting")
        #expect(queuedAtPress.allSatisfy { $0 >= 2 }, "every press came with tiles waiting")
        // Wall-clock bound only where asked for: a loaded machine waits longer.
        if ProcessInfo.processInfo.environment["NIGHTPDF_TIMING_BOUNDS"] != nil {
            #expect((sorted.last ?? .infinity) < 250, "worst wait \(sorted.last ?? 0) ms")
        }
    }

    /// The sample's pages drawn `times` over into one PDF.
    static func repeatedSample(times: Int) throws -> Data {
        let source = try #require(CGPDFDocument(CGDataProvider(data: try TestPDF.sample() as CFData)!))
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<times {
            for index in 1...source.numberOfPages {
                guard let page = source.page(at: index) else { continue }
                context.beginPDFPage(nil)
                context.drawPDFPage(page)
                context.endPDFPage()
            }
        }
        context.closePDF()
        return data as Data
    }
}
#endif
