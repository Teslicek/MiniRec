import AppKit

enum Palette {
    static let background: UInt32 = 0x0f1012
    static let black: UInt32 = 0x000000
    static let panel: UInt32 = 0x18191d
    static let panelHover: UInt32 = 0x1b1c20
    static let button: UInt32 = 0x26282d
    static let buttonHover: UInt32 = 0x31333a
    static let text: UInt32 = 0xececef
    static let muted: UInt32 = 0x8e9099
    static let dim: UInt32 = 0x55575e
    static let red: UInt32 = 0xe5484d
    static let redHover: UInt32 = 0xf2656a
    static let accent: UInt32 = 0x3d7bfd
    static let accentHover: UInt32 = 0x5a8ffd
    static let accentDim: UInt32 = 0x2a4378
    static let trackOff: UInt32 = 0x3a3c43
    static let knob: UInt32 = 0xffffff
    static let knobDim: UInt32 = 0x9a9ca3
    static let field: UInt32 = 0x0c0d10
    static let fieldActive: UInt32 = 0x08090b
    static let fieldHover: UInt32 = 0x111215
}

private let fieldPadding: CGFloat = 10
private let chevronZone: CGFloat = 28

struct TextStyle {
    let font: NSFont
    let paragraph: NSParagraphStyle

    init(_ size: CGFloat, _ weight: NSFont.Weight, _ alignment: NSTextAlignment) {
        let style = NSMutableParagraphStyle()

        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        style.allowsDefaultTighteningForTruncation = true
        font = .systemFont(ofSize: size, weight: weight)
        paragraph = style
    }

    static let large = TextStyle(26, .semibold, .left)
    static let body = TextStyle(13.5, .regular, .left)
    static let bodyRight = TextStyle(13.5, .regular, .right)
    static let field = TextStyle(14, .regular, .right)
    static let button = TextStyle(13, .semibold, .center)
    static let small = TextStyle(11.5, .regular, .left)
    static let smallCenter = TextStyle(11.5, .regular, .center)
}

func box(_ left: CGFloat, _ top: CGFloat, _ right: CGFloat, _ bottom: CGFloat) -> CGRect {
    CGRect(x: left, y: top, width: right - left, height: bottom - top)
}

func fieldTextArea(_ r: CGRect) -> CGRect {
    r.insetBy(dx: fieldPadding, dy: 0)
}

func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
}

struct Painter {
    func fill(_ r: CGRect, _ hex: UInt32) {
        color(hex).setFill()
        r.fill()
    }

    func round(_ r: CGRect, _ radius: CGFloat, _ hex: UInt32) {
        let limit = min(radius, r.width / 2, r.height / 2)

        color(hex).setFill()
        NSBezierPath(roundedRect: r, xRadius: limit, yRadius: limit).fill()
    }

    func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ hex: UInt32) {
        color(hex).setFill()
        NSBezierPath(ovalIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)).fill()
    }

    func text(_ text: String, _ style: TextStyle, _ r: CGRect, _ hex: UInt32) {
        guard r.width > 0 else { return }

        let height = ceil(style.font.ascender - style.font.descender)
        let line = CGRect(x: r.minX, y: r.midY - height / 2, width: r.width, height: height)

        NSAttributedString(string: text, attributes: [.font: style.font, .paragraphStyle: style.paragraph, .foregroundColor: color(hex)])
            .draw(with: line, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    func symbol(_ name: String, _ r: CGRect, _ hex: UInt32) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular).applying(.init(paletteColors: [color(hex)]))

        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else { return }

        let size = image.size

        image.draw(in: CGRect(x: r.midX - size.width / 2, y: r.midY - size.height / 2, width: size.width, height: size.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    func button(_ r: CGRect, _ label: String, _ enabled: Bool, _ hovered: Bool) {
        round(r, 6, enabled && hovered ? Palette.buttonHover : Palette.button)
        text(label, .button, r, enabled ? Palette.text : Palette.dim)
    }

    func iconButton(_ r: CGRect, _ name: String, _ hovered: Bool) {
        if hovered {
            round(r, 6, Palette.buttonHover)
        }

        symbol(name, r, Palette.text)
    }

    func dropdown(_ r: CGRect, _ value: String, _ active: Bool, _ hovered: Bool) {
        round(r, 6, hovered ? Palette.buttonHover : Palette.button)
        text(value, .body, box(r.minX + fieldPadding, r.minY, r.maxX - chevronZone, r.maxY), active ? Palette.text : Palette.dim)
        text("▾", .button, box(r.maxX - chevronZone, r.minY, r.maxX - 4, r.maxY), active ? Palette.muted : Palette.dim)
    }

    func field(_ r: CGRect, _ value: String, _ enabled: Bool, _ hovered: Bool, _ editing: Bool) {
        round(r, 6, editing ? Palette.fieldActive : enabled && hovered ? Palette.fieldHover : Palette.field)

        if !editing {
            text(value, .field, fieldTextArea(r), enabled ? Palette.text : Palette.dim)
        }
    }

    func primaryButton(_ r: CGRect, _ label: String, _ enabled: Bool, _ hovered: Bool) {
        round(r, 6, !enabled ? Palette.accentDim : hovered ? Palette.accentHover : Palette.accent)
        text(label, .button, r, enabled ? Palette.knob : Palette.knobDim)
    }

    func toggle(_ track: CGRect, _ on: Bool, _ enabled: Bool) {
        let radius = track.height / 2

        round(track, radius, !on ? Palette.trackOff : enabled ? Palette.accent : Palette.accentDim)
        circle(on ? track.maxX - radius : track.minX + radius, track.midY, radius - 3, enabled ? Palette.knob : Palette.knobDim)
    }

    func offset(_ x: CGFloat, _ y: CGFloat, _ body: () -> Void) {
        let transform = NSAffineTransform()

        NSGraphicsContext.saveGraphicsState()
        transform.translateX(by: x, yBy: y)
        transform.concat()
        body()
        NSGraphicsContext.restoreGraphicsState()
    }
}
