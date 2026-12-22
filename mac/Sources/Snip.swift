import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers

private let minimumSelection: CGFloat = 4

private final class SnipPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class Snip {
    private static var current: Snip?
    private static var opening = false

    fileprivate let shot: CGImage
    fileprivate let bounds: CGRect
    fileprivate var selection: CGRect?
    private let folder: URL
    private var panels: [NSPanel] = []

    static func open(_ folder: URL) async throws {
        guard current == nil, !opening else { return }

        opening = true
        defer { opening = false }

        _ = try await shareable()

        let bounds = NSScreen.screens.map { flipped($0.frame) }.reduce(CGRect.null) { $0.union($1) }
        let snip = try await Snip(SCScreenshotManager.captureImage(in: bounds), bounds, folder)

        current = snip
        snip.show()
    }

    private init(_ shot: CGImage, _ bounds: CGRect, _ folder: URL) {
        self.shot = shot
        self.bounds = bounds
        self.folder = folder
    }

    private func show() {
        for screen in NSScreen.screens {
            let panel = SnipPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)

            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.animationBehavior = .none
            panel.isReleasedWhenClosed = false
            panel.contentView = SnipView(self, flipped(screen.frame))
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            panels.append(panel)
        }

        panels.first { $0.frame.contains(NSEvent.mouseLocation) }?.makeKey()
        NSCursor.crosshair.set()
    }

    fileprivate func select(_ anchor: CGPoint, _ cursor: CGPoint) {
        selection = CGRect(x: min(anchor.x, cursor.x), y: min(anchor.y, cursor.y), width: abs(anchor.x - cursor.x), height: abs(anchor.y - cursor.y)).intersection(bounds)
        panels.forEach { $0.contentView?.needsDisplay = true }
    }

    fileprivate func close() {
        Self.current = nil
        panels.forEach { $0.close() }
        panels = []
        NSCursor.arrow.set()
    }

    fileprivate func finish() {
        close()
        attempt {
            let scale = CGFloat(shot.width) / bounds.width
            let area = selection.flatMap { $0.width >= minimumSelection && $0.height >= minimumSelection ? $0 : nil } ?? bounds
            let pixels = CGRect(x: (area.minX - bounds.minX) * scale, y: (area.minY - bounds.minY) * scale, width: area.width * scale, height: area.height * scale).integral
            let data = NSMutableData()

            guard let image = shot.cropping(to: pixels), let png = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
                throw Failure("Cannot save the screenshot")
            }

            CGImageDestinationAddImage(png, image, nil)

            guard CGImageDestinationFinalize(png) else { throw Failure("Cannot save the screenshot") }

            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(data as Data, forType: .png)
            try createFolder(folder)
            try data.write(to: recordingURL(folder, "Screenshot ", "png"))
        }
    }
}

private func flipped(_ frame: CGRect) -> CGRect {
    CGRect(x: frame.minX, y: NSScreen.screens[0].frame.height - frame.maxY, width: frame.width, height: frame.height)
}

private final class SnipView: NSView {
    private let snip: Snip
    private let area: CGRect
    private var anchor: CGPoint?

    init(_ snip: Snip, _ area: CGRect) {
        self.snip = snip
        self.area = area
        super.init(frame: CGRect(origin: .zero, size: area.size))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.crosshair.set()
    }

    override func draw(_ dirtyRect: NSRect) {
        let whole = CGRect(x: snip.bounds.minX - area.minX, y: snip.bounds.minY - area.minY, width: snip.bounds.width, height: snip.bounds.height)
        let image = NSImage(cgImage: snip.shot, size: whole.size)

        image.draw(in: whole, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        NSColor.black.withAlphaComponent(0.6).setFill()

        guard let selection = snip.selection?.offsetBy(dx: -area.minX, dy: -area.minY) else {
            return bounds.fill(using: .sourceOver)
        }

        let dim = NSBezierPath(rect: bounds)

        dim.append(NSBezierPath(rect: selection))
        dim.windingRule = .evenOdd
        dim.fill()
        NSColor.white.setStroke()
        NSBezierPath(rect: selection.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }

    private func point(_ event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)

        return CGPoint(x: local.x + area.minX, y: local.y + area.minY)
    }

    override func mouseDown(with event: NSEvent) {
        anchor = point(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if let anchor { snip.select(anchor, point(event)) }
    }

    override func mouseUp(with event: NSEvent) {
        if anchor != nil { snip.finish() }
    }

    override func rightMouseUp(with event: NSEvent) {
        snip.close()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { snip.close() }
    }
}
