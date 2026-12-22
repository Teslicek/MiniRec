import AppKit
import UniformTypeIdentifiers

struct Failure: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

let videoExtensions = ["mp4", "m4v", "mov"]

func isVideo(_ url: URL) -> Bool {
    videoExtensions.contains(url.pathExtension.lowercased())
}

func showError(_ error: Error) {
    let text = error.localizedDescription

    RunLoop.main.perform(inModes: [.common]) {
        MainActor.assumeIsolated {
            let alert = NSAlert()

            alert.messageText = "MiniRec"
            alert.informativeText = text
            alert.alertStyle = .warning
            NSApp.activate()
            alert.runModal()
        }
    }
}

@MainActor
func confirm(_ text: String, _ button: String) -> Bool {
    let alert = NSAlert()

    alert.messageText = "MiniRec"
    alert.informativeText = text
    alert.addButton(withTitle: button)
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
}

@MainActor
func attempt(_ work: () throws -> Void) {
    do {
        try work()
    } catch {
        showError(error)
    }
}

final class MenuAction: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, checked: Bool = false, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        state = checked ? .on : .off
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() {
        run()
    }
}

@MainActor
func popupMenu(_ view: NSView, _ anchor: CGPoint, _ labels: [String], _ checked: [Int], chosen: @escaping (Int) -> Void) {
    let menu = NSMenu()

    for (index, label) in labels.enumerated() {
        menu.addItem(label.isEmpty ? .separator() : MenuAction(label, checked: checked.contains(index)) { chosen(index) })
    }

    menu.popUp(positioning: nil, at: anchor, in: view)
}

@MainActor
func pickFolder(_ current: URL) -> URL? {
    let panel = NSOpenPanel()

    panel.message = "Save recordings to"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.directoryURL = current
    return panel.runModal() == .OK ? panel.url : nil
}

@MainActor
func pickVideo(_ folder: URL) -> URL? {
    let panel = NSOpenPanel()

    panel.message = "Open a video"
    panel.allowedContentTypes = videoExtensions.compactMap { UTType(filenameExtension: $0) }
    panel.directoryURL = folder
    return panel.runModal() == .OK ? panel.url : nil
}

func reveal(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
}

func createFolder(_ folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
}

func fileSize(_ url: URL) throws -> Int64 {
    Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
}

func recordingURL(_ folder: URL, _ prefix: String, _ ext: String) -> URL {
    let formatter = DateFormatter()

    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"

    let name = prefix + formatter.string(from: .now)

    return unusedURL(folder) { $0 == 1 ? "\(name).\(ext)" : "\(name) (\($0)).\(ext)" }
}

func unusedURL(_ folder: URL, _ name: (Int) -> String) -> URL {
    var number = 1

    while FileManager.default.fileExists(atPath: folder.appending(path: name(number)).path) {
        number += 1
    }

    return folder.appending(path: name(number))
}

// While the screen is captured, macOS toggles .resizable on the app's windows by itself.
private final class Window: NSWindow {
    var keepsResizable: Bool?

    override var styleMask: StyleMask {
        get { super.styleMask }
        set {
            switch keepsResizable {
            case true?: super.styleMask = newValue.union(.resizable)
            case false?: super.styleMask = newValue.subtracting(.resizable)
            case nil: super.styleMask = newValue
            }
        }
    }
}

@MainActor
func makeWindow(_ title: String, _ size: CGSize, _ style: NSWindow.StyleMask, _ view: NSView, _ delegate: NSWindowDelegate) -> NSWindow {
    let window = Window(contentRect: CGRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: true)

    window.keepsResizable = style.contains(.resizable)
    window.title = title
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = color(Palette.background)
    window.isReleasedWhenClosed = false
    window.contentView = view
    window.delegate = delegate
    window.center()
    return window
}

@MainActor
func present(_ window: NSWindow) {
    NSApp.setActivationPolicy(.regular)
    window.deminiaturize(nil)
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
}

@MainActor
func leaveDock() {
    DispatchQueue.main.async {
        if !NSApp.windows.contains(where: { $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized) }) {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
