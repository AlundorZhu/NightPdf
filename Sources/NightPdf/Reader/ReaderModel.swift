//
//  ReaderModel.swift
//  NightPdf
//

import os
import SwiftUI

@MainActor @Observable
final class ReaderModel {
    /// Nil once closed.
    @ObservationIgnored private(set) var document: HayroDocument?
    let search: DocumentSearch?
    /// Follows the file when it's renamed or moved while open.
    private(set) var fileURL: URL?
    #if os(iOS)
    let knocks = KnockDetector.shared
    #endif
    private var data: Data

    @ObservationIgnored private(set) weak var view: DocumentView?
    /// Where on the restored page to scroll to when the view attaches.
    @ObservationIgnored private var restorePoint: CGPoint?
    /// A zoom chosen by the reader, to keep when the file is reloaded; nil
    /// for fit to width.
    @ObservationIgnored private var restoreZoom: CGFloat?
    /// Until the restore jump is shown, the view shows the first page, which
    /// mustn't be saved over the position being restored.
    @ObservationIgnored private(set) var isRestoring = false
    @ObservationIgnored private var positionSave: Task<Void, Never>?
    /// Rendered page thumbnails, by page and size. Costs are pixel counts.
    @ObservationIgnored private let thumbnails: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        // 4 M pixels (16 MB): more than a screenful of the page grid on the
        // largest iPad, so scrolling back a little shows them at once.
        cache.totalCostLimit = 4_000_000
        return cache
    }()

    private(set) var pageCount = 0
    private(set) var currentPageIndex = 0
    /// Where jumps left from, most recent last.
    private(set) var returnStack: [PageDestination] = []
    private var returnAcross: [CGFloat] = []
    private(set) var outline: [OutlineNode] = []
    /// Each outline entry's page, by entry id, for entries that have one.
    private(set) var outlinePageIndices: [OutlineNode.ID: Int] = [:]
    private(set) var currentOutlineID: OutlineNode.ID?
    private(set) var invertsPages = false
    #if os(iOS)
    /// Hidden by tapping the page. The Mac's toolbar and sidebar don't hide.
    var isChromeHidden = false
    private(set) var isOffCentre = false
    private(set) var isCentreLocked = false
    @ObservationIgnored var backAction: UIAction?
    /// Whether the reader's window is in the foreground and active. Decides
    /// whether to listen for knocks.
    private(set) var isSceneActive = true
    #endif

    static let returnStackLimit = 50

    /// `document` is `data` opened (off the main actor), nil if it doesn't
    /// open. `zoom` is a scale the reader chose in an earlier reader of the
    /// same file, nil for fit to width.
    init(data: Data, document: HayroDocument?, fileURL: URL?, zoom: CGFloat? = nil) {
        self.data = data
        self.fileURL = fileURL
        restoreZoom = zoom
        self.document = document
        search = document.map { DocumentSearch(document: $0) }
        guard let document else { return }
        search?.reveal = { [weak self] result in
            self?.view?.reveal(page: result.pageIndex, range: result.range)
        }
        search?.startPage = { [weak self] in self?.currentPageIndex ?? 0 }
        pageCount = document.pageCount
        Signposts.signposter.withIntervalSignpost("Build Outline") {
            outline = document.outline
            outlinePageIndices = document.outlinePageIndices
        }
        if let position = ReadingPositions.position(for: positionKey) {
            currentPageIndex = min(max(position.pageIndex, 0), pageCount - 1)
            restorePoint = position.pageIndex == currentPageIndex ? position.point : nil
        }
    }

    /// Opens `data` on the caller's thread (tests).
    convenience init(data: Data, fileURL: URL?, zoom: CGFloat? = nil) {
        self.init(data: data, document: try? HayroDocument(data: data), fileURL: fileURL, zoom: zoom)
    }

    /// Hands the document to a new view and reopens it where the reader left
    /// off. The layout is set before the restore, which it would replace.
    func attach(_ view: DocumentView, layout: PageLayout) {
        self.view = view
        view.document = document
        view.layoutMode = layout
        view.invertsPages = invertsPages
        view.onPageChange = { [weak self] page in self?.pageDidChange(page) }
        view.onScroll = { [weak self] in
            guard let self, !outline.isEmpty else { return }
            let id = currentOutlinePath().last?.id
            if id != currentOutlineID { currentOutlineID = id }
        }
        view.onJump = { [weak self] from, to, across in self?.didJump(from: from, to: to, across: across) }
        view.onSceneActivity = { [weak self] isActive in self?.sceneActivityChanged(isActive) }
        #if os(macOS)
        view.onClose = { [weak self] in self?.close() }
        #endif
        #if os(iOS)
        view.onTouch = { [weak self] isDown in self?.knocks.touchChanged(isDown: isDown) }
        view.onOffCentreChange = { [weak self] isOffCentre in self?.isOffCentre = isOffCentre }
        #endif

        let point = restorePoint
        let zoom = restoreZoom
        restorePoint = nil
        restoreZoom = nil
        guard currentPageIndex > 0 || point != nil || zoom != nil else { return }
        isRestoring = true
        let destination = PageDestination(pageIndex: currentPageIndex, left: point?.x, top: point?.y)
        view.restore(to: destination, zoom: zoom) { [weak self] in self?.restoreDidFinish() }
    }

    /// The restore jump is on screen; from now on the view's position is the
    /// reader's.
    func restoreDidFinish() {
        isRestoring = false
    }

    /// The zoom the reader set by hand, nil while the pages fit the window.
    var chosenZoom: CGFloat? {
        guard let view, !view.autoScales else { return nil }
        return view.zoom
    }

    // MARK: - Display settings

    func apply(invertsPages inverts: Bool) {
        guard document != nil, inverts != invertsPages else { return }
        invertsPages = inverts
        thumbnails.removeAllObjects()
    }

    // MARK: - Navigation

    func pageDidChange(_ page: Int) {
        currentPageIndex = page
        // Pages change many times a second in a fast scroll; save once it settles.
        positionSave?.cancel()
        positionSave = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            savePosition()
        }
    }

    func sceneActivityChanged(_ isActive: Bool) {
        #if os(iOS)
        isSceneActive = isActive
        #endif
        if !isActive { savePosition() }
    }

    /// Remembers the spot on the reading line, to reopen the file there.
    /// Also called when the window goes to the background or closes, and
    /// before a reload.
    func savePosition() {
        positionSave?.cancel()
        positionSave = nil
        guard document != nil, !isRestoring else { return }
        var position = ReadingPositions.Position(pageIndex: currentPageIndex, point: nil)
        if let destination = view?.readingDestination {
            let point = destination.left.flatMap { x in destination.top.map { CGPoint(x: x, y: $0) } }
            position = .init(pageIndex: destination.pageIndex, point: point)
        }
        ReadingPositions.save(position, for: positionKey)
    }

    /// The file was renamed or moved: share it from there, and keep
    /// the position under its new path.
    func fileDidMove(to url: URL?) {
        guard url != fileURL else { return }
        fileURL = url
        savePosition()
    }

    /// The reader is going away, closed or replaced by a reload: saves the
    /// position, stops what still runs for it, and lets go of the document
    /// (the core's parse and caches, the file's bytes), the search's page
    /// texts and the thumbnails at once, whatever still holds the reader (a
    /// closed window's views can outlive it). Closing again does nothing.
    func close() {
        #if os(iOS)
        listenForKnocks(false)
        #endif
        savePosition()
        search?.close()
        document = nil
        data = Data()
        thumbnails.removeAllObjects()
        outline = []
        outlinePageIndices = [:]
    }

    /// A reader for the file's new contents, opening where this one is, at
    /// the same zoom. This one is closed.
    func reopened(with data: Data, document: HayroDocument?, fileURL: URL?) -> ReaderModel {
        close()
        return ReaderModel(data: data, document: document, fileURL: fileURL, zoom: chosenZoom)
    }

    /// The view is about to make a jump that belongs in the history: keep
    /// where it leaves from, if it leaves the page.
    func didJump(from: PageDestination, to: PageDestination, across: CGFloat = 0) {
        guard from.pageIndex != to.pageIndex else { return }
        returnStack.append(from)
        returnAcross.append(across)
        if returnStack.count > Self.returnStackLimit {
            returnStack.removeFirst()
            returnAcross.removeFirst()
        }
        #if os(iOS)
        isChromeHidden = false   // so the way back shows
        #endif
    }

    func go(toPage index: Int) {
        view?.go(toPage: index, addsToHistory: true)
    }

    func go(to destination: PageDestination) {
        view?.go(to: destination, addsToHistory: true)
    }

    func returnToPrevious() {
        guard let destination = returnStack.popLast() else { return }
        view?.go(to: destination, addsToHistory: false, across: returnAcross.popLast())
    }

    func clearReturnStack() {
        returnStack.removeAll()
        returnAcross.removeAll()
    }

    #if os(iOS)
    /// Scrolls about a screenful. Not a jump, so it isn't added to the
    /// return history.
    func step(forward: Bool) {
        if view == nil { DebugLog.scroll("step skipped: no document view") }
        view?.step(forward: forward)
    }

    func lockCentre(_ locks: Bool) {
        isCentreLocked = locks
        view?.lockCentre(locks)
    }
    #endif

    // MARK: - Zoom

    func zoomIn() { view?.zoomIn() }
    func zoomOut() { view?.zoomOut() }
    func zoomToActualSize() { view?.zoomToActualSize() }
    func zoomToFit() { view?.zoomToFit() }

    #if os(iOS)
    // MARK: - Knock to scroll

    /// Every window's reader listens while it's active; knocks go to the one
    /// in the key window.
    func listenForKnocks(_ listens: Bool) {
        DebugLog.knock("listen \(listens), enabled \(knocks.isEnabled)")
        if listens {
            knocks.addListener(self, isKey: { [weak self] in self?.view?.window?.isKeyWindow == true }) {
                [weak self] knock in self?.step(forward: knock == .double)
            }
        } else {
            knocks.removeListener(self)
        }
    }
    #endif

    // MARK: - Helpers

    /// Kept, so reopening the page grid or scrolling back doesn't render again.
    /// `scale` is the display's pixels per point.
    func thumbnail(forPage index: Int, fitting size: CGSize, scale: CGFloat) async -> PlatformImage? {
        let key = "\(index) \(Int(size.width))x\(Int(size.height))@\(scale)" as NSString
        if let image = thumbnails.object(forKey: key) { return image }
        guard let document else { return nil }
        let inverts = invertsPages
        guard let image = await document.thumbnail(page: index, fitting: size, scale: scale, inverted: inverts)
        else { return nil }
        // Don't keep one drawn in the old colors.
        if inverts == invertsPages {
            thumbnails.setObject(image, forKey: key, cost: image.pixelCount)
        }
        return image
    }

    func pageIndex(of node: OutlineNode) -> Int? {
        outlinePageIndices[node.id]
    }

    /// The section the reader is in: the last entry, in reading order, that
    /// starts at or before the reading line (the current page, before there
    /// is a view), with the entries above it.
    func currentOutlinePath() -> [OutlineNode] {
        var path: [OutlineNode] = []
        var found: [OutlineNode] = []
        let viewport = view?.platformViewport()
        func visit(_ nodes: [OutlineNode]) -> Bool {
            for node in nodes {
                if let index = pageIndex(of: node) {
                    if let viewport, viewport.isUsable, let destination = node.destination, let origin = viewport.origin(for: destination) {
                        if viewport.layout.column(origin).y > viewport.column.origin.y + 1 { return false }
                    } else if index > currentPageIndex {
                        return false
                    }
                    found = path + [node]
                }
                path.append(node)
                defer { path.removeLast() }
                if !visit(node.children ?? []) { return false }
            }
            return true
        }
        _ = visit(outline)
        return found
    }

    /// The file's path with symbolic links resolved, so that one file has
    /// one key however it was reached (`/tmp` is `/private/tmp`).
    private var positionKey: String {
        fileURL?.resolvingSymlinksInPath().path(percentEncoded: false) ?? "untitled"
    }
}

/// Where each file was left, all under one key with the least recently read
/// dropped, so opening many files doesn't grow the defaults without end.
enum ReadingPositions {
    struct Position: Equatable {
        let pageIndex: Int
        /// In page space; nil when only the page is known.
        let point: CGPoint?
    }

    private static let key = "readingPositions"
    static let limit = 200
    /// A defaults suite the unit tests use instead of the standard
    /// defaults, each within its own task.
    @TaskLocal static var suiteName: String?

    static var defaults: UserDefaults {
        suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    static func position(for path: String) -> Position? {
        guard let entry = defaults.dictionary(forKey: key)?[path] as? [String: Double], let page = entry["page"]
        else { return nil }
        let point = entry["x"].flatMap { x in entry["y"].map { CGPoint(x: x, y: $0) } }
        return Position(pageIndex: Int(page), point: point)
    }

    static func save(_ position: Position, for path: String) {
        var positions = defaults.dictionary(forKey: key) as? [String: [String: Double]] ?? [:]
        var entry = ["page": Double(position.pageIndex), "time": Date.now.timeIntervalSinceReferenceDate]
        if let point = position.point {
            entry["x"] = point.x
            entry["y"] = point.y
        }
        positions[path] = entry
        if positions.count > limit,
           let oldest = positions.min(by: { $0.value["time"] ?? 0 < $1.value["time"] ?? 0 })?.key {
            positions[oldest] = nil
        }
        defaults.set(positions, forKey: key)
    }
}
