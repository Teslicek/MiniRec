import AppKit
import AVFoundation
import ServiceManagement
import UserNotifications

@MainActor
final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private static let startRetries = 12

    let sink = PreviewSink()
    private(set) var settings: Settings
    private(set) var session: Session?
    private(set) var recording: Date?
    private(set) var programNote: String?
    private(set) var previewFailed = false
    private(set) var latest: URL?
    private(set) var systemDevice = (name: "", isDefault: true)
    private(set) var microphoneDevice = (name: "", isDefault: true)

    private var monitors: [Monitor]
    private var preview: PreviewSession?
    private var savingClip = false
    private var work: Task<Void, Never>?
    private var timer: Timer?
    private var started = false
    private var standalone = false
    private var statusItem: NSStatusItem?
    private lazy var view = MainView(self)
    private lazy var window = makeWindow("MiniRec", MainView.size, [.titled, .closable, .miniaturizable], view, self)
    private lazy var trimmer = TrimWindow()
    private lazy var compressor = CompressWindow()
    private lazy var keybinds = KeybindsWindow(self)
    private lazy var trayIcons = (0..<4).map { state in
        appIcon(36, recording: state & 1 != 0, replay: state & 2 != 0).map { NSImage(cgImage: $0, size: CGSize(width: 18, height: 18)) }
    }

    override init() {
        do {
            monitors = try Monitor.all()
            settings = try Settings.load(monitors[0])
        } catch {
            let alert = NSAlert(error: error)

            alert.runModal()
            exit(1)
        }

        super.init()
    }

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !standalone else { return }

        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)

        start(background: atLogin || CommandLine.arguments.contains("--background"))
    }

    private func start(background: Bool) {
        started = true
        standalone = false
        UNUserNotificationCenter.current().delegate = self
        HotkeyCenter.shared.fired = { [weak self] in self?.run($0) }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        refreshDevices()

        if !background {
            present(window)
        }

        syncTray()
        perform { try await self.startCapture(retries: background ? Self.startRetries : 0) }

        let failures = HotkeyCenter.shared.register(settings.hotkeys)

        if !failures.isEmpty {
            showError(Failure("These shortcuts are used by another app and were not set:\n\(failures.joined(separator: "\n"))\n\nChange them in Keybinds."))
        }
    }

    private func startCapture(retries: Int) async throws {
        do {
            try await syncSession()
        } catch where retries > 0 {
            Task {
                try await Task.sleep(for: .seconds(5))
                perform { try await self.startCapture(retries: retries - 1) }
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let video = urls.first(where: isVideo) else { return }

        standalone = !started
        trimmer.closed = { [weak self] in
            if self?.standalone == true { NSApp.terminate(nil) }
        }
        trimmer.play(video)
    }

    func applicationShouldHandleReopen(_ application: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if started {
            show()
        } else {
            start(background: false)
        }

        return false
    }

    func applicationShouldTerminate(_ application: NSApplication) -> NSApplication.TerminateReply {
        perform {
            defer { NSApp.reply(toApplicationShouldTerminate: true) }

            await self.trimmer.shutDown()
            await self.compressor.shutDown()

            let session = self.session

            self.session = nil
            _ = try await session?.endRecording()
            await session?.stop()
        }
        return .terminateLater
    }

    private func perform(_ body: @escaping () async throws -> Void) {
        let previous = work

        work = Task {
            await previous?.value

            do {
                try await body()
            } catch {
                showError(error)
            }
        }
    }

    // MARK: Main window

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshLatest()

        if programNote != nil {
            perform { try await self.syncPreview() }
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        perform { try await self.syncPreview() }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        perform { try await self.syncPreview() }
    }

    private func show() {
        present(window)
        refreshDevices()
        syncTray()
        perform { try await self.syncPreview() }
    }

    private func hide() {
        view.cancelEdit()
        view.clearHover()
        window.orderOut(nil)
        syncTray()
        leaveDock()
        perform { try await self.syncPreview() }
    }

    @objc private func screensWoke() {
        perform {
            await self.session?.resume()
            await self.preview?.resume()
        }
    }

    @objc private func screensChanged() {
        guard !displayAsleep else { return }

        perform {
            self.monitors = try Monitor.all()

            if self.recording == nil {
                try await self.captureChanged(preview: true)
            }
        }
    }

    private var monitor: Monitor {
        monitors.first { $0.id == settings.monitor } ?? monitors[0]
    }

    var captureLabel: String {
        settings.captureProgram.map { "Program · \($0)" } ?? monitor.label
    }

    var captureSize: (width: Int, height: Int) {
        session?.size ?? preview?.size ?? outputSize
    }

    private var outputSize: (width: Int, height: Int) {
        settings.output.map(fixedSize) ?? monitor.size
    }

    var activity: String? {
        if savingClip {
            return "Saving replay clip…"
        }

        guard settings.replay, let bytes = session?.replayBytes else { return nil }

        let save = settings.hotkeys[.clip].map { "  ·  \($0.label) saves" } ?? ""

        return "Replay on  ·  last \(Units.duration(settings.replaySeconds))\(save)  ·  \(Units.bytes(Int64(bytes))) in RAM"
    }

    private func refresh() {
        view.needsDisplay = true
    }

    private func saveSettings() throws {
        try settings.save()
        refresh()
    }

    private func refreshDevices() {
        let microphones = Microphone.all()

        systemDevice = (outputDeviceName() ?? "None connected", true)
        microphoneDevice = switch settings.microphoneDevice {
        case nil: (Microphone.preferred()?.name ?? "None connected", true)
        case let id?: (microphones.first { $0.id == id }?.name ?? "Disconnected device", false)
        }
        refresh()
    }

    private func refreshLatest() {
        let files = (try? FileManager.default.contentsOfDirectory(at: settings.folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let videos = files.filter { file in
            let name = file.lastPathComponent

            return name.prefixMatch(of: /(Clip )?\d{4}-\d\d-\d\d \d\d-\d\d-\d\d/) != nil && file.pathExtension.lowercased() == "mp4" && !["(estimate", "(compressing"].contains { name.contains($0) }
        }

        latest = videos.max { modified($0) < modified($1) }
        refresh()
    }

    private func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    // MARK: Capture

    private func source() async throws -> Source {
        guard let process = settings.captureProgram else { return .monitor(monitor) }
        guard let program = try await Program.running(process) else {
            throw Failure("\(process) is not running, so there is no window to capture. Start it or pick something else under Capture.")
        }

        return .program(program)
    }

    private func previewSource() async throws -> Source? {
        programNote = nil

        guard let process = settings.captureProgram else { return .monitor(monitor) }
        guard let program = try await Program.running(process) else {
            programNote = "\(process) is not running"
            return nil
        }

        return .program(program)
    }

    private func syncPreview() async throws {
        let visible = window.isVisible && !window.isMiniaturized
        let wanted = visible && session == nil && !previewFailed

        sink.visible = visible

        if !wanted, let running = preview {
            preview = nil
            await running.stop()
        }

        defer { view.placePreview(captureSize, visible: preview != nil || session != nil) }

        guard wanted, preview == nil else { return }

        do {
            if let source = try await previewSource() {
                preview = try await PreviewSession.start(source, cursor: settings.cursor, sink) { [weak self] capture, _ in self?.previewFailed(capture) }
            }
        } catch let error as Minimized {
            programNote = "\(error.process) is minimized"
        } catch {
            previewFailed = true
            throw error
        }
    }

    private func previewFailed(_ capture: Capture) {
        perform {
            guard self.preview === capture else { return }

            self.preview = nil
            self.previewFailed = true
            await capture.stop()
            try await self.syncPreview()
        }
    }

    private func restartPreview() async throws {
        await preview?.stop()
        preview = nil
        previewFailed = false
        try await syncPreview()
    }

    private func ensureSession() async throws {
        guard session == nil else { return }

        await preview?.stop()
        preview = nil

        do {
            let started = try await Session.start(source(), settings, replay: settings.replay ? settings.replaySeconds : nil, sink) { [weak self] capture, error in
                self?.sessionFailed(capture, error)
            }

            session = started
            view.placePreview(started.size, visible: true)

            if started.missingMicrophone {
                notify("No microphone found", "Capturing without microphone audio.")
            }
        } catch {
            try? await syncPreview()
            throw error
        }
    }

    private func syncSession() async throws {
        let wanted = recording != nil || settings.replay

        if wanted {
            try await ensureSession()
        } else if let running = session {
            session = nil
            await running.stop()
        }

        syncTimer()
        syncTray()
        try await syncPreview()
    }

    private func captureChanged(preview: Bool) async throws {
        if recording == nil, let running = session {
            session = nil
            await running.stop()
            try await syncSession()
        } else if preview {
            try await restartPreview()
        }
    }

    private func syncTimer() {
        let wanted = recording != nil || (settings.replay && session != nil)

        if wanted, timer == nil {
            let ticking = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncTray()
                    self?.refresh()
                }
            }

            RunLoop.main.add(ticking, forMode: .common)
            timer = ticking
        } else if !wanted {
            timer?.invalidate()
            timer = nil
        }
    }

    // MARK: Actions

    private func run(_ action: Action) {
        switch action {
        case .record: toggleRecording()
        case .clip: saveClip()
        case .replay: toggleReplay()
        case .show: show()
        case .trim: trimmer.edit(settings.folder)
        case .compress: attempt { try compressor.open(settings.folder) }
        case .screenshot: takeScreenshot()
        }
    }

    private func takeScreenshot() {
        let folder = settings.folder

        Task {
            do {
                try await Snip.open(folder)
            } catch {
                showError(error)
            }
        }
    }

    private func toggleRecording() {
        perform {
            if self.recording == nil {
                try await self.startRecording()
            } else {
                let stopped = await Task { try await self.stopRecording() }.result

                await Cue.recordStop.play()
                try stopped.get()
            }
        }
    }

    private func startRecording() async throws {
        let folder = settings.folder

        try createFolder(folder)
        recording = .now

        do {
            try await ensureSession()
        } catch {
            recording = nil
            syncTray()
            refresh()
            throw error
        }

        await Cue.recordStart.play()
        recording = .now
        session?.beginRecording(recordingURL(folder, "", "mp4"))
        syncTimer()
        syncTray()
        refresh()
    }

    private func stopRecording() async throws {
        recording = nil
        refresh()

        let session = session
        let saved = await Task { try await session?.endRecording() }.result

        try await syncSession()
        refreshLatest()
        _ = try saved.get()
    }

    private func sessionFailed(_ capture: Capture, _ error: Error) {
        perform {
            guard let session = self.session, session === capture else { return }

            let wasRecording = self.recording != nil
            let saved = try? await session.endRecording()
            var notes = ""

            await session.stop()
            self.session = nil
            self.recording = nil

            if wasRecording, let saved {
                notes += "\n\nThe recording up to that point was saved as \(saved.lastPathComponent)."
            }

            if self.settings.replay {
                self.settings.replay = false
                try self.saveSettings()
                notes += "\n\nThe replay buffer was turned off."
            }

            self.refreshLatest()
            try? await self.syncSession()
            throw Failure("Capture stopped: \(error.localizedDescription)\(notes)")
        }
    }

    private func saveClip() {
        guard settings.replay else {
            return notify("Replay buffer is off", "Turn on Replay buffer in MiniRec to save clips.")
        }

        guard !savingClip else { return }
        guard let save = session?.clip() else {
            return notify("Replay buffer is starting", "Nothing is buffered yet. Save the clip again in a moment.")
        }

        savingClip = true
        refresh()

        Task {
            do {
                let folder = settings.folder

                try createFolder(folder)

                let url = try await save(recordingURL(folder, "Clip ", "mp4"))

                notify("Replay clip saved", "\(url.lastPathComponent)\nClick to show in folder.", url)
            } catch {
                showError(error)
            }

            savingClip = false
            refreshLatest()
        }
    }

    private func toggleReplay() {
        perform {
            self.settings.replay.toggle()
            try self.saveSettings()

            if self.settings.replay {
                await Cue.replayOn.play()
            }

            self.session?.setReplay(self.settings.replay ? self.settings.replaySeconds : nil)
            try await self.syncSession()

            if !self.settings.replay {
                await Cue.replayOff.play()
            }
        }
    }

    private func change(restartPreview: Bool? = false, _ edit: (inout Settings) throws -> Void) {
        attempt {
            try edit(&settings)
            try saveSettings()

            if let restartPreview {
                perform { try await self.captureChanged(preview: restartPreview) }
            }
        }
    }

    func activate(_ element: Element) {
        switch element {
        case .record: toggleRecording()
        case .trim: trimmer.edit(settings.folder)
        case .compress: attempt { try compressor.open(settings.folder) }
        case .keybinds: keybinds.open()
        case .latest: if let latest { NSWorkspace.shared.open(latest) }
        case .monitor: chooseCapture()
        case .output:
            let options = [nil] + outputHeights.map(Optional.some)

            menu(element, options.map(outputLabel), options.firstIndex(of: settings.output)) { index in
                self.change(restartPreview: true) { $0.output = options[index] }
            }
        case .fps, .bitrate, .replayLength: edit(element)
        case .fpsPresets:
            let presets = fpsPresets(monitor.refresh)

            menu(element, presets.map { "\($0) FPS" }, presets.firstIndex(of: settings.fps)) { index in
                self.change { $0.fps = presets[index] }
            }
        case .bitrateUnit: chooseBitrate()
        case .replayUnit:
            let units = TimeUnit.allCases

            menu(element, units.map(\.rawValue), units.firstIndex(of: settings.replayUnit)) { index in
                self.change(restartPreview: nil) { $0.replayUnit = units[index] }
            }
        case .systemDevice:
            refreshDevices()
            menu(element, ["Mac default  (\(systemDevice.name))"], 0) { _ in }
        case .micDevice: chooseMicrophone()
        case .systemToggle: change { $0.systemAudio.toggle() }
        case .micToggle: change { $0.microphone.toggle() }
        case .cursor: change(restartPreview: true) { $0.cursor.toggle() }
        case .replayToggle: toggleReplay()
        case .folderChange:
            if let folder = pickFolder(settings.folder) {
                change(restartPreview: nil) { $0.folder = folder }
                refreshLatest()
            }
        case .folderOpen: openFolder()
        }
    }

    private func menu(_ element: Element, _ labels: [String], _ checked: Int?..., chosen: @escaping (Int) -> Void) {
        popupMenu(view, CGPoint(x: element.rect.minX, y: element.rect.maxY + 4), labels, checked.compactMap { $0 }, chosen: chosen)
    }

    private func chooseCapture() {
        Task {
            do {
                let programs = try await Program.all()
                let selected = settings.captureProgram.map { process in
                    programs.firstIndex { $0.process.caseInsensitiveCompare(process) == .orderedSame }.map { $0 + monitors.count + 1 }
                } ?? monitors.firstIndex { $0.id == settings.monitor }

                menu(.monitor, monitors.map(\.label) + [""] + programs.map(\.label), selected) { index in
                    self.change(restartPreview: true) {
                        if index < self.monitors.count {
                            $0.captureProgram = nil
                            $0.monitor = self.monitors[index].id
                        } else {
                            $0.captureProgram = programs[index - self.monitors.count - 1].process
                        }
                    }
                }
            } catch {
                showError(error)
            }
        }
    }

    private func chooseBitrate() {
        let units = BitrateUnit.allCases
        let presets = bitratePresets(outputSize, settings.fps, settings.bitrateUnit)
        let preset = presets.firstIndex { $0.1 == settings.bitrate }.map { $0 + units.count + 1 }

        menu(.bitrateUnit, units.map(\.rawValue) + [""] + presets.map(\.0), units.firstIndex(of: settings.bitrateUnit), preset) { index in
            if index < units.count {
                self.change(restartPreview: nil) { $0.bitrateUnit = units[index] }
            } else {
                self.change { $0.bitrate = presets[index - units.count - 1].1 }
            }
        }
    }

    private func chooseMicrophone() {
        let microphones = Microphone.all()
        let ids = [nil] + microphones.map { Optional($0.id) }

        menu(.micDevice, ["Mac default  (\(Microphone.preferred()?.name ?? "none connected"))"] + microphones.map(\.name), ids.firstIndex(of: settings.microphoneDevice)) { index in
            self.change { $0.microphoneDevice = ids[index] }
            self.refreshDevices()
        }
    }

    private func edit(_ element: Element) {
        let text = switch element {
        case .fps: "\(settings.fps)"
        case .bitrate: Units.amount(settings.bitrate, settings.bitrateUnit)
        default: Units.length(settings.replaySeconds, settings.replayUnit)
        }

        view.edit(element, fieldTextArea(element.rect), text) { text in
            switch element {
            case .fps: self.change { $0.fps = try Units.parseFrameRate(text) }
            case .bitrate: self.change { $0.bitrate = try Units.parseBitrate(text, $0.bitrateUnit) }
            default:
                self.change(restartPreview: nil) { $0.replaySeconds = try Units.parseReplayLength(text, $0.replayUnit) }

                if self.settings.replay {
                    self.session?.setReplay(self.settings.replaySeconds)
                }
            }
        }
    }

    private func openFolder() {
        attempt {
            try createFolder(settings.folder)
            NSWorkspace.shared.open(settings.folder)
        }
    }

    // MARK: Shortcuts

    func apply(_ action: Action, _ hotkey: Hotkey?) throws {
        if let hotkey, let other = settings.hotkeys.first(where: { $0.key != action && $0.value == hotkey })?.key {
            throw Failure("\(hotkey.label) is already used for \"\(other.label)\".")
        }

        settings.hotkeys[action] = hotkey
        try saveSettings()
        syncTray()
    }

    func suspendHotkeys(_ suspend: Bool) throws {
        HotkeyCenter.shared.unregister()

        guard !suspend else { return }

        let failures = HotkeyCenter.shared.register(settings.hotkeys)

        guard failures.isEmpty else { throw Failure("These shortcuts are used by another app:\n\(failures.joined(separator: "\n"))") }
    }

    // MARK: Menu bar

    private func syncTray() {
        guard window.isVisible || window.isMiniaturized || recording != nil || settings.replay || session != nil || savingClip else {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }

            return statusItem = nil
        }

        if statusItem == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            statusItem?.button?.target = self
            statusItem?.button?.action = #selector(trayClicked)
            statusItem?.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        statusItem?.button?.image = trayIcons[(recording == nil ? 0 : 1) | (settings.replay ? 2 : 0)]
        statusItem?.button?.toolTip = trayTip
    }

    private var trayTip: String {
        let replay = settings.hotkeys[.clip].map { "Replay buffer on, \($0.label) saves a clip" } ?? "Replay buffer on"

        if let recording {
            return "MiniRec  REC \(Units.clock(Int(Date.now.timeIntervalSince(recording))))\(settings.replay ? "\n\(replay)" : "")"
        }

        return settings.replay ? "MiniRec  \(replay)" : settings.hotkeys[.record].map { "MiniRec  \($0.label) to record" } ?? "MiniRec"
    }

    @objc private func trayClicked() {
        guard let event = NSApp.currentEvent, event.type == .rightMouseUp || event.modifierFlags.contains(.control) else { return show() }

        let menu = NSMenu()
        let atLogin = SMAppService.mainApp.status == .enabled

        func add(_ title: String, _ action: Action? = nil, checked: Bool = false, run: @escaping () -> Void) {
            let item = MenuAction(title, checked: checked, run: run)

            item.badge = action.flatMap { settings.hotkeys[$0] }.map { NSMenuItemBadge(string: $0.label) }
            menu.addItem(item)
        }

        add("Show MiniRec") { self.show() }
        add(recording == nil ? "Start recording" : "Stop recording", .record) { self.toggleRecording() }
        add(settings.replay ? "Stop replay buffer" : "Start replay buffer", .replay) { self.toggleReplay() }
        add("Save replay clip", .clip) { self.saveClip() }
        add("Trim a video") { self.run(.trim) }
        add("Compress a video") { self.run(.compress) }
        add("Open recordings folder") { self.openFolder() }
        menu.addItem(.separator())
        add("Start at login", checked: atLogin) {
            attempt { try atLogin ? SMAppService.mainApp.unregister() : SMAppService.mainApp.register() }
        }
        add("Exit") { self.hide() }
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    // MARK: Notifications

    private func notify(_ title: String, _ text: String, _ file: URL? = nil) {
        let content = UNMutableNotificationContent()

        content.title = title
        content.body = text
        content.userInfo = file.map { ["file": $0.path] } ?? [:]

        Task {
            let center = UNUserNotificationCenter.current()

            if try await center.requestAuthorization(options: .alert) {
                try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        .banner
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if let path = response.notification.request.content.userInfo["file"] as? String {
            await MainActor.run { reveal(URL(filePath: path)) }
        }
    }
}
