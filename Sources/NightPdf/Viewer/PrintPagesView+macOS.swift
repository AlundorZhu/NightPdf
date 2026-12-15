//
//  PrintPagesView+macOS.swift
//  NightPdf
//

#if os(macOS)
import AppKit

/// Printing on the Mac: the file's own pages in their original colors (never
/// night pages), each fitted to the paper and turned to match its
/// orientation, from a sheet on the reader's window.
enum MacPrinting {
    /// The jobs whose sheets are up, by window; another request in a window
    /// with one up is ignored (other windows print as usual).
    private static var jobs: [ObjectIdentifier: PrintJob] = [:]

    static func isPrinting(in window: NSWindow) -> Bool {
        jobs[ObjectIdentifier(window)] != nil
    }

    static func print(data: Data, jobName: String, window: NSWindow?, printInfo: NSPrintInfo = .shared) {
        guard let window else {
            operation(data: data, jobName: jobName, printInfo: printInfo)?.run()
            return
        }
        let key = ObjectIdentifier(window)
        guard jobs[key] == nil, let operation = operation(data: data, jobName: jobName, printInfo: printInfo) else { return }
        // The sheet runs after this returns.
        let job = PrintJob { Self.jobs[key] = nil }
        jobs[key] = job
        operation.runModal(for: window, delegate: job,
                           didRun: #selector(PrintJob.printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
    }

    /// The print operation for a file's pages; nil when it has none that can
    /// be drawn. Margins are the printer's imageable area.
    static func operation(data: Data, jobName: String, printInfo: NSPrintInfo = .shared) -> NSPrintOperation? {
        let info = printInfo.copy() as! NSPrintInfo
        let paper = info.paperSize
        let imageable = info.imageablePageBounds
        if paper.width > 0, paper.height > 0, !imageable.isEmpty {
            info.leftMargin = max(imageable.minX, 0)
            info.bottomMargin = max(imageable.minY, 0)
            info.rightMargin = max(paper.width - imageable.maxX, 0)
            info.topMargin = max(paper.height - imageable.maxY, 0)
        }
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
        guard let view = PrintPagesView(data: data, printInfo: info) else { return nil }
        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.jobTitle = jobName
        return operation
    }
}

/// Hears when a print sheet is done.
private final class PrintJob: NSObject {
    private let finished: () -> Void

    init(finished: @escaping () -> Void) {
        self.finished = finished
    }

    @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool,
                                    contextInfo: UnsafeMutableRawPointer?) {
        finished()
    }
}

/// The pages to print, one per sheet: drawn as vectors by CoreGraphics. A
/// page with annotations (highlights, notes, filled-in forms), which
/// CoreGraphics leaves out, is printed from hayro's 300 dpi render instead,
/// as is every page of a file CoreGraphics can't read.
final class PrintPagesView: NSView {
    let pageCount: Int
    private let pdf: CGPDFDocument?
    private let data: Data
    private let printInfo: NSPrintInfo
    private lazy var hayro: HayroDocument? = try? HayroDocument(data: data)

    /// Raster pages: pixels per point, and the most pixels along a side.
    static let rasterScale: CGFloat = 300 / 72
    static let rasterLimit: CGFloat = 8192

    init?(data: Data, printInfo: NSPrintInfo) {
        self.data = data
        self.printInfo = printInfo
        let pdf = CGDataProvider(data: data as CFData).flatMap(CGPDFDocument.init)
        if let pdf, pdf.numberOfPages > 0, !pdf.isEncrypted || pdf.isUnlocked {
            self.pdf = pdf
            pageCount = pdf.numberOfPages
        } else {
            self.pdf = nil
            pageCount = (try? HayroDocument(data: data))?.pageCount ?? 0
        }
        guard pageCount > 0 else { return nil }
        super.init(frame: .zero)
        setFrameSize(paperArea)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The printable part of a sheet, in points.
    private var paperArea: CGSize {
        // Only this view's operation: another window's sheet may be up.
        let current = NSPrintOperation.current
        let info = current?.view === self ? current?.printInfo ?? printInfo : printInfo
        return CGSize(width: max(info.paperSize.width - info.leftMargin - info.rightMargin, 1),
                      height: max(info.paperSize.height - info.topMargin - info.bottomMargin, 1))
    }

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        let area = paperArea
        setFrameSize(CGSize(width: area.width, height: area.height * CGFloat(pageCount)))
        range.pointee = NSRange(location: 1, length: pageCount)
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect {
        let area = paperArea
        return NSRect(x: 0, y: CGFloat(page - 1) * area.height, width: area.width, height: area.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for page in 1...pageCount {
            let rect = rectForPage(page)
            guard rect.intersects(dirtyRect) else { continue }
            context.saveGState()
            context.clip(to: rect)
            if let pdf, let pdfPage = pdf.page(at: page), !Self.hasAnnotations(pdfPage) {
                Self.draw(pdfPage, in: rect, context: context)
            } else {
                drawRaster(page - 1, in: rect, context: context)
            }
            context.restoreGState()
        }
    }

    /// A page as vectors, its crop box fitted to `rect`.
    private static func draw(_ page: CGPDFPage, in rect: CGRect, context: CGContext) {
        let crop = page.getBoxRect(.cropBox)
        guard crop.width > 0, crop.height > 0 else { return }
        let rotation = ((Int(page.rotationAngle) % 360) + 360) % 360
        let shown = rotation % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
        let turn = (rotation + quarterTurn(for: shown, in: rect)) % 360
        let size = turn % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
        let scale = min(rect.width / size.width, rect.height / size.height)
        context.translateBy(x: rect.midX, y: rect.midY)
        context.scaleBy(x: scale, y: scale)
        // /Rotate turns the page clockwise.
        context.rotate(by: -CGFloat(turn) * .pi / 180)
        context.translateBy(x: -crop.midX, y: -crop.midY)
        context.clip(to: crop)
        context.drawPDFPage(page)
    }

    /// A page as hayro prints it (with the annotations meant for print), at 300 dpi.
    private func drawRaster(_ index: Int, in rect: CGRect, context: CGContext) {
        guard let hayro, hayro.pages.indices.contains(index) else { return }
        let shown = hayro.pages[index].size
        guard shown.width > 0, shown.height > 0 else { return }
        let pixels = min(Self.rasterScale, Self.rasterLimit / max(shown.width, shown.height))
        let tile = HayroDocument.Tile(pageIndex: index, scale: pixels, origin: .zero,
                                      width: Int((shown.width * pixels).rounded(.up)),
                                      height: Int((shown.height * pixels).rounded(.up)), night: false,
                                      output: .print)
        guard let image = hayro.renderTile(tile) else { return }
        let turn = Self.quarterTurn(for: shown, in: rect)
        let size = turn == 0 ? shown : CGSize(width: shown.height, height: shown.width)
        let scale = min(rect.width / size.width, rect.height / size.height)
        context.interpolationQuality = .high
        context.translateBy(x: rect.midX, y: rect.midY)
        context.scaleBy(x: scale, y: scale)
        context.rotate(by: -CGFloat(turn) * .pi / 180)
        context.draw(image, in: CGRect(x: -shown.width / 2, y: -shown.height / 2, width: shown.width, height: shown.height))
    }

    /// 90 when a page shown at `size` should turn to suit the paper's
    /// orientation (a landscape page on portrait paper), else 0.
    private static func quarterTurn(for size: CGSize, in rect: CGRect) -> Int {
        let pageLandscape = size.width > size.height
        let paperLandscape = rect.width > rect.height
        return size.width != size.height && rect.width != rect.height && pageLandscape != paperLandscape ? 90 : 0
    }

    /// Whether a page has annotations to print besides links (CoreGraphics
    /// draws none of them).
    static func hasAnnotations(_ page: CGPDFPage) -> Bool {
        guard let dictionary = page.dictionary else { return false }
        var annotations: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Annots", &annotations), let annotations else { return false }
        for index in 0..<CGPDFArrayGetCount(annotations) {
            var annotation: CGPDFDictionaryRef?
            var subtype: UnsafePointer<CChar>?
            guard CGPDFArrayGetDictionary(annotations, index, &annotation), let annotation,
                  CGPDFDictionaryGetName(annotation, "Subtype", &subtype), let subtype
            else { continue }
            let name = String(cString: subtype)
            var flags: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(annotation, "F", &flags)
            // Links and pop-up notes draw nothing; only annotations with the
            // Print flag and without Hidden print.
            if name != "Link", name != "Popup", flags & 2 == 0, flags & 4 != 0 { return true }
        }
        return false
    }
}
#endif
