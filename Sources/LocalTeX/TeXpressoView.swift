import AppKit

/// A continuous, top-down preview. Only pages intersecting the clip view request
/// a raster. The last frame remains on screen while its replacement is rendered.
@MainActor
final class TeXpressoView: NSScrollView {
    var onPageRequest: ((Int, Int) -> Void)?
    var onPageChange: ((Int) -> Void)?
    var onInverse: ((Int, CGPoint) -> Void)?
    var onScaleChange: ((CGFloat) -> Void)?
    private(set) var currentPage = 0
    private(set) var scale: CGFloat = 1
    var darkMode = false {
        didSet {
            guard darkMode != oldValue else { return }
            if darkMode { wantsLayer = true }
            appearance = darkMode ? NSAppearance(named: .aqua) : nil
            contentFilters = darkMode ? [PreviewPDFView.makeDarkPageFilter()] : []
            backgroundColor = darkMode ? NSColor(white: 0.99, alpha: 1) : AppPalette.preview
        }
    }

    private let canvas = Canvas()
    private let gap: CGFloat = 14
    private var paper: [Int: CGRect] = [:]
    private var frames: [CGRect] = []
    private var images: [Int: NSImage] = [:]
    private var requestedWidth: [Int: Int] = [:]
    private var pageSlots = 0
    private var complete = false
    private var fitting = true
    private var resizing = false
    private var viewportSize: CGSize = .zero
    private var marker: (page: Int, point: CGPoint)?
    private var highlightTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        borderType = .noBorder
        backgroundColor = AppPalette.preview
        documentView = canvas
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateVisiblePages),
                                               name: NSView.boundsDidChangeNotification, object: contentView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        if contentView.bounds.size != viewportSize { arrangePages() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateVisiblePages()
    }

    func reset() {
        clearMarker()
        currentPage = 0
        pageSlots = 0
        complete = false
        fitting = true
        paper.removeAll()
        images.removeAll()
        requestedWidth.removeAll()
        frames.removeAll()
        canvas.setFrameSize(.zero)
    }

    func invalidatePages() {
        clearMarker()
        requestedWidth.removeAll()
        updateVisiblePages()
    }

    func updateCount(_ count: Int, complete: Bool) {
        guard count >= 0 else { return }
        self.complete = complete
        // Leave one scrollable placeholder beyond the compiled prefix. A new
        // pass can start with zero known pages while the user is reading page 20.
        let slots = complete ? count : max(pageSlots, count + 1)
        if slots < pageSlots {
            paper = paper.filter { $0.key < slots }
            images = images.filter { $0.key < slots }
            requestedWidth = requestedWidth.filter { $0.key < slots }
        }
        if slots != pageSlots {
            pageSlots = slots
            arrangePages()
        } else {
            updateVisiblePages()
        }
    }

    // A render can still be queued when the user scrolls past the page.
    func wantsPage(_ page: Int) -> Bool { requestedWidth[page] != nil }

    func display(_ image: NSImage, page: Int, bounds: CGRect) {
        guard wantsPage(page), !bounds.isEmpty, !bounds.isInfinite else { return }
        images[page] = image
        if paper[page] != bounds {
            paper[page] = bounds
            arrangePages()
        }
        if frames.indices.contains(page) { canvas.setNeedsDisplay(frames[page]) }
    }

    private func arrangePages(around anchor: CGPoint? = nil, zoom: CGFloat? = nil) {
        let viewport = contentView.bounds
        guard !resizing, !viewport.isEmpty else { return }
        resizing = true
        viewportSize = viewport.size
        let point = anchor ?? CGPoint(x: viewport.midX, y: viewport.minY + min(50, viewport.height / 2))
        let page = pageIndex(at: point.y)
        let before = frames.indices.contains(page) ? frames[page] : nil
        let estimate = paper[0]?.size ?? CGSize(width: 612, height: 792)
        let widest = max(estimate.width, paper.values.lazy.map(\.width).max() ?? 0)
        let previousScale = scale
        if fitting { scale = max(0.05, (viewport.width - 2 * gap) / widest) }
        else if let zoom { scale = min(5, max(0.1, zoom)) }

        // A fractional rounding error here can add a horizontal scrollbar in Fit mode.
        let width = fitting && scale > 0.05 ? viewport.width : max(viewport.width, widest * scale + 2 * gap)
        var y = gap
        frames = (0..<pageSlots).map { index in
            let size = paper[index]?.size ?? estimate
            defer { y += size.height * scale + gap }
            return CGRect(x: (width - size.width * scale) / 2, y: y,
                          width: size.width * scale, height: size.height * scale)
        }
        canvas.setFrameSize(CGSize(width: width, height: max(y, viewport.height)))
        canvas.needsDisplay = true

        // Preserve the paper coordinates under the cursor across zoom, resize
        // and discovery of page sizes different from the initial estimate.
        if let before, frames.indices.contains(page) {
            let after = frames[page]
            let x = after.minX + (point.x - before.minX) * after.width / before.width
            let y = after.minY + (point.y - before.minY) * after.height / before.height
            let keepTop = fitting && viewport.minY == 0 && anchor == nil
            scroll(to: viewport.offsetBy(dx: x - point.x, dy: keepTop ? 0 : y - point.y))
        }
        resizing = false
        if abs(previousScale - scale) > 0.0001 { onScaleChange?(scale) }
        updateVisiblePages()
    }

    private func pageIndex(at y: CGFloat) -> Int {
        var low = 0, high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].maxY + gap / 2 < y { low = mid + 1 }
            else { high = mid }
        }
        return min(low, max(0, frames.count - 1))
    }

    @objc private func updateVisiblePages() {
        let viewport = contentView.bounds
        guard !resizing, !frames.isEmpty, !viewport.isEmpty else { return }
        let page = pageIndex(at: viewport.midY)
        if page != currentPage {
            currentPage = page
            onPageChange?(page)
        }
        let first = pageIndex(at: viewport.minY), last = pageIndex(at: viewport.maxY)
        // Keep one neighbor on each side for short back-and-forth scrolls.
        let keep = (first - 1)...(last + 1)
        images = images.filter { keep.contains($0.key) }
        requestedWidth = requestedWidth.filter { keep.contains($0.key) }
        guard let onPageRequest else { return }
        let backing = window?.backingScaleFactor ?? 2
        for index in first...last where frames[index].intersects(viewport) {
            let width = min(4096, max(1, Int(ceil(frames[index].width * backing))))
            if requestedWidth[index] != width {
                requestedWidth[index] = width
                onPageRequest(index, width)
            }
        }
    }

    func go(to page: Int, point: CGPoint? = nil) {
        guard page >= 0 else { return }
        if page >= pageSlots && !complete { updateCount(page, complete: false) }
        guard frames.indices.contains(page) else { return }
        clearMarker()
        let frame = frames[page]
        var viewport = contentView.bounds
        if let point {
            let target = canvasPoint(point, page: page)
            viewport.origin.x = target.x - viewport.width / 2
            viewport.origin.y = target.y - viewport.height / 2
            marker = (page, point)
            canvas.setNeedsDisplay(frame)
            highlightTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { self?.clearMarker() }
            }
        } else {
            viewport.origin.y = min(frame.minY - gap, frame.midY - viewport.height / 2)
        }
        scroll(to: viewport)
        updateVisiblePages()
    }

    private func scroll(to viewport: CGRect) {
        contentView.scroll(to: contentView.constrainBoundsRect(viewport).origin)
        reflectScrolledClipView(contentView)
    }

    func zoomIn() { zoom(by: 1.2) }
    func zoomOut() { zoom(by: 1 / 1.2) }
    func fitWidth() {
        fitting = true
        arrangePages()
    }

    private func zoom(by factor: CGFloat, around point: CGPoint? = nil) {
        let viewport = contentView.bounds
        fitting = false
        let center = CGPoint(x: viewport.midX, y: viewport.midY)
        arrangePages(around: point ?? center, zoom: scale * factor)
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.control) else { return super.scrollWheel(with: event) }
        guard event.momentumPhase.isEmpty, event.scrollingDeltaY != 0 else { return }
        let units = event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 24 : 1)
        zoom(by: pow(1.14, min(4, max(-4, units))), around: canvas.convert(event.locationInWindow, from: nil))
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + event.magnification, around: canvas.convert(event.locationInWindow, from: nil))
    }

    private func canvasPoint(_ point: CGPoint, page: Int) -> CGPoint {
        let origin = paper[page]?.origin ?? .zero
        return CGPoint(x: frames[page].minX + (point.x - origin.x) * scale,
                       y: frames[page].minY + (point.y - origin.y) * scale)
    }

    private func inverse(at point: CGPoint) {
        let page = pageIndex(at: point.y)
        guard images[page] != nil, let bounds = paper[page], frames.indices.contains(page),
              frames[page].contains(point) else { return }
        onInverse?(page, CGPoint(x: bounds.minX + (point.x - frames[page].minX) / scale,
                                 y: bounds.minY + (point.y - frames[page].minY) / scale))
    }

    private func clearMarker() {
        highlightTask?.cancel()
        if let marker, frames.indices.contains(marker.page) { canvas.setNeedsDisplay(frames[marker.page]) }
        marker = nil
    }

    private func drawPages(in region: CGRect) {
        guard !frames.isEmpty else { return }
        for page in pageIndex(at: region.minY)...pageIndex(at: region.maxY) {
            let frame = frames[page]
            NSGraphicsContext.saveGraphicsState()
            if !darkMode {
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.14)
                shadow.shadowOffset = NSSize(width: 0, height: -1)
                shadow.shadowBlurRadius = 4
                shadow.set()
            }
            NSColor.white.setFill()
            frame.fill()
            NSGraphicsContext.restoreGraphicsState()
            images[page]?.draw(in: frame, from: .zero, operation: .sourceOver,
                               fraction: 1, respectFlipped: true, hints: nil)
            guard let marker, marker.page == page else { continue }
            let point = canvasPoint(marker.point, page: page)
            let band = CGRect(x: frame.minX, y: point.y - 10 * scale, width: frame.width, height: 13 * scale)
            AppPalette.pdfLightHighlight.fill.setFill()
            band.intersection(frame).fill()
            AppPalette.pdfLightHighlight.accent.setFill()
            NSBezierPath(ovalIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)).fill()
        }
    }

    private final class Canvas: NSView {
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            (enclosingScrollView as? TeXpressoView)?.drawPages(in: dirtyRect)
        }

        override func mouseDown(with event: NSEvent) {
            guard event.clickCount == 2 || event.modifierFlags.contains(.command) else { return }
            (enclosingScrollView as? TeXpressoView)?.inverse(at: convert(event.locationInWindow, from: nil))
        }
    }
}
