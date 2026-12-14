//
//  TextSelection+macOS.swift
//  NightPdf
//

#if os(macOS)
import AppKit

/// A place in the document's text: a page and a UTF-16 offset in that page's
/// text. `Int.max` stands for the end of the page, whose text may not be
/// loaded yet (Select All).
nonisolated struct TextPosition: Comparable, Sendable {
    var page: Int
    var offset: Int

    static func < (lhs: TextPosition, rhs: TextPosition) -> Bool {
        (lhs.page, lhs.offset) < (rhs.page, rhs.offset)
    }
}

/// What the mouse selected: from the place it went down (`anchor`: a caret,
/// or the word or line under a double or triple click) to where it is now
/// (`head`, in the same units).
nonisolated struct MacTextSelection: Equatable, Sendable {
    enum Granularity: Sendable { case character, word, line }

    var anchor: ClosedRange<TextPosition>
    var head: ClosedRange<TextPosition>
    var granularity: Granularity

    var start: TextPosition { min(anchor.lowerBound, head.lowerBound) }
    var end: TextPosition { max(anchor.upperBound, head.upperBound) }

    /// The selected part of a page whose text has `length` UTF-16 units.
    func range(onPage page: Int, length: Int) -> NSRange? {
        guard page >= start.page, page <= end.page else { return nil }
        let from = page == start.page ? min(start.offset, length) : 0
        let to = page == end.page ? min(end.offset, length) : length
        return to > from ? NSRange(location: from, length: to - from) : nil
    }
}

/// A mouse button that went down on the pages: on a link (followed on mouse
/// up unless the mouse moved), the last drag, for autoscrolling, and the
/// pages whose text the drag asked for.
struct MousePress {
    let start: CGPoint
    var link: PageLink?
    var dragged = false
    var lastDrag: NSEvent?
    var autoscroll: Timer?
    var loading: Set<Int> = []
}

/// Selection, Copy, Look Up, Services, the context menu and cursors: the
/// Mac's text handling, all driven by events (no nested tracking loop).
/// Selected text is drawn by each page layer as a translucent fill above the
/// tiles, so the text stays readable on light and dark pages.
extension DocumentView {
    /// The mouse must move this far (screen points) before a press on a
    /// link becomes a drag that selects.
    static let dragThreshold: CGFloat = 3

    // MARK: - Mouse

    func selectionMouseDown(_ event: NSEvent) {
        window?.makeFirstResponder(mac.contentView)
        userDidInteract()
        stopAutoscroll()
        let point = viewPoint(forWindowPoint: event.locationInWindow)
        let extends = event.modifierFlags.contains(.shift)
        mac.press = MousePress(start: point)
        if event.clickCount <= 1, !extends, let link = link(at: point) {
            mac.press?.link = link
        }
        let granularity: MacTextSelection.Granularity =
            event.clickCount >= 3 ? .line : event.clickCount == 2 ? .word : .character
        guard let span = textSpan(at: point, granularity: granularity, waiting: true) else {
            if !extends { setSelection(nil) }
            return
        }
        if extends, var selection = mac.selection {
            selection.head = span
            setSelection(selection)
        } else {
            setSelection(MacTextSelection(anchor: span, head: span, granularity: granularity))
        }
    }

    func selectionMouseDragged(_ event: NSEvent) {
        guard var press = mac.press else { return }
        let point = viewPoint(forWindowPoint: event.locationInWindow)
        if !press.dragged {
            guard hypot(point.x - press.start.x, point.y - press.start.y) >= Self.dragThreshold else { return }
            press.dragged = true
        }
        press.lastDrag = event
        mac.press = press
        mac.contentView.autoscroll(with: event)
        extendSelection(to: event)
        // Keep scrolling while the mouse rests beyond the visible part.
        let inside = mac.clipView.bounds.contains(mac.contentView.convert(event.locationInWindow, from: nil))
        if inside {
            stopAutoscroll()
        } else if mac.press?.autoscroll == nil {
            mac.press?.autoscroll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let event = self.mac.press?.lastDrag else { return }
                    self.mac.contentView.autoscroll(with: event)
                    self.extendSelection(to: event)
                }
            }
        }
    }

    func selectionMouseUp(_ event: NSEvent) {
        stopAutoscroll()
        guard let press = mac.press else { return }
        mac.press = nil
        if !press.dragged, let link = press.link {
            setSelection(nil)
            follow(link)
        }
    }

    private func extendSelection(to event: NSEvent) {
        guard var selection = mac.selection,
              let span = textSpan(at: viewPoint(forWindowPoint: event.locationInWindow),
                                  granularity: selection.granularity, waiting: false)
        else { return }
        selection.head = span
        setSelection(selection)
    }

    /// Loads a page's text for the drag going on, off the main thread, and
    /// extends the selection to the pointer once it is there.
    private func loadTextForDrag(onPage page: Int) {
        guard let document, mac.press?.loading.insert(page).inserted == true else { return }
        Task { [weak self] in
            guard (try? await document.text(onPage: page, lane: .interactive)) != nil,
                  let self, let event = self.mac.press?.lastDrag else { return }
            self.extendSelection(to: event)
        }
    }

    private func stopAutoscroll() {
        mac.press?.autoscroll?.invalidate()
        mac.press?.autoscroll = nil
    }

    /// The caret, word or line at a viewport point, on the nearest page.
    /// When the prefetch hasn't loaded that page's text, a press (`waiting`)
    /// loads it now (one page, ahead of the tiles being drawn); a drag never
    /// waits: it asks for the text and goes on once it is there.
    private func textSpan(at point: CGPoint, granularity: MacTextSelection.Granularity,
                          waiting: Bool) -> ClosedRange<TextPosition>? {
        guard let document, let (page, user) = pagePoint(at: point) else { return nil }
        guard let text = document.textIfLoaded(onPage: page) ?? (waiting ? try? document.textSync(onPage: page) : nil)
        else {
            if !waiting { loadTextForDrag(onPage: page) }
            return nil
        }
        guard let offset = text.offset(at: user, nearest: true) else { return nil }
        let range: NSRange
        switch granularity {
        case .character:
            return TextPosition(page: page, offset: offset)...TextPosition(page: page, offset: offset)
        case .word:
            range = Self.range(around: offset, under: user, in: text, text.wordRange(at:))
        case .line:
            range = Self.range(around: offset, under: user, in: text, text.lineRange(at:))
        }
        return TextPosition(page: page, offset: range.location)...TextPosition(page: page, offset: NSMaxRange(range))
    }

    /// The unit (word or line) holding the character under the point: the
    /// caret offset is after that character when the point is in its right
    /// half, which would give the next unit.
    private static func range(around offset: Int, under point: CGPoint, in text: PageText,
                              _ unit: (Int) -> NSRange) -> NSRange {
        let after = unit(offset)
        guard offset > 0 else { return after }
        let before = unit(offset - 1)
        if text.quads(for: before).contains(where: { $0.contains(point) }) { return before }
        return after.length > 0 ? after : before
    }

    // MARK: - Selection

    func setSelection(_ selection: MacTextSelection?) {
        guard selection != mac.selection else { return }
        mac.selection = selection
        refreshSelectionLayers()
    }

    /// Draws the selection on the live pages whose text is loaded.
    func refreshSelectionLayers() {
        guard let document else { return }
        let emphasized = window?.isKeyWindow == true
        for layer in livePageLayers.values {
            layer.selection.fillColor = Self.selectionColor(night: layer.isNight, emphasized: emphasized)
            guard let selection = mac.selection, let text = document.textIfLoaded(onPage: layer.pageIndex),
                  let range = selection.range(onPage: layer.pageIndex, length: text.string.length)
            else {
                layer.setSelection([])
                continue
            }
            layer.setSelection(text.quads(for: range))
        }
    }

    /// The selected text, pages joined by line breaks; nil for none or only
    /// whitespace. Pages whose text isn't loaded are left out, or with
    /// `loadingMissing`, loaded one by one on this thread.
    func selectionText(loadingMissing: Bool) -> String? {
        guard let document, let selection = mac.selection else { return nil }
        var parts: [String] = []
        for page in selection.start.page...min(selection.end.page, document.pageCount - 1) {
            let text = document.textIfLoaded(onPage: page) ?? (loadingMissing ? try? document.textSync(onPage: page) : nil)
            guard let text, let range = selection.range(onPage: page, length: text.string.length) else { continue }
            parts.append(text.string.substring(with: range))
        }
        return Self.nonBlank(parts.joined(separator: "\n"))
    }

    private static func nonBlank(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// The selection's fill on a page, translucent so the text under it stays
    /// readable. Light pages: the system's highlight color, mixed so white
    /// paper under it turns exactly that color (as selected text looks
    /// elsewhere) and black text a dark shade of it. Night pages: the same
    /// hue, stronger, lifting the dark paper. While the window isn't key, a
    /// gray that still stands out on either paper.
    static func selectionColor(night: Bool, emphasized: Bool) -> CGColor {
        var tint = CGColor(srgbRed: 179 / 255, green: 215 / 255, blue: 1, alpha: 1)
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            if let color = NSColor.selectedTextBackgroundColor.usingColorSpace(.sRGB) {
                tint = CGColor(srgbRed: color.redComponent, green: color.greenComponent, blue: color.blueComponent,
                               alpha: 1)
            }
        }
        return selectionColor(night: night, emphasized: emphasized, highlight: tint)
    }

    /// The fill for a given highlight color (the system's, in sRGB).
    static func selectionColor(night: Bool, emphasized: Bool, highlight: CGColor) -> CGColor {
        guard emphasized else {
            return night ? CGColor(gray: 1, alpha: 0.28) : CGColor(gray: 0, alpha: 0.14)
        }
        let channels = (highlight.components ?? [0.7, 0.84, 1]).prefix(3)
        // White under alpha a of c gives 1 − a(1 − c): the tint, for c = 1 − (1 − tint) / a.
        let alpha = min(max(1 - (channels.min() ?? 0.7), 0.3), 0.6)
        let vivid = channels.map { min(max(1 - (1 - $0) / alpha, 0), 1) }
        guard night else {
            return CGColor(srgbRed: vivid[0], green: vivid[1], blue: vivid[2], alpha: alpha)
        }
        // A gray or dark highlight (Graphite) gives a fill that barely lifts
        // the night paper: it's lightened toward white until it does.
        let floor: CGFloat = 0.4
        let levels = [0.2126 * vivid[0] + 0.7152 * vivid[1] + 0.0722 * vivid[2], (vivid[0] + vivid[1] + vivid[2]) / 3]
        let lift = levels.map { $0 < floor ? (floor - $0) / (1 - $0) : 0 }.max() ?? 0
        let lit = vivid.map { $0 + (1 - $0) * lift }
        return CGColor(srgbRed: lit[0], green: lit[1], blue: lit[2], alpha: 0.5)
    }

    func updateSelectionColor() {
        let emphasized = window?.isKeyWindow == true
        livePageLayers.values.forEach {
            $0.selection.fillColor = Self.selectionColor(night: $0.isNight, emphasized: emphasized)
        }
    }

    var canCopy: Bool {
        document?.allowsCopying == true && mac.selection.map { $0.start < $0.end } == true
    }

    /// Services take the selection at once, on the main thread, loading the
    /// text of its pages there; so they are offered for selections over at
    /// most this many pages (Copy has no limit: it loads off the main thread).
    static let servicesPageLimit = 50

    var canSendToServices: Bool {
        canCopy && mac.selection.map { $0.end.page - $0.start.page < Self.servicesPageLimit } == true
    }

    // MARK: - Commands

    /// Copies the selection, if the document allows it. Text of pages not
    /// loaded yet (after Select All) is loaded first, off the main thread.
    func copySelection() {
        guard let document, document.allowsCopying, let selection = mac.selection else { return }
        let pages = selection.start.page...min(selection.end.page, document.pageCount - 1)
        if pages.allSatisfy({ document.textIfLoaded(onPage: $0) != nil }) {
            if let text = selectionText(loadingMissing: false) { write(text) }
            return
        }
        mac.copyTask?.cancel()
        mac.copyTask = Task { [weak self] in
            var parts: [String] = []
            // A long copy pushes the pages on screen out of the text cache.
            defer { if let self, self.document === document { self.scheduleTextPrefetch(after: 0) } }
            for page in pages {
                guard let text = try? await document.text(onPage: page, lane: .interactive), !Task.isCancelled else { return }
                if let range = selection.range(onPage: page, length: text.string.length) {
                    parts.append(text.string.substring(with: range))
                }
            }
            guard let self, self.mac.selection == selection, let text = Self.nonBlank(parts.joined(separator: "\n"))
            else { return }
            self.write(text)
        }
    }

    private func write(_ text: String) {
        mac.pasteboard.clearContents()
        mac.pasteboard.setString(text, forType: .string)
    }

    /// The whole document, without loading its text (Copy does that).
    func selectAllText() {
        guard let document, document.pageCount > 0 else { return }
        let start = TextPosition(page: 0, offset: 0)
        let end = TextPosition(page: document.pageCount - 1, offset: .max)
        setSelection(MacTextSelection(anchor: start...start, head: end...end, granularity: .character))
    }

    // MARK: - Look Up

    /// What Look Up shows for a viewport point: the selection when the point
    /// is on it, else the word under the point; with where its text starts.
    func lookUpTarget(at point: CGPoint) -> (text: String, page: Int, range: NSRange)? {
        guard let document, let (page, user) = pagePoint(at: point), let text = document.textIfLoaded(onPage: page),
              let offset = text.offset(at: user, nearest: false)
        else { return nil }
        if let selection = mac.selection, let range = selection.range(onPage: page, length: text.string.length),
           text.quads(for: range).contains(where: { $0.contains(user) }),
           let selected = selectionText(loadingMissing: false) {
            return (selected, page, range)
        }
        let word = Self.range(around: offset, under: user, in: text, text.wordRange(at:))
        guard word.length > 0, let string = Self.nonBlank(text.string.substring(with: word)) else { return nil }
        return (string.trimmingCharacters(in: .whitespacesAndNewlines), page, word)
    }

    /// Shows the dictionary panel for text on a page, over the text.
    func showDefinition(_ target: (text: String, page: Int, range: NSRange)) {
        guard let viewport = platformViewport(), viewport.isUsable,
              let text = document?.textIfLoaded(onPage: target.page),
              let quad = text.quads(for: target.range).first else { return }
        let local = target.page - layoutPages.lowerBound
        guard layoutPages.contains(target.page) else { return }
        let rect = viewport.documentRect(quad.bounds, page: local)
        let font = NSFont.systemFont(ofSize: max(rect.height * 0.8, 4))
        mac.contentView.showDefinition(for: NSAttributedString(string: target.text, attributes: [.font: font]),
                                       at: CGPoint(x: rect.minX, y: rect.maxY - rect.height * 0.2))
    }

    // MARK: - Menu and cursor

    func contextMenu(for event: NSEvent) -> NSMenu {
        let point = viewPoint(forWindowPoint: event.locationInWindow)
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(DocumentContentView.copy(_:)), keyEquivalent: "")
        if let target = lookUpTarget(at: point) {
            let title = target.text.count > 30 ? String(target.text.prefix(30)) + "…" : target.text
            let item = NSMenuItem(title: "Look Up “\(title)”", action: #selector(DocumentContentView.lookUpFromMenu(_:)),
                                  keyEquivalent: "")
            item.representedObject = LookUpTarget(text: target.text, page: target.page, range: target.range)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Zoom In", action: #selector(DocumentContentView.zoomInFromMenu(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Zoom Out", action: #selector(DocumentContentView.zoomOutFromMenu(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Actual Size", action: #selector(DocumentContentView.actualSizeFromMenu(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Zoom to Fit", action: #selector(DocumentContentView.zoomToFitFromMenu(_:)), keyEquivalent: "")
        menu.items.forEach { $0.target = mac.contentView }
        return menu
    }

    /// Pointing hand over links, I-beam over text, else the arrow.
    func updateCursor(_ event: NSEvent) {
        let point = viewPoint(forWindowPoint: event.locationInWindow)
        if link(at: point) != nil {
            NSCursor.pointingHand.set()
        } else if let (page, user) = pagePoint(at: point), let text = document?.textIfLoaded(onPage: page),
                  text.offset(at: user, nearest: false) != nil {
            NSCursor.iBeam.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    func registerServices() {
        guard !Self.servicesRegistered else { return }
        Self.servicesRegistered = true
        NSApp.registerServicesMenuSendTypes([.string], returnTypes: [])
    }

    private static var servicesRegistered = false

    // MARK: - Debugging

    /// `-debugSelection "<page>:<start>-<end>"` (1-based page, UTF-16
    /// offsets) selects that text once the document is shown and scrolls to
    /// it, so a screenshot can show a selection without any input.
    func applyDebugSelectionIfNeeded() {
        #if DEBUG
        guard !mac.debugSelectionDone, let document, let spec = UserDefaults.standard.string(forKey: "debugSelection")
        else { return }
        mac.debugSelectionDone = true
        let parts = spec.split(whereSeparator: { $0 == ":" || $0 == "-" }).compactMap { Int($0) }
        guard parts.count == 3, parts[0] >= 1, parts[0] <= document.pageCount, parts[1] < parts[2] else { return }
        let page = parts[0] - 1
        Task { [weak self] in
            guard (try? await document.text(onPage: page, lane: .interactive)) != nil, let self else { return }
            let start = TextPosition(page: page, offset: parts[1]), end = TextPosition(page: page, offset: parts[2])
            self.setSelection(MacTextSelection(anchor: start...start, head: end...end, granularity: .character))
            self.reveal(page: page, range: NSRange(location: parts[1], length: parts[2] - parts[1]))
        }
        #endif
    }
}

/// A Look Up menu item's text, kept on the item.
final class LookUpTarget: NSObject {
    let text: String
    let page: Int
    let range: NSRange

    init(text: String, page: Int, range: NSRange) {
        self.text = text
        self.page = page
        self.range = range
    }
}

extension DocumentContentView: NSMenuItemValidation, NSServicesMenuRequestor {
    override func mouseDown(with event: NSEvent) {
        owner?.selectionMouseDown(event)
    }

    override func mouseDragged(with event: NSEvent) {
        owner?.selectionMouseDragged(event)
    }

    override func mouseUp(with event: NSEvent) {
        owner?.selectionMouseUp(event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        owner?.contextMenu(for: event)
    }

    /// Force click: look up the word under the pointer.
    override func quickLook(with event: NSEvent) {
        guard let owner, let target = owner.lookUpTarget(at: owner.viewPoint(forWindowPoint: event.locationInWindow))
        else { return }
        owner.showDefinition(target)
    }

    @objc func copy(_ sender: Any?) {
        owner?.copySelection()
    }

    override func selectAll(_ sender: Any?) {
        owner?.selectAllText()
    }

    @objc func lookUpFromMenu(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? LookUpTarget else { return }
        owner?.showDefinition((target.text, target.page, target.range))
    }

    @objc func zoomInFromMenu(_ sender: Any?) { owner?.zoomIn() }
    @objc func zoomOutFromMenu(_ sender: Any?) { owner?.zoomOut() }
    @objc func actualSizeFromMenu(_ sender: Any?) { owner?.zoomToActualSize() }
    @objc func zoomToFitFromMenu(_ sender: Any?) { owner?.zoomToFit() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): owner?.canCopy == true
        case #selector(selectAll(_:)): owner?.document != nil
        default: true
        }
    }

    // Services: the selection as plain text, when copying is allowed and the
    // selection isn't too long to load at once.
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                 returnType: NSPasteboard.PasteboardType?) -> Any? {
        if sendType == .string, returnType == nil, owner?.canSendToServices == true { return self }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard types.contains(.string), owner?.canSendToServices == true,
              let text = owner?.selectionText(loadingMissing: true)
        else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}
#endif
