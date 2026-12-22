import AppKit
import Carbon.HIToolbox

enum KeybindItem: Equatable {
    case field(Action)
    case clear(Action)
}

@MainActor
final class KeybindsWindow: NSObject, NSWindowDelegate {
    private let view: KeybindsView
    private lazy var window = makeWindow("MiniRec Keybinds", KeybindsView.size, [.titled, .closable, .miniaturizable], view, self)

    init(_ app: App) {
        view = KeybindsView(app)
    }

    func open() {
        present(window)
    }

    func windowDidResignKey(_ notification: Notification) {
        view.stopCapture()
    }

    func windowWillClose(_ notification: Notification) {
        view.stopCapture()
        leaveDock()
    }
}

final class KeybindsView: ItemView<KeybindItem> {
    static let size = CGSize(width: 520, height: 444)

    private unowned let app: App
    private var capturing: Action?

    init(_ app: App) {
        self.app = app
        super.init(frame: CGRect(origin: .zero, size: Self.size))
    }

    required init?(coder: NSCoder) { nil }

    override func hit(_ point: CGPoint) -> KeybindItem? {
        for action in Action.allCases {
            let row = row(action)

            if field(row).contains(point) { return .field(action) }
            if clear(row).contains(point) { return .clear(action) }
        }

        return nil
    }

    override func enabled(_ item: KeybindItem) -> Bool {
        switch item {
        case .field: true
        case .clear(let action): app.settings.hotkeys[action] != nil && capturing == nil
        }
    }

    override func activate(_ item: KeybindItem) {
        attempt {
            switch item {
            case .field(let action):
                if capturing == nil { try app.suspendHotkeys(true) }

                capturing = action
            case .clear(let action):
                try app.apply(action, nil)
                try app.suspendHotkeys(false)
            }
        }
        needsDisplay = true
    }

    func stopCapture() {
        guard capturing != nil else { return }

        capturing = nil
        needsDisplay = true
        attempt { try app.suspendHotkeys(false) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard capturing != nil, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }

        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard let action = capturing else { return super.keyDown(with: event) }

        let hotkey = Hotkey(event)
        let available = HotkeyCenter.shared.available(hotkey)

        stopCapture()

        guard hotkey.key != kVK_Escape else { return }

        attempt {
            guard available else { throw Failure("\(hotkey.label) is already used by another app.") }
            guard hotkey.isSafe || confirm("While MiniRec is running, \(hotkey.label) won't type anything in any app.", "Use Anyway") else { return }

            try app.apply(action, hotkey)
            try app.suspendHotkeys(false)
        }

        needsDisplay = true
    }

    private func row(_ action: Action) -> CGRect {
        let top = 64 + CGFloat(action.rawValue) * 52

        return box(20, top, 500, top + 44)
    }

    private func field(_ row: CGRect) -> CGRect {
        box(row.maxX - 236, row.minY + 8, row.maxX - 52, row.maxY - 8)
    }

    private func clear(_ row: CGRect) -> CGRect {
        box(row.maxX - 44, row.minY + 8, row.maxX - 8, row.maxY - 8)
    }

    override func paint(_ p: Painter) {
        p.fill(bounds, Palette.background)
        p.text("Click a shortcut, then press the new keys. Esc cancels, × removes it.", .small, box(20, 16, 500, 36), Palette.muted)
        p.text("Shortcuts work everywhere, even while you play.", .small, box(20, 34, 500, 54), Palette.muted)

        for action in Action.allCases {
            let row = row(action)
            let field = field(row)
            let hotkey = app.settings.hotkeys[action]
            let active = capturing == action

            p.round(row, 8, Palette.panel)
            p.text(action.label, .body, box(row.minX + 16, row.minY, field.minX - 8, row.maxY), Palette.muted)
            p.round(field, 6, active ? Palette.accentDim : hovered(.field(action)) ? Palette.fieldHover : Palette.field)
            p.text(active ? "Press keys…" : hotkey?.label ?? "Not set", .button, field, active || hotkey != nil ? Palette.text : Palette.dim)
            p.button(clear(row), "×", enabled(.clear(action)), hovered(.clear(action)))
        }
    }
}
