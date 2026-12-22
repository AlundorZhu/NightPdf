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
    private(set) var currentPageIndex = 0
    /// Where jumps left from, most recent last.
    private(set) var returnStack: [PageDestination] = []
    /// The contents entry marked in the sidebar: the one last chosen there,
    /// until the reader moves on to another section.
    private(set) var currentEntry: OutlineEntry?
    /// The section on the reading line, which can't reach every entry (near
    /// the document's end).
    @ObservationIgnored private var entryOnReadingLine: OutlineEntry?
    #if os(iOS)
    /// Toggled by tapping the page. The Mac's toolbar and sidebar don't hide.
    var hidesBars = false
    /// See `DocumentView`.
    var isCentreLocked = false {
        didSet {
            view?.isCentreLocked = isCentreLocked
            didMove()
        }
    }
    private(set) var isOffCentre = false
    /// Whether the reader's window is in the foreground and active. Decides
    /// whether to listen for knocks.
    private(set) var isSceneActive = true
    #endif

    static let returnStackLimit = 50

    var pageCount: Int { document?.pageCount ?? 0 }
    var outline: [OutlineEntry] { document?.outline ?? [] }

    /// `document` is nil if the file doesn't open. `zoom` is a scale the
    /// reader chose in an earlier reader of the same file, nil for fit to
    /// width.
    init(document: HayroDocument?, fileURL: URL?, zoom: CGFloat? = nil) {
        self.fileURL = fileURL
        restoreZoom = zoom
        self.document = document
        search = document.map { DocumentSearch(document: $0) }
        guard document != nil else { return }
        search?.reveal = { [weak self] result in
            self?.view?.reveal(page: result.pageIndex, range: result.range)
        }
        search?.startPage = { [weak self] in self?.currentPageIndex ?? 0 }
        if let position = ReadingPositions.position(for: positionKey) {
            currentPageIndex = min(max(position.pageIndex, 0), pageCount - 1)
            restorePoint = position.pageIndex == currentPageIndex ? position.point : nil
        }
    }

    /// Opens `data` on the caller's thread (tests).
    convenience init(data: Data, fileURL: URL?, zoom: CGFloat? = nil) {
        self.init(document: try? HayroDocument(data: data), fileURL: fileURL, zoom: zoom)
    }

    /// Hands the document to a new view and reopens it where the reader left
    /// off. The layout is set before the restore, which it would replace.
    func attach(_ view: DocumentView, layout: PageLayout) {
        self.view = view
        view.document = document
        view.layoutMode = layout
        view.onPageChange = { [weak self] page in self?.pageDidChange(page) }
        view.onMove = { [weak self] in self?.didMove() }
        view.onJump = { [weak self] from, to in self?.didJump(from: from, to: to) }
        view.onSceneActivity = { [weak self] isActive in self?.sceneActivityChanged(isActive) }
        #if os(macOS)
        view.onClose = { [weak self] in self?.close() }
        #endif
        #if os(iOS)
        view.isCentreLocked = isCentreLocked
        view.onTouch = { [weak self] isDown in self?.knocks.touchChanged(isDown: isDown) }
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

    // MARK: - Navigation

    func pageDidChange(_ page: Int) {
        currentPageIndex = page
        didMove()
        // Pages change many times a second in a fast scroll; save once it settles.
        positionSave?.cancel()
        positionSave = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            savePosition()
        }
    }

    /// Marks the section the reader is in: the last entry, in reading order,
    /// that starts at or before the reading line (on or before the current
    /// page, before there is a view).
    private func didMove() {
        #if os(iOS)
        let isOffCentre = view?.isOffCentre ?? false
        if isOffCentre != self.isOffCentre { self.isOffCentre = isOffCentre }
        #endif
        let viewport = view?.platformViewport()
        let entry = outline.prefix { entry in
            guard let destination = entry.destination else { return true }
            guard let viewport, let origin = viewport.origin(for: destination) else {
                return destination.pageIndex <= currentPageIndex
            }
            return viewport.layout.column(origin).y <= viewport.column.origin.y + 1
        }.last { $0.destination != nil }
        guard entry != entryOnReadingLine else { return }
        entryOnReadingLine = entry
        currentEntry = entry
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
    /// (the core's parse and caches, the file's bytes) and the search's page
    /// texts at once, whatever still holds the reader (a closed window's views
    /// can outlive it). Closing again does nothing.
    func close() {
        #if os(iOS)
        listenForKnocks(false)
        #endif
        savePosition()
        search?.close()
        document = nil
    }

    /// A reader for the file's new contents, opening where this one is, at
    /// the same zoom. This one is closed.
    func reopened(with document: HayroDocument?, fileURL: URL?) -> ReaderModel {
        close()
        return ReaderModel(document: document, fileURL: fileURL, zoom: chosenZoom)
    }

    /// The view is about to make a jump that belongs in the history: keep
    /// where it leaves from, if it leaves the page.
    func didJump(from: PageDestination, to: PageDestination) {
        guard from.pageIndex != to.pageIndex else { return }
        returnStack.append(from)
        if returnStack.count > Self.returnStackLimit { returnStack.removeFirst() }
        #if os(iOS)
        hidesBars = false   // so the way back shows
        #endif
    }

    func go(toPage index: Int) {
        view?.go(toPage: index, addsToHistory: true)
    }

    func go(to entry: OutlineEntry) {
        guard let destination = entry.destination else { return }
        view?.go(to: destination, addsToHistory: true)
        currentEntry = entry
    }

    func returnToPrevious() {
        guard let destination = returnStack.popLast() else { return }
        view?.go(to: destination, addsToHistory: false)
    }

    func clearReturnStack() {
        returnStack.removeAll()
    }

    #if os(iOS)
    /// Scrolls about a screenful. Not a jump, so it isn't added to the
    /// return history.
    func step(forward: Bool) {
        if view == nil { DebugLog.scroll("step skipped: no document view") }
        view?.step(forward: forward)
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
