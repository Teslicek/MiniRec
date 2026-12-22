import AppKit

class ItemView<Item: Equatable>: NSView {
    private(set) var hover: Item?
    private(set) var editing: Item?
    private var pressed: Item?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func hit(_ point: CGPoint) -> Item? { nil }
    func enabled(_ item: Item) -> Bool { true }
    func activate(_ item: Item) {}
    func paint(_ p: Painter) {}
    func moved(_ point: CGPoint) {}

    override func draw(_ dirtyRect: NSRect) {
        paint(Painter())
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInActiveApp, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }

    func hovered(_ item: Item) -> Bool {
        hover == item && enabled(item)
    }

    func clearHover() {
        hover = nil
        needsDisplay = true
    }

    func location(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    override func mouseMoved(with event: NSEvent) {
        track(event)
    }

    override func mouseEntered(with event: NSEvent) {
        track(event)
    }

    override func mouseDragged(with event: NSEvent) {
        track(event)
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
        NSCursor.arrow.set()
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressed = hit(location(event)).flatMap { enabled($0) ? $0 : nil }
    }

    override func mouseUp(with event: NSEvent) {
        let target = pressed

        pressed = nil

        if let target, hit(location(event)) == target {
            activate(target)
        }
    }

    private func track(_ event: NSEvent) {
        let point = location(event)
        let item = hit(point)

        moved(point)

        if item != hover {
            hover = item
            needsDisplay = true
        }

        updateCursor()
    }

    func updateCursor() {
        (hover.map(enabled) == true ? NSCursor.pointingHand : .arrow).set()
    }

    func edit(_ item: Item, _ area: CGRect, _ text: String, done: @escaping (String) -> Void) {
        editing = item
        needsDisplay = true

        let field = InlineEdit(area, text) { [weak self] result in
            guard let self else { return }

            editing = nil
            needsDisplay = true

            if window?.firstResponder is NSText || window?.firstResponder === window {
                window?.makeFirstResponder(self)
            }

            if let result {
                done(result)
            }
        }

        addSubview(field)
        window?.makeFirstResponder(field)
    }

    func cancelEdit() {
        subviews.compactMap { $0 as? InlineEdit }.forEach { $0.finish(nil) }
    }
}

final class InlineEdit: NSTextField, NSTextFieldDelegate {
    private var done: ((String?) -> Void)?

    init(_ area: CGRect, _ text: String, done: @escaping (String?) -> Void) {
        let style = TextStyle.field
        let height = ceil(style.font.ascender - style.font.descender)

        self.done = done
        super.init(frame: CGRect(x: area.minX, y: area.midY - height / 2, width: area.width, height: height))
        stringValue = text
        font = style.font
        alignment = .right
        textColor = color(Palette.text)
        backgroundColor = color(Palette.fieldActive)
        isBordered = false
        focusRingType = .none
        usesSingleLineMode = true
        cell?.isScrollable = true
        delegate = self
    }

    required init?(coder: NSCoder) { nil }

    func finish(_ text: String?) {
        guard let done else { return }

        self.done = nil
        removeFromSuperview()
        done(text)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        finish(stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(insertNewline(_:)): finish(stringValue)
        case #selector(cancelOperation(_:)): finish(nil)
        default: return false
        }

        return true
    }
}
