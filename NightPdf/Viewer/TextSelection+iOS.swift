//
//  TextSelection+iOS.swift
//  NightPdf
//

#if os(iOS)
import os
import UIKit

/// A place in the document's text: a page and a UTF-16 offset in that page's
/// text. Between two pages lies one virtual line break.
final class PageTextPosition: UITextPosition {
    let page: Int
    let offset: Int

    init(page: Int, offset: Int) {
        self.page = page
        self.offset = offset
    }

    static func < (lhs: PageTextPosition, rhs: PageTextPosition) -> Bool {
        (lhs.page, lhs.offset) < (rhs.page, rhs.offset)
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? PageTextPosition else { return false }
        return page == other.page && offset == other.offset
    }

    override var hash: Int { page &* 1_000_003 &+ offset }

    override var description: String { "\(page):\(offset)" }
}

final class PageTextRange: UITextRange {
    let from: PageTextPosition
    let to: PageTextPosition

    /// The two ends in either order.
    init(_ a: PageTextPosition, _ b: PageTextPosition) {
        (from, to) = b < a ? (b, a) : (a, b)
    }

    override var start: UITextPosition { from }
    override var end: UITextPosition { to }
    override var isEmpty: Bool { from == to }

    /// The part of a page with `length` UTF-16 units inside the range.
    func range(onPage page: Int, length: Int) -> NSRange? {
        guard page >= from.page, page <= to.page else { return nil }
        let lower = page == from.page ? min(from.offset, length) : 0
        let upper = page == to.page ? min(to.offset, length) : length
        return upper > lower ? NSRange(location: lower, length: upper - lower) : nil
    }

    override var description: String { "[\(from) – \(to))" }
}

final class PageSelectionRect: UITextSelectionRect {
    private let frame: CGRect
    private let starts: Bool
    private let ends: Bool
    private let vertical: Bool

    init(rect: CGRect, containsStart: Bool, containsEnd: Bool, isVertical: Bool) {
        frame = rect
        starts = containsStart
        ends = containsEnd
        vertical = isVertical
    }

    override var rect: CGRect { frame }
    override var writingDirection: NSWritingDirection { .leftToRight }
    override var containsStart: Bool { starts }
    override var containsEnd: Bool { ends }
    override var isVertical: Bool { vertical }
}

/// The reader's text selection: a transparent view over the zoomed content
/// (outside it, so the handles and the loupe keep their size at any zoom)
/// that gives the system's `UITextInteraction` the page text through
/// `UITextInput`. The system draws the selection, its handles and the edit
/// menu above the pages, so a selection shows on light and dark pages alike.
///
/// Its coordinates are the content view's, converted (document points × the
/// zoom); its frame follows the content view's after every zoom. Text comes
/// from the pages' loaded `PageText`; a page whose text the prefetch hasn't
/// loaded yet is loaded on the spot (one page) when the reader presses on it.
final class TextSelectionView: UIView {
    weak var owner: DocumentView?
    /// The zoomed content the view lies over.
    weak var content: UIView?
    let interaction = UITextInteraction(for: .nonEditable)
    /// Where Copy writes (tests use their own).
    var pasteboard = UIPasteboard.general
    weak var inputDelegate: UITextInputDelegate?
    private var selection: PageTextRange?
    private lazy var stringTokenizer = UITextInputStringTokenizer(textInput: self)

    init(owner: DocumentView) {
        self.owner = owner
        super.init(frame: .zero)
        backgroundColor = .clear
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        // Becoming first responder (a long press) must bring up neither a
        // keyboard (the text isn't editable, `isEditable`) nor the shortcuts
        // bar of a hardware keyboard.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        interaction.textInput = self
        addInteraction(interaction)
        #if DEBUG
        if Self.testsCopies { pasteboard = .withUniqueName() }
        #endif
    }

    #if DEBUG
    /// `-testCopies YES` (UI tests): Copy writes to a pasteboard of the app's
    /// own, never the device's, and the document view's accessibility value
    /// shows what it copied.
    private static let testsCopies = UserDefaults.standard.bool(forKey: "testCopies")
    #endif

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Selection

    var selectedRange: PageTextRange? { selection }

    /// The selected text of the pages whose text is loaded; nil for none or
    /// only whitespace.
    var selectedText: String? {
        guard let selection, !selection.isEmpty else { return nil }
        return Self.nonBlank(text(of: selection, loadingMissing: false))
    }

    /// Selects a range (nil: nothing), telling the system so it redraws.
    func setSelection(_ range: PageTextRange?) {
        inputDelegate?.selectionWillChange(self)
        selection = range
        inputDelegate?.selectionDidChange(self)
        refreshPageLayers()
    }

    /// Gives the live pages the selection's quads (drawn on dark pages, see
    /// `PageLayer.nightSelectionColor`).
    func refreshPageLayers() {
        guard let owner, let document else { return }
        for layer in owner.livePageLayers.values {
            guard let selection, !selection.isEmpty, let text = document.textIfLoaded(onPage: layer.pageIndex),
                  let range = selection.range(onPage: layer.pageIndex, length: text.string.length) else {
                layer.setSelection([])
                continue
            }
            layer.setSelection(text.quads(for: range))
        }
    }

    func clearSelection() {
        guard selection != nil || isFirstResponder else { return }
        setSelection(nil)
        if isFirstResponder { resignFirstResponder() }
        owner?.takeKeyboardIfFree()
    }

    /// The view moved or the zoom changed: the system asks for the
    /// selection's rectangles again.
    func selectionGeometryChanged() {
        guard selection != nil else { return }
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.selectionDidChange(self)
    }

    /// Whether a point of this view is on the selected text.
    func selectionContains(_ point: CGPoint) -> Bool {
        guard let selection, !selection.isEmpty, !isHidden else { return false }
        return selectionRects(for: selection).contains { $0.rect.insetBy(dx: -2, dy: -2).contains(point) }
    }

    var canCopy: Bool {
        owner?.document?.allowsCopying == true && selectedText != nil
    }

    // MARK: - Responder

    override var canBecomeFirstResponder: Bool { owner?.document != nil }

    override func becomeFirstResponder() -> Bool {
        matchPageColors()
        return super.becomeFirstResponder()
    }

    /// The system draws the selection in the tint color: its dark-mode
    /// variant (lighter) on dark pages, whatever the system's appearance.
    func matchPageColors() {
        let style: UIUserInterfaceStyle = owner?.invertsPages == true ? .dark : .light
        if overrideUserInterfaceStyle != style { overrideUserInterfaceStyle = style }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(UIResponderStandardEditActions.copy(_:)):
            return canCopy
        case #selector(UIResponderStandardEditActions.cut(_:)), #selector(UIResponderStandardEditActions.paste(_:)),
             #selector(UIResponderStandardEditActions.delete(_:)), #selector(UIResponderStandardEditActions.select(_:)),
             #selector(UIResponderStandardEditActions.selectAll(_:)):
            return false
        default:
            if Self.exportingActions.contains(NSStringFromSelector(action)), !canCopy { return false }
            return super.canPerformAction(action, withSender: sender)
        }
    }

    /// System actions that hand the text to another app: only when the
    /// document allows copying.
    private static let exportingActions: Set<String> = ["share:", "_share:", "_translate:", "addShortcut:"]

    override func copy(_ sender: Any?) {
        guard owner?.document?.allowsCopying == true, let selection,
              let text = Self.nonBlank(text(of: selection, loadingMissing: true)) else { return }
        pasteboard.string = text
        #if DEBUG
        if Self.testsCopies { owner?.accessibilityValue = text }
        #endif
    }

    // MARK: - Edit menu

    /// The system's items (Copy, Look Up, Translate, Share… as it supplies
    /// them), plus Look Up and Share when it supplies none.
    func editMenu(for textRange: UITextRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        var children = suggestedActions
        if !Self.contains(children, identifier: .lookup, selectors: ["_define:"]) {
            children.append(UIAction(title: String(localized: "Look Up"),
                                     image: UIImage(systemName: "character.book.closed")) { [weak self] _ in
                self?.lookUp()
            })
        }
        if canCopy, !Self.contains(children, identifier: .share, selectors: ["share:", "_share:"]) {
            children.append(UIAction(title: String(localized: "Share…"),
                                     image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                self?.share()
            })
        }
        return UIMenu(children: children)
    }

    private static func contains(_ elements: [UIMenuElement], identifier: UIMenu.Identifier,
                                 selectors: Set<String>) -> Bool {
        elements.contains { element in
            if let menu = element as? UIMenu {
                return menu.identifier == identifier || contains(menu.children, identifier: identifier, selectors: selectors)
            }
            if let command = element as? UICommand { return selectors.contains(NSStringFromSelector(command.action)) }
            return false
        }
    }

    private func lookUp() {
        guard let selection, let term = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        present(UIReferenceLibraryViewController(term: term), from: selection)
    }

    private func share() {
        guard let selection, canCopy, let text = Self.nonBlank(text(of: selection, loadingMissing: true)) else { return }
        present(UIActivityViewController(activityItems: [text], applicationActivities: nil), from: selection)
    }

    private func present(_ controller: UIViewController, from range: PageTextRange) {
        var responder: UIResponder? = self
        while let next = responder?.next, !(next is UIViewController) { responder = next }
        guard let presenter = responder?.next as? UIViewController else { return }
        controller.modalPresentationStyle = .popover
        controller.popoverPresentationController?.sourceView = self
        controller.popoverPresentationController?.sourceRect = firstRect(for: range)
        presenter.present(controller, animated: true)
    }

    // MARK: - Text

    private var document: HayroDocument? { owner?.document }

    /// A page's text if loaded, or (`loading`) loaded now on this thread.
    func pageText(_ page: Int, loading: Bool) -> PageText? {
        guard let document, document.pages.indices.contains(page) else { return nil }
        if let text = document.textIfLoaded(onPage: page) { return text }
        guard loading else { return nil }
        return Signposts.signposter.withIntervalSignpost("Selection Text") {
            try? document.textSync(onPage: page)
        }
    }

    /// UTF-16 length of a page's text; a page not loaded counts as empty.
    private func length(_ page: Int) -> Int {
        pageText(page, loading: false)?.string.length ?? 0
    }

    /// The text of a range, pages joined by line breaks.
    func text(of range: PageTextRange, loadingMissing: Bool) -> String {
        guard let document, range.from.page >= 0, range.from.page <= min(range.to.page, document.pageCount - 1)
        else { return "" }
        var parts: [String] = []
        for page in range.from.page...min(range.to.page, document.pageCount - 1) {
            guard let text = pageText(page, loading: loadingMissing) else {
                parts.append("")
                continue
            }
            parts.append(range.range(onPage: page, length: text.string.length).map(text.string.substring(with:)) ?? "")
        }
        return parts.joined(separator: "\n")
    }

    private static func nonBlank(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    // MARK: - Geometry

    /// A point of this view on the page nearest to it, in that page's user space.
    private func pagePoint(at point: CGPoint) -> (page: Int, point: CGPoint)? {
        guard let owner, let content, let viewport = owner.platformViewport(), viewport.isUsable,
              point.x.isFinite, point.y.isFinite else { return nil }
        guard let (local, user) = viewport.userPoint(convert(point, to: content)) else { return nil }
        return (local + owner.layoutPages.lowerBound, user)
    }

    /// A quad of a page (user space) in this view: its bounding box, and
    /// whether its baseline runs up or down the screen.
    private func viewRect(_ quad: Quad, page: Int) -> (rect: CGRect, vertical: Bool)? {
        guard let owner, let content, let document, owner.layoutPages.contains(page) else { return nil }
        let geometry = document.pages[page]
        let frame = owner.layout.frames[page - owner.layoutPages.lowerBound]
        let corners = [quad.p0, quad.p1, quad.p2, quad.p3].map {
            let p = $0.applying(geometry.toDisplay)
            return CGPoint(x: p.x + frame.minX, y: p.y + frame.minY)
        }
        guard corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        let baseline = CGPoint(x: corners[1].x - corners[0].x, y: corners[1].y - corners[0].y)
        return (content.convert(box, to: self), abs(baseline.y) > abs(baseline.x))
    }

    /// The word under a point, or the one nearest to it.
    private func word(at point: CGPoint) -> PageTextRange? {
        guard let (page, user) = pagePoint(at: point), let text = pageText(page, loading: true),
              let offset = text.offset(at: user, nearest: true) else { return nil }
        var word = text.wordRange(at: offset)
        // The caret offset is after the character under the point when the
        // point is in its right half: that character's word is the one before.
        if offset > 0 {
            let before = text.wordRange(at: offset - 1)
            if word.length == 0 || text.quads(for: before).contains(where: { $0.contains(user) }) { word = before }
        }
        return PageTextRange(PageTextPosition(page: page, offset: word.location),
                             PageTextPosition(page: page, offset: NSMaxRange(word)))
    }
}

// MARK: - UITextInput

extension TextSelectionView: UITextInput {
    var selectedTextRange: UITextRange? {
        get { selection }
        set {
            selection = newValue as? PageTextRange
            refreshPageLayers()
        }
    }

    var markedTextRange: UITextRange? { nil }

    var markedTextStyle: [NSAttributedString.Key: Any]? {
        get { nil }
        set {}
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {}
    func unmarkText() {}
    func replace(_ range: UITextRange, withText text: String) {}

    /// Read only: the system brings up no keyboard for it, so it needs no
    /// input view of its own in the keyboard's place.
    var isEditable: Bool { false }

    var hasText: Bool { (document?.pageCount ?? 0) > 0 }
    func insertText(_ text: String) {}
    func deleteBackward() {}

    var textInputView: UIView { self }

    var tokenizer: UITextInputTokenizer { stringTokenizer }

    var beginningOfDocument: UITextPosition {
        PageTextPosition(page: 0, offset: 0)
    }

    var endOfDocument: UITextPosition {
        let last = max((document?.pageCount ?? 1) - 1, 0)
        return PageTextPosition(page: last, offset: length(last))
    }

    func text(in range: UITextRange) -> String? {
        guard let range = range as? PageTextRange else { return nil }
        return text(of: range, loadingMissing: false)
    }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let a = fromPosition as? PageTextPosition, let b = toPosition as? PageTextPosition else { return nil }
        return PageTextRange(a, b)
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let position = position as? PageTextPosition, let count = document?.pageCount else { return nil }
        var page = position.page
        var offset = position.offset + offset
        while offset > length(page) {
            offset -= length(page) + 1   // the page's text and the break after it
            page += 1
            if page >= count { return nil }
        }
        while offset < 0 {
            page -= 1
            if page < 0 { return nil }
            offset += length(page) + 1
        }
        return PageTextPosition(page: page, offset: offset)
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .right: return self.position(from: position, offset: offset)
        case .left: return self.position(from: position, offset: -offset)
        case .up, .down:
            // A line at a time, through the caret's middle.
            var current: UITextPosition? = position
            for _ in 0..<max(offset, 0) {
                guard let at = current else { return nil }
                let caret = caretRect(for: at)
                guard !caret.isEmpty || caret.height > 0 else { return nil }
                let y = direction == .down ? caret.maxY + caret.height / 2 : caret.minY - caret.height / 2
                current = closestPosition(to: CGPoint(x: caret.midX, y: y))
            }
            return current
        @unknown default: return nil
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = position as? PageTextPosition, let b = other as? PageTextPosition else { return .orderedSame }
        return a < b ? .orderedAscending : b < a ? .orderedDescending : .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let a = from as? PageTextPosition, let b = toPosition as? PageTextPosition else { return 0 }
        if a.page == b.page { return b.offset - a.offset }
        let (lower, upper) = a < b ? (a, b) : (b, a)
        var count = length(lower.page) - lower.offset + 1
        for page in (lower.page + 1)..<upper.page { count += length(page) + 1 }
        count += upper.offset
        return a < b ? count : -count
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        switch direction {
        case .left, .up: return range.start
        default: return range.end
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        let other: UITextPosition?
        switch direction {
        case .left, .up: other = self.position(from: position, offset: -1)
        default: other = self.position(from: position, offset: 1)
        }
        return other.flatMap { textRange(from: position, to: $0) }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .leftToRight
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    func firstRect(for range: UITextRange) -> CGRect {
        selectionRects(for: range).first?.rect ?? .null
    }

    /// A thin rectangle at the edge of the character after the position (or
    /// the trailing edge of the one before it, at the end of a line).
    func caretRect(for position: UITextPosition) -> CGRect {
        guard let position = position as? PageTextPosition, let text = pageText(position.page, loading: false) else {
            return .zero
        }
        let length = text.string.length
        let edge: (Quad, leading: Bool)?
        if position.offset < length, let quad = text.quads(for: NSRange(location: position.offset, length: 1)).first {
            edge = (quad, true)
        } else if position.offset > 0,
                  let quad = text.quads(for: NSRange(location: min(position.offset, length) - 1, length: 1)).last {
            edge = (quad, false)
        } else {
            edge = nil
        }
        guard let (quad, leading) = edge else { return .zero }
        let line = leading ? Quad(p0: quad.p0, p1: quad.p0, p2: quad.p3, p3: quad.p3)
                           : Quad(p0: quad.p1, p1: quad.p1, p2: quad.p2, p3: quad.p2)
        guard let (rect, _) = viewRect(line, page: position.page) else { return .zero }
        return rect.width < rect.height ? rect.insetBy(dx: -1, dy: 0) : rect.insetBy(dx: 0, dy: -1)
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        guard let range = range as? PageTextRange, let owner, let document else { return [] }
        var rects: [(rect: CGRect, vertical: Bool)] = []
        // Only pages laid out (the paged layout: the page shown).
        let first = max(range.from.page, owner.layoutPages.lowerBound, 0)
        let last = min(range.to.page, owner.layoutPages.upperBound - 1, document.pageCount - 1)
        guard first <= last else { return [] }
        for page in first...last {
            guard let text = pageText(page, loading: false),
                  let part = range.range(onPage: page, length: text.string.length) else { continue }
            rects += text.quads(for: part).compactMap { viewRect($0, page: page) }
        }
        return rects.enumerated().map { index, item in
            PageSelectionRect(rect: item.rect, containsStart: index == 0, containsEnd: index == rects.count - 1,
                              isVertical: item.vertical)
        }
    }

    func closestPosition(to point: CGPoint) -> UITextPosition? {
        guard let (page, user) = pagePoint(at: point) else { return nil }
        guard let text = pageText(page, loading: true) else { return PageTextPosition(page: page, offset: 0) }
        return PageTextPosition(page: page, offset: text.offset(at: user, nearest: true) ?? 0)
    }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let range = range as? PageTextRange,
              let position = closestPosition(to: point) as? PageTextPosition else { return nil }
        if position < range.from { return range.from }
        if range.to < position { return range.to }
        return position
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        word(at: point)
    }
}

// MARK: - Pointer (iPad)

extension DocumentView: UIPointerInteractionDelegate {
    /// What the pointer is over: a link (its rectangle, id `link.…`) or a
    /// line of text (the line's rectangle, for an I-beam as tall as the line;
    /// id `line.…`, or `column.…` for text running down the screen), in this
    /// view's coordinates. Uses loaded text only.
    func pointerTarget(at point: CGPoint) -> (rect: CGRect, id: String)? {
        guard let document, let (page, user) = pagePoint(at: point), let layer = livePageLayers[page],
              layer.superlayer != nil else { return nil }
        let geometry = document.pages[page]
        let onScreen = { (rect: CGRect) in layer.convert(rect.applying(geometry.toDisplay), to: self.layer) }
        let links = document.links(onPage: page)
        if let index = links.firstIndex(where: { $0.contains(user, slop: Self.linkSlop) }) {
            return (onScreen(links[index].rect), "link.\(page).\(index)")
        }
        guard let text = document.textIfLoaded(onPage: page), let offset = text.offset(at: user, nearest: false)
        else { return nil }
        let line = text.lineRange(at: offset)
        guard let quad = text.quads(for: line).first(where: { $0.contains(user) }) ?? text.quads(for: line).first
        else { return nil }
        let baseline = CGPoint(x: quad.p1.x - quad.p0.x, y: quad.p1.y - quad.p0.y).applying(geometry.toDisplay)
        let origin = CGPoint.zero.applying(geometry.toDisplay)
        let vertical = abs(baseline.y - origin.y) > abs(baseline.x - origin.x)
        return (onScreen(quad.bounds), "\(vertical ? "column" : "line").\(page).\(line.location)")
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        guard let target = pointerTarget(at: request.location) else { return nil }
        return UIPointerRegion(rect: target.rect, identifier: target.id)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        guard let id = region.identifier as? String else { return nil }
        if id.hasPrefix("link.") {
            return UIPointerStyle(shape: .roundedRect(region.rect.insetBy(dx: -2, dy: -2), radius: 4))
        }
        // Text running down the screen (a turned page) gets a lying beam.
        return UIPointerStyle(shape: id.hasPrefix("column.") ? .horizontalBeam(length: region.rect.width)
                                                             : .verticalBeam(length: region.rect.height),
                              constrainedAxes: [])
    }
}
#endif

