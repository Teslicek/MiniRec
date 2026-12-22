import AppKit

private let previewArea = box(20, 20, 700, 402)
private let folderRow = box(20, 698, 700, 742)
private let replayRow = settingRow(1, 3)
private let deviceLabelWidth: CGFloat = 112
private let toggleWidth: CGFloat = 72

enum Element: CaseIterable {
    case record, trim, compress, keybinds, latest, monitor, output, fpsPresets, fps, bitrateUnit, bitrate
    case systemToggle, systemDevice, micToggle, micDevice, cursor, replayToggle, replayLength, replayUnit, folderChange, folderOpen

    var rect: CGRect {
        switch self {
        case .record: box(20, 418, 76, 474)
        case .trim: box(606, 428, 700, 464)
        case .compress: box(486, 428, 600, 464)
        case .keybinds: box(390, 428, 480, 464)
        case .latest: box(300, 705, 548, 735)
        case .monitor: dropdownRect(settingRow(0, 0))
        case .output: dropdownRect(settingRow(0, 1))
        case .fps: fieldRect(settingRow(0, 2))
        case .fpsPresets: pillRect(settingRow(0, 2))
        case .bitrate: fieldRect(settingRow(0, 3))
        case .bitrateUnit: pillRect(settingRow(0, 3))
        case .systemDevice: deviceRect(settingRow(1, 0))
        case .systemToggle: rightZone(settingRow(1, 0))
        case .micDevice: deviceRect(settingRow(1, 1))
        case .micToggle: rightZone(settingRow(1, 1))
        case .cursor: rightZone(settingRow(1, 2))
        case .replayLength: box(replayRow.minX + 112, replayRow.minY + 8, replayRow.minX + 176, replayRow.maxY - 8)
        case .replayUnit: box(replayRow.minX + 182, replayRow.minY + 8, replayRow.minX + 252, replayRow.maxY - 8)
        case .replayToggle: rightZone(replayRow)
        case .folderChange: box(554, 705, 622, 735)
        case .folderOpen: box(628, 705, 693, 735)
        }
    }

    var worksWhileRecording: Bool {
        [.record, .trim, .compress, .keybinds, .latest, .folderOpen, .replayToggle, .replayLength, .replayUnit].contains(self)
    }
}

final class MainView: ItemView<Element> {
    static let size = CGSize(width: 720, height: 762)

    private unowned let app: App
    private let preview = PassiveView()

    init(_ app: App) {
        self.app = app
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        preview.host(app.sink.layer)
        addSubview(preview)
    }

    required init?(coder: NSCoder) { nil }

    func placePreview(_ size: (width: Int, height: Int), visible: Bool) {
        let scale = min(previewArea.width / CGFloat(size.width), previewArea.height / CGFloat(size.height))
        let fitted = CGSize(width: CGFloat(size.width) * scale, height: CGFloat(size.height) * scale)

        preview.frame = CGRect(x: previewArea.midX - fitted.width / 2, y: previewArea.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
        preview.isHidden = !visible
        needsDisplay = true
    }

    override func hit(_ point: CGPoint) -> Element? {
        Element.allCases.first { $0.rect.contains(point) }
    }

    override func enabled(_ element: Element) -> Bool {
        app.recording == nil || element.worksWhileRecording
    }

    override func activate(_ element: Element) {
        app.activate(element)
    }

    override func paint(_ p: Painter) {
        let settings = app.settings

        p.fill(bounds, Palette.background)
        p.round(previewArea, 12, Palette.black)
        recordBar(p)
        selector(p, .monitor, settingRow(0, 0), "Capture", app.captureLabel)
        selector(p, .output, settingRow(0, 1), "Output", outputLabel(settings.output))

        if let note = app.programNote, app.session == nil {
            p.text(note, .button, box(previewArea.minX, previewArea.midY - 30, previewArea.maxX, previewArea.midY), Palette.text)
            p.text("The preview starts when its window is open again.", .smallCenter, box(previewArea.minX, previewArea.midY, previewArea.maxX, previewArea.midY + 24), Palette.muted)
        }

        numberRow(p, .fps, .fpsPresets, settingRow(0, 2), "Frame rate", "\(settings.fps)", "FPS")
        numberRow(p, .bitrate, .bitrateUnit, settingRow(0, 3), "Bitrate", Units.amount(settings.bitrate, settings.bitrateUnit), settings.bitrateUnit.rawValue)
        device(p, .systemDevice, settingRow(1, 0), "System audio", app.systemDevice, settings.systemAudio)
        device(p, .micDevice, settingRow(1, 1), "Microphone", app.microphoneDevice, settings.microphone)
        p.round(settingRow(1, 2), 8, Palette.panel)
        p.text("Show cursor", .body, box(settingRow(1, 2).minX + 16, settingRow(1, 2).minY, settingRow(1, 2).minX + 120, settingRow(1, 2).maxY), Palette.muted)
        p.toggle(toggleTrack(settingRow(1, 2)), settings.cursor, enabled(.cursor))
        numberRow(p, .replayLength, .replayUnit, replayRow, "Replay buffer", Units.length(settings.replaySeconds, settings.replayUnit), settings.replayUnit.rawValue)
        p.toggle(toggleTrack(replayRow), settings.replay, enabled(.replayToggle))
        saveRow(p)
    }

    private func saveRow(_ p: Painter) {
        let idle = app.recording == nil

        p.round(folderRow, 8, Palette.panel)
        p.text("Save to", .body, box(folderRow.minX + 16, folderRow.minY, folderRow.minX + 90, folderRow.maxY), Palette.muted)
        p.text(app.settings.folder.path, .body, box(folderRow.minX + 90, folderRow.minY, Element.latest.rect.minX - 12, folderRow.maxY), idle ? Palette.text : Palette.dim)

        if let latest = app.latest {
            p.text("▶  \(latest.lastPathComponent)", .bodyRight, Element.latest.rect, hovered(.latest) ? Palette.accentHover : Palette.accent)
        }

        p.button(Element.folderChange.rect, "Change", idle, hovered(.folderChange))
        p.button(Element.folderOpen.rect, "Open", true, hovered(.folderOpen))
    }

    private func recordBar(_ p: Painter) {
        let button = Element.record.rect
        let settings = app.settings
        let clock: String
        let status: String

        p.circle(button.midX, button.midY, 28, hovered(.record) ? Palette.buttonHover : Palette.button)

        if let started = app.recording {
            let size = app.captureSize

            p.round(box(button.midX - 9, button.midY - 9, button.midX + 9, button.midY + 9), 3, Palette.red)
            clock = Units.clock(Int(Date.now.timeIntervalSince(started)))
            status = "Recording  ·  \(size.width)×\(size.height)  ·  \(settings.fps) FPS  ·  \(Units.bitrate(settings.bitrate, settings.bitrateUnit))"
            p.circle(236, 432, 5, Palette.red)
            p.text("REC", .button, box(244, 418, 280, 446), Palette.red)
        } else {
            let state = app.previewFailed ? "Preview unavailable" : "Ready"

            p.circle(button.midX, button.midY, 17, hovered(.record) ? Palette.redHover : Palette.red)
            clock = "00:00:00"
            status = app.activity ?? settings.hotkeys[.record].map { "\(state)  ·  \($0.label) to start" } ?? state
        }

        p.text(clock, .large, box(94, 416, 520, 448), app.recording == nil ? Palette.muted : Palette.text)
        p.text(status, .body, box(94, 448, 380, 474), Palette.muted)
        p.button(Element.keybinds.rect, "Keybinds", true, hovered(.keybinds))
        p.button(Element.compress.rect, "Compress video", true, hovered(.compress))
        p.button(Element.trim.rect, "Trim video", true, hovered(.trim))
    }

    private func selector(_ p: Painter, _ element: Element, _ r: CGRect, _ label: String, _ value: String) {
        p.round(r, 8, Palette.panel)
        p.text(label, .body, box(r.minX + 16, r.minY, element.rect.minX - 8, r.maxY), Palette.muted)
        p.dropdown(element.rect, value, enabled(element), hovered(element))
    }

    private func numberRow(_ p: Painter, _ field: Element, _ pill: Element, _ r: CGRect, _ label: String, _ value: String, _ unit: String) {
        p.round(r, 8, Palette.panel)
        p.text(label, .body, box(r.minX + 16, r.minY, field.rect.minX - 8, r.maxY), Palette.muted)
        p.field(field.rect, value, enabled(field), hovered(field), editing == field)
        p.button(pill.rect, "\(unit)  ▾", enabled(pill), hovered(pill))
    }

    private func device(_ p: Painter, _ element: Element, _ r: CGRect, _ label: String, _ device: (name: String, isDefault: Bool), _ on: Bool) {
        let left = element.rect.minX

        p.round(r, 8, Palette.panel)

        if device.isDefault {
            p.text(label, .body, box(r.minX + 16, r.minY + 4, left - 6, r.minY + 24), Palette.muted)
            p.text("Mac default", .small, box(r.minX + 16, r.minY + 22, left - 6, r.maxY - 4), Palette.dim)
        } else {
            p.text(label, .body, box(r.minX + 16, r.minY, left - 6, r.maxY), Palette.muted)
        }

        p.dropdown(element.rect, device.name, enabled(element) && on, hovered(element))
        p.toggle(toggleTrack(r), on, enabled(element))
    }
}

final class PassiveView: NSView {
    func host(_ content: CALayer) {
        content.backgroundColor = .black
        content.actions = ["bounds": NSNull(), "position": NSNull()]
        layer = content
        wantsLayer = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

func outputLabel(_ output: Int?) -> String {
    output.map { "\($0)p  ·  \(fixedSize($0).width)×\($0)" } ?? "Source size"
}

private func settingRow(_ column: Int, _ index: Int) -> CGRect {
    let top = 490 + CGFloat(index) * 52

    return column == 0 ? box(20, top, 354, top + 44) : box(366, top, 700, top + 44)
}

private func dropdownRect(_ row: CGRect) -> CGRect {
    box(row.minX + 90, row.minY + 8, row.maxX - 8, row.maxY - 8)
}

private func deviceRect(_ row: CGRect) -> CGRect {
    box(row.minX + deviceLabelWidth, row.minY + 8, row.maxX - 64, row.maxY - 8)
}

private func fieldRect(_ row: CGRect) -> CGRect {
    box(row.minX + 130, row.minY + 8, row.maxX - 94, row.maxY - 8)
}

private func pillRect(_ row: CGRect) -> CGRect {
    box(row.maxX - 88, row.minY + 8, row.maxX - 8, row.maxY - 8)
}

private func rightZone(_ row: CGRect) -> CGRect {
    box(row.maxX - toggleWidth, row.minY, row.maxX, row.maxY)
}

private func toggleTrack(_ row: CGRect) -> CGRect {
    box(row.maxX - 56, row.midY - 11, row.maxX - 16, row.midY + 11)
}
