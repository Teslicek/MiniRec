import AppKit
import AVFoundation
import Carbon.HIToolbox

private let minimumSize = CGSize(width: 480, height: 300)
private let minimumEditVideo: CGFloat = 200
private let hideDelay = 2.5
private let visibleRows = 3
private let seekStep = 5.0
private let volumeStep = 0.05
private let speeds: [Float] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2]
private let barHeight: CGFloat = 60
private let barAlpha: CGFloat = 235 / 255

private let panelSize = CGSize(width: 960, height: 248)
private let segmentColor: UInt32 = 0xe8a33d
private let leadInColor: UInt32 = 0x6b4f22
private let stepBack = box(20, 12, 68, 44)
private let stepForward = box(74, 12, 122, 44)
private let setIn = box(146, 12, 240, 44)
private let setOut = box(246, 12, 346, 44)
private let add = box(352, 12, 484, 44)
private let inOut = box(504, 12, 940, 44)
private let modes = box(20, 200, 404, 236)
private let lossless = box(24, 204, 148, 232)
private let exact = box(148, 204, 272, 232)
private let compressed = box(276, 204, 400, 232)
private let targetValue = box(416, 204, 476, 232)
private let target = box(482, 200, 592, 236)
private let export = box(780, 200, 940, 236)

enum TrimItem: Equatable {
    case video, open, stepBack, stepForward, setIn, setOut, add, start(Int), end(Int), remove(Int)
    case lossless, exact, compressed, targetValue, target, export, status
}

enum BarItem {
    case seek, previous, back, play, forward, next, mute, volume, speed, edit, fullscreen
}

private enum Output {
    case lossless, exact, compressed
}

private struct Cut {
    var start: Double
    var end: Double
    var keyframe: CMTime
}

@MainActor
final class TrimWindow: NSObject, NSWindowDelegate {
    var closed: () -> Void = {}
    private var view: TrimView?
    private var window: NSWindow?

    func edit(_ folder: URL) {
        attempt { try show(folder, editing: true) }
    }

    func play(_ video: URL) {
        attempt {
            try show(video.deletingLastPathComponent(), editing: false)
            view?.load(video)
        }
    }

    func shutDown() async {
        window?.close()
        await view?.stop()
    }

    private func show(_ folder: URL, editing: Bool) throws {
        if let window { return present(window) }

        let settings = try PlayerSettings.load()
        let view = TrimView(settings, folder, editing)
        let window = makeWindow("MiniRec", view.frame.size, [.titled, .closable, .miniaturizable, .resizable], view, self)

        if let frame = settings.window, NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) {
            window.setFrame(frame, display: false)
        }

        self.view = view
        self.window = window
        view.fitWindow()
        present(window)
        window.makeFirstResponder(view)
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        view?.fullscreen = true
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        view?.fullscreen = false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        view?.fitWindow()
    }

    func windowWillClose(_ notification: Notification) {
        guard let view, let window else { return }

        attempt { try view.settings(window.styleMask.contains(.fullScreen) ? nil : window.frame).save() }
        Task { await view.stop() }
        self.view = nil
        self.window = nil
        leaveDock()
        closed()
    }
}

final class TrimView: ItemView<TrimItem> {
    fileprivate let player = AVPlayer()
    fileprivate private(set) var speed: Float = 1
    fileprivate private(set) var duration = 0.0
    fileprivate private(set) var playing = false
    fileprivate private(set) var editView: Bool
    fileprivate private(set) var inPoint: Double?
    fileprivate private(set) var outPoint: Double?
    fileprivate private(set) var cuts: [Cut] = []
    fileprivate private(set) var mode = Output.lossless
    fileprivate var menuOpen = false
    fileprivate var fullscreen = false { didSet { controls = true; arrange() } }

    private let saved: PlayerSettings
    private let video = PassiveView()
    private lazy var bar = BarView(self)
    private var folder: URL
    private var file: URL?
    private var choices = CompressSettings()
    private var job: Job?
    private var status = Status.hint
    private var controls = true
    private var scroll = 0
    private var wheel: CGFloat = 0
    private var hide: DispatchWorkItem?
    private var click: DispatchWorkItem?
    private var timer: Timer?
    private var watchers: [NSKeyValueObservation] = []

    init(_ settings: PlayerSettings, _ folder: URL, _ editing: Bool) {
        let layer = AVPlayerLayer(player: player)

        saved = settings
        self.folder = folder
        editView = editing
        super.init(frame: CGRect(x: 0, y: 0, width: 1280, height: 800))
        player.volume = Float(settings.volume)
        player.isMuted = settings.muted
        player.actionAtItemEnd = .pause
        video.host(layer)
        addSubview(video)
        addSubview(bar)
        registerForDraggedTypes([.fileURL])
        watchers = [player.observe(\.timeControlStatus) { [weak self] _, _ in
            DispatchQueue.main.async { self?.playbackChanged() }
        }]
        arrange()
    }

    required init?(coder: NSCoder) { nil }

    func settings(_ frame: CGRect?) -> PlayerSettings {
        PlayerSettings(volume: Double(player.volume), muted: player.isMuted, window: frame ?? saved.window)
    }

    func stop() async {
        timer?.invalidate()
        hide?.cancel()
        click?.cancel()
        player.replaceCurrentItem(with: nil)
        job?.cancel()
        try? await job?.finish()
    }

    // MARK: Layout

    fileprivate var loaded: Bool { file != nil && duration > 0 }
    fileprivate var docked: Bool { editView && !fullscreen }

    private var videoArea: CGRect {
        CGRect(x: 0, y: 0, width: bounds.width, height: docked ? max(bounds.height - panelSize.height - barHeight, 0) : bounds.height)
    }

    private var panelOrigin: CGPoint {
        CGPoint(x: max((bounds.width - panelSize.width) / 2, 0), y: max(bounds.height - panelSize.height, barHeight))
    }

    private var prompt: CGRect {
        CGRect(x: videoArea.midX - 80, y: videoArea.midY - 20, width: 160, height: 40)
    }

    private var statusArea: CGRect {
        box(mode == .compressed ? 604 : 420, 200, 764, 236)
    }

    private func onScreen(_ r: CGRect) -> CGRect {
        r.offsetBy(dx: panelOrigin.x, dy: panelOrigin.y)
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        arrange()
    }

    private func arrange() {
        video.frame = videoArea
        video.isHidden = file == nil
        bar.frame = CGRect(x: 0, y: docked ? videoArea.maxY : videoArea.maxY - barHeight, width: bounds.width, height: barHeight)
        bar.isHidden = !docked && !(loaded && controls)
        bar.alphaValue = docked ? 1 : barAlpha
        redraw()
    }

    private func redraw() {
        needsDisplay = true
        bar.needsDisplay = true
    }

    func fitWindow() {
        guard let window, !fullscreen else { return }

        let minimum = editView ? CGSize(width: panelSize.width, height: panelSize.height + barHeight + minimumEditVideo) : minimumSize
        let size = CGSize(width: max(bounds.width, minimum.width), height: max(bounds.height, minimum.height))

        window.contentMinSize = minimum

        if size != bounds.size {
            window.setContentSize(size)
        }
    }

    // MARK: Playback

    fileprivate var position: Double {
        loaded ? min(max(player.currentTime().seconds, 0), duration) : 0
    }

    func load(_ url: URL) {
        guard job == nil else {
            return showError(Failure("An export is still running. Wait for it or cancel it before opening another video."))
        }

        let item = AVPlayerItem(url: url)

        cancelEdit()
        folder = url.deletingLastPathComponent()
        file = url
        duration = 0
        inPoint = nil
        outPoint = nil
        cuts = []
        scroll = 0
        status = .hint
        controls = true
        window?.title = "MiniRec  ·  \(url.lastPathComponent)"
        watchers = [watchers[0], item.observe(\.status) { [weak self] item, _ in
            DispatchQueue.main.async { self?.itemChanged(item) }
        }]
        player.replaceCurrentItem(with: item)
        player.defaultRate = speed

        if !editView {
            player.play()
        }

        arrange()
    }

    private func itemChanged(_ item: AVPlayerItem) {
        guard item === player.currentItem else { return }

        switch item.status {
        case .readyToPlay: duration = item.duration.seconds
        case .failed:
            file = nil
            duration = 0
            showError(Failure("This video cannot be played.\n\n\(item.error?.localizedDescription ?? "")"))
        default: return
        }

        arrange()
    }

    private func playbackChanged() {
        playing = player.timeControlStatus != .paused

        if playing {
            armHide()
        } else {
            controls = true
        }

        syncTimer()
        arrange()
    }

    private func syncTimer() {
        guard playing || job != nil else {
            timer?.invalidate()
            return timer = nil
        }

        if timer == nil {
            let ticking = Timer(timeInterval: 0.033, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }

                    self.bar.needsDisplay = true

                    if self.job != nil { self.needsDisplay = true }
                }
            }

            RunLoop.main.add(ticking, forMode: .common)
            timer = ticking
        }
    }

    fileprivate func togglePlay() {
        guard loaded else { return }

        if playing {
            player.pause()
        } else {
            if position >= duration - 0.01 { seek(0) }

            player.play()
        }
    }

    fileprivate func seek(_ seconds: Double, exact: Bool = true) {
        let tolerance = exact ? CMTime.zero : .positiveInfinity

        player.seek(to: time(seconds), toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            DispatchQueue.main.async { self?.redraw() }
        }
        redraw()
    }

    fileprivate func seek(by seconds: Double) {
        if loaded { seek(min(max(position + seconds, 0), duration)) }
    }

    fileprivate func setVolume(_ volume: Double) {
        player.volume = Float(min(max(volume, 0), 1))

        if player.isMuted, volume > 0 { player.isMuted = false }

        redraw()
    }

    fileprivate func toggleMute() {
        player.isMuted.toggle()
        redraw()
    }

    fileprivate func toggleFullscreen() {
        if loaded || fullscreen { window?.toggleFullScreen(nil) }
    }

    fileprivate func toggleView() {
        cancelEdit()
        editView.toggle()
        controls = true

        if editView, fullscreen {
            window?.toggleFullScreen(nil)
        }

        fitWindow()
        arrange()
        armHide()
    }

    fileprivate func openSibling(_ step: Int) {
        guard let file else { return }

        attempt {
            let videos = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter(isVideo).sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }

            guard let index = videos.firstIndex(where: { $0.lastPathComponent == file.lastPathComponent }) else { throw Failure("\(file.lastPathComponent) is no longer in its folder") }

            if videos.indices.contains(index + step) { load(videos[index + step]) }
        }
    }

    fileprivate func pickSpeed(_ anchor: CGRect) {
        menuOpen = true
        popupMenu(self, convert(anchor.origin, from: bar), speeds.map(speedLabel), speeds.indices.filter { speeds[$0] == speed }) { index in
            self.speed = speeds[index]
            self.player.defaultRate = self.speed

            if self.playing { self.player.rate = self.speed }

            self.redraw()
        }
        menuOpen = false
        armHide()
    }

    // MARK: Hiding controls

    override func moved(_ point: CGPoint) {
        poke()
    }

    fileprivate func poke() {
        armHide()

        if !controls {
            controls = true
            arrange()
        }
    }

    private func armHide() {
        hide?.cancel()
        hide = DispatchWorkItem { [weak self] in self?.hideControls() }
        DispatchQueue.main.asyncAfter(deadline: .now() + hideDelay, execute: hide!)
    }

    private func hideControls() {
        guard playing, loaded, !docked, !menuOpen, !bar.busy, controls else { return }

        controls = false
        arrange()

        if hover == .video { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    override func updateCursor() {
        if hover == .video {
            NSCursor.arrow.set()
        } else {
            super.updateCursor()
        }
    }

    // MARK: Input

    override func enabled(_ item: TrimItem) -> Bool {
        let idle = job == nil

        return switch item {
        case .open, .lossless, .exact, .compressed: idle
        case .target, .targetValue: idle && mode == .compressed
        case .export, .status: true
        case .video, .stepBack, .stepForward, .setIn, .setOut: loaded
        case .add, .start, .end, .remove: loaded && idle
        }
    }

    override func hit(_ point: CGPoint) -> TrimItem? {
        if file == nil, prompt.contains(point) { return .open }
        if videoArea.contains(point) { return loaded ? .video : nil }
        guard docked else { return nil }

        let point = CGPoint(x: point.x - panelOrigin.x, y: point.y - panelOrigin.y)
        let fixed: [(CGRect, TrimItem)] = [
            (stepBack, .stepBack), (stepForward, .stepForward), (setIn, .setIn), (setOut, .setOut), (add, .add), (lossless, .lossless), (exact, .exact),
            (compressed, .compressed), (export, .export), (statusArea, .status), (target, .target), (targetValue, .targetValue),
        ]
        let rows = shownRows.flatMap { index, row in [(startField(row), TrimItem.start(index)), (endField(row), .end(index)), (removeButton(row), .remove(index))] }

        return (fixed + rows).first { $0.0.contains(point) }?.1
    }

    private var shownRows: [(Int, CGRect)] {
        (scroll..<max(scroll, min(cuts.count, scroll + visibleRows))).map { ($0, row($0 - scroll)) }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, hit(location(event)) == .video {
            click?.cancel()
            click = nil
            return toggleFullscreen()
        }

        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 20 : event.scrollingDeltaY

        wheel = event.phase == .began || wheel * delta < 0 ? delta : wheel + delta

        guard abs(wheel) >= 1 || !event.hasPreciseScrollingDeltas && delta != 0 else { return }

        let up = wheel > 0

        wheel = 0

        if docked, location(event).y >= panelOrigin.y {
            scroll = min(max(scroll + (up ? -1 : 1), 0), max(cuts.count - visibleRows, 0))
            needsDisplay = true
        } else {
            setVolume(Double(player.volume) + (up != event.isDirectionInvertedFromDevice ? volumeStep : -volumeStep))
        }
    }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags
        let letter = event.charactersIgnoringModifiers?.lowercased()

        switch (Int(event.keyCode), letter) {
        case (_, "o") where held.contains(.command) || held.contains(.control): run(.open)
        case _ where held.contains(.command): super.keyDown(with: event)
        case (kVK_Space, _), (_, "k"): togglePlay()
        case (kVK_LeftArrow, _): held.contains(.shift) ? run(.stepBack) : seek(by: -seekStep)
        case (kVK_RightArrow, _): held.contains(.shift) ? run(.stepForward) : seek(by: seekStep)
        case (kVK_UpArrow, _): setVolume(Double(player.volume) + volumeStep)
        case (kVK_DownArrow, _): setVolume(Double(player.volume) - volumeStep)
        case (kVK_F11, _), (_, "f"): toggleFullscreen()
        case (kVK_Escape, _): if fullscreen { toggleFullscreen() }
        case (_, "m"): toggleMute()
        case (_, "e"): toggleView()
        case (_, "n"): openSibling(1)
        case (_, "p"): openSibling(-1)
        case (_, "i") where docked: run(.setIn)
        case (_, "o") where docked: run(.setOut)
        case (kVK_Return, _) where docked, (kVK_ANSI_KeypadEnter, _) where docked: run(.add)
        default: super.keyDown(with: event)
        }
    }

    private func run(_ item: TrimItem) {
        if enabled(item) { activate(item) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = NSURL(from: sender.draggingPasteboard) as URL? else { return false }

        if isVideo(url) {
            load(url)
        } else {
            showError(Failure("\(url.lastPathComponent) is not a video MiniRec can open. Use .mp4, .m4v or .mov."))
        }

        return true
    }

    // MARK: Trimming

    override func activate(_ item: TrimItem) {
        switch item {
        case .video:
            let toggle = DispatchWorkItem { [weak self] in self?.togglePlay() }

            click = toggle
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: toggle)
        case .open: if let url = pickVideo(folder) { load(url) }
        case .stepBack, .stepForward:
            player.pause()
            player.currentItem?.step(byCount: item == .stepForward ? 1 : -1)
        case .setIn:
            inPoint = position
            outPoint = outPoint.flatMap { $0 > position ? $0 : nil }
        case .setOut:
            if let inPoint, inPoint >= position {
                status = .info("Out must be after In.")
            } else {
                outPoint = position
            }
        case .add:
            guard let start = inPoint, let end = outPoint else {
                status = .info("Set In (I) and Out (O) first.")
                break
            }

            put(start, end) {
                self.inPoint = nil
                self.outPoint = nil
                self.scroll = max(self.cuts.count - visibleRows, 0)
            }
        case .start(let index): editTime(item, startField(row(index - scroll)), cuts[index].start) { self.put($0, self.cuts[index].end, replacing: index) }
        case .end(let index): editTime(item, endField(row(index - scroll)), cuts[index].end) { self.put(self.cuts[index].start, $0, replacing: index) }
        case .remove(let index):
            cuts.remove(at: index)
            scroll = min(scroll, max(cuts.count - visibleRows, 0))
        case .lossless: mode = .lossless
        case .exact: mode = .exact
        case .compressed:
            attempt { choices = try CompressSettings.load() }
            mode = .compressed
        case .target: pickTarget()
        case .targetValue:
            edit(item, fieldTextArea(onScreen(targetValue)), choices.fitSize ? Units.megabytes(choices.size) : "\(choices.quality)") { self.setTarget($0) }
        case .export:
            if let job {
                job.cancel()
            } else {
                startExport()
            }
        case .status: if case .saved(let url, _) = status { reveal(url) }
        }

        redraw()
    }

    private func editTime(_ item: TrimItem, _ field: CGRect, _ value: Double, done: @escaping (Double) -> Void) {
        edit(item, fieldTextArea(onScreen(field)), Units.time(value)) { text in
            do {
                done(try Units.parseTime(text))
            } catch {
                self.status = .info(error.localizedDescription)
            }

            self.redraw()
        }
    }

    private func problem(_ start: Double, _ end: Double, _ skipped: Int?) -> String? {
        if start >= end { return "The end must be after the start." }
        if end > duration + 0.005 { return "The end is past the video length (\(Units.time(duration)))." }

        return cuts.indices.first { $0 != skipped && start < cuts[$0].end && cuts[$0].start < end }.map { "That overlaps segment \($0 + 1)." }
    }

    private func put(_ start: Double, _ end: Double, replacing index: Int? = nil, added: @escaping () -> Void = {}) {
        if let problem = problem(start, end, index) {
            return status = .info(problem)
        }

        guard let file else { return }

        Task {
            do {
                let cut = Cut(start: start, end: end, keyframe: try await keyframe(file, before: start))

                guard file == self.file else { return }

                if let index {
                    cuts[index] = cut
                } else {
                    cuts.append(cut)
                }

                cuts.sort { $0.start < $1.start }
                status = .hint
                added()
                redraw()
            } catch {
                showError(error)
            }
        }
    }

    private func setTarget(_ text: String) {
        do {
            var changed = try CompressSettings.load()

            changed.fitSize = choices.fitSize

            if changed.fitSize {
                changed.size = try Units.parseSize(text)
            } else {
                changed.quality = try Units.parseQuality(text)
            }

            try changed.save()
            choices = changed
            status = .hint
        } catch {
            status = .info(error.localizedDescription)
        }

        redraw()
    }

    private func pickTarget() {
        let labels = qualityPresets.map { "Quality  ·  \($0.0) \($0.1)" } + [""] + sizePresets.map { "Fit under \(Units.bytes($0))" }
        let first = qualityPresets.count + 1
        let checked = choices.fitSize ? sizePresets.firstIndex(of: choices.size).map { $0 + first } : qualityPresets.firstIndex { $0.1 == choices.quality }

        popupMenu(self, onScreen(target).origin, labels, checked.map { [$0] } ?? []) { index in
            attempt {
                self.choices = try CompressSettings.load()
                self.choices.fitSize = index >= first

                if self.choices.fitSize {
                    self.choices.size = sizePresets[index - first]
                } else {
                    self.choices.quality = qualityPresets[index].1
                }

                try self.choices.save()
            }
        }
    }

    private func startExport() {
        guard let file else { return }

        let whole = cuts.isEmpty ? inPoint.flatMap { start in outPoint.map { (start, $0) } } : nil

        guard whole != nil || !cuts.isEmpty else {
            return status = .info("Set In and Out, then Add segment (or just set In and Out to export one range).")
        }

        let mode = mode
        let plan: Plan = switch mode {
        case .lossless: .lossless
        case .exact: .exact
        case .compressed: .compress(choices.fitSize ? .size(choices.size) : .quality(choices.quality))
        }

        player.pause()

        Task {
            do {
                let ranges = try await whole.asyncMap { [Cut(start: $0.0, end: $0.1, keyframe: try await keyframe(file, before: $0.0))] } ?? cuts
                let running = Job(file, outputURL(file, "trim"), ranges.map { (mode == .lossless ? $0.keyframe : time($0.start), time($0.end)) }, plan)

                job = running
                syncTimer()

                defer {
                    job = nil
                    syncTimer()
                    redraw()
                }

                try await running.finish()
                status = .saved(running.output, "")
            } catch is CancellationError {
                status = .info("Export cancelled.")
            } catch {
                status = .info("Export failed.")
                showError(error)
            }
        }
    }

    // MARK: Drawing

    override func paint(_ p: Painter) {
        p.fill(bounds, Palette.background)
        p.fill(videoArea, Palette.black)

        if file == nil {
            p.button(prompt, "Open video", enabled(.open), hovered(.open))
            p.text("or drop a video file here", .smallCenter, box(prompt.minX - 60, prompt.maxY + 8, prompt.maxX + 60, prompt.maxY + 30), Palette.muted)
        }

        if docked {
            p.offset(panelOrigin.x, panelOrigin.y) { paintPanel(p) }
        }
    }

    private func paintPanel(_ p: Painter) {
        func point(_ value: Double?) -> String {
            value.map(Units.time) ?? "–"
        }

        p.button(stepBack, "−1f", loaded, hovered(.stepBack))
        p.button(stepForward, "+1f", loaded, hovered(.stepForward))
        p.button(setIn, "Set In  (I)", loaded, hovered(.setIn))
        p.button(setOut, "Set Out  (O)", loaded, hovered(.setOut))
        p.primaryButton(add, "Add segment  ↵", enabled(.add), hovered(.add))
        p.text("In  \(point(inPoint))      Out  \(point(outPoint))", .body, inOut, Palette.muted)
        paintCuts(p)
        paintBottom(p)
    }

    private func paintCuts(_ p: Painter) {
        let count = cuts.count
        let header = switch count {
        case 0: "Segments"
        case 1...visibleRows: "Segments  ·  \(count)"
        default: "Segments  ·  showing \(scroll + 1)–\(min(scroll + visibleRows, count)) of \(count)  ·  scroll for more"
        }

        p.text(header, .small, box(20, 56, 640, 76), Palette.muted)

        guard count > 0 else {
            p.round(row(0), 8, Palette.panel)
            return p.text("No segments yet. Set In and Out on the timeline, then Add segment. Add as many as you like.", .body, row(0).insetBy(dx: 16, dy: 0), Palette.muted)
        }

        let length = cuts.reduce(0) { $0 + $1.end - (mode == .lossless ? $1.keyframe.seconds : $1.start) }

        p.text("Output length  \(Units.time(length))", .small, box(640, 56, 940, 76), Palette.muted)

        for (index, row) in shownRows {
            let cut = cuts[index]
            let lead = cut.start - cut.keyframe.seconds
            let note = mode != .lossless ? "Frame-exact" : lead > 0.005 ? String(format: "Starts at keyframe %@  (+%.2f s)", Units.time(cut.keyframe.seconds), lead) : "Starts exactly on a keyframe"

            p.round(row, 8, Palette.panel)
            p.text("\(index + 1)", .body, box(row.minX + 14, row.minY, row.minX + 40, row.maxY), Palette.muted)
            p.field(startField(row), Units.time(cut.start), enabled(.start(index)), hovered(.start(index)), editing == .start(index))
            p.text("→", .body, box(row.minX + 168, row.minY, row.minX + 190, row.maxY), Palette.muted)
            p.field(endField(row), Units.time(cut.end), enabled(.end(index)), hovered(.end(index)), editing == .end(index))
            p.text(String(format: "%.2f s", cut.end - cut.start), .body, box(row.minX + 330, row.minY, row.minX + 440, row.maxY), Palette.muted)
            p.text(note, .small, box(row.minX + 450, row.minY, row.maxX - 50, row.maxY), Palette.muted)
            p.button(removeButton(row), "×", enabled(.remove(index)), hovered(.remove(index)))
        }
    }

    private func paintBottom(_ p: Painter) {
        let percent = job.map { String(format: "%.0f%%", $0.progress * 100) } ?? ""

        p.round(modes, 8, Palette.panel)

        for (area, item, label, output) in [(lossless, TrimItem.lossless, "Lossless", Output.lossless), (exact, .exact, "Frame-exact", .exact), (compressed, .compressed, "Compressed", .compressed)] {
            p.round(area, 6, mode == output ? Palette.buttonHover : hovered(item) ? Palette.panelHover : Palette.panel)
            p.text(label, .button, area, mode == output ? Palette.text : Palette.muted)
        }

        if mode == .compressed {
            p.field(targetValue, choices.fitSize ? Units.megabytes(choices.size) : "\(choices.quality)", enabled(.targetValue), hovered(.targetValue), editing == .targetValue)
            p.button(target, choices.fitSize ? "MB max  ▾" : "Quality  ▾", enabled(.target), hovered(.target))
        }

        switch status {
        case _ where job != nil: p.text("Exporting…  \(percent)", .body, statusArea, Palette.text)
        case .saved(let url, _): p.text("Saved \(url.lastPathComponent)  ·  click to show", .body, statusArea, Palette.accentHover)
        case .info(let message): p.text(message, .body, statusArea, Palette.text)
        case .hint: p.text(file == nil ? "Open a video to start." : modeHint, .body, statusArea, Palette.muted)
        }

        p.primaryButton(export, job == nil ? "Export" : "Cancel  \(percent)", loaded, hovered(.export))
    }

    private var modeHint: String {
        switch mode {
        case .lossless: "Lossless keeps the original quality. Cuts start on the nearest earlier keyframe."
        case .exact: "Frame-exact re-encodes on the GPU at the original bitrate."
        case .compressed: choices.fitSize ? "Lands just under \(Units.bytes(choices.size))" : "Lower = smaller file"
        }
    }

    private func row(_ slot: Int) -> CGRect {
        box(20, 80 + CGFloat(slot) * 36, 940, 112 + CGFloat(slot) * 36)
    }

    private func startField(_ row: CGRect) -> CGRect {
        box(row.minX + 44, row.minY + 3, row.minX + 164, row.maxY - 3)
    }

    private func endField(_ row: CGRect) -> CGRect {
        box(row.minX + 194, row.minY + 3, row.minX + 314, row.maxY - 3)
    }

    private func removeButton(_ row: CGRect) -> CGRect {
        box(row.maxX - 40, row.minY + 3, row.maxX - 6, row.maxY - 3)
    }
}

private func speedLabel(_ speed: Float) -> String {
    "\(Units.trimmed(Double(speed)))×"
}

private final class BarView: ItemView<BarItem> {
    private unowned let trim: TrimView
    private var drag: BarItem?

    init(_ trim: TrimView) {
        self.trim = trim
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { false }

    var busy: Bool { drag != nil || hover != nil }

    private func area(_ item: BarItem) -> CGRect {
        let right = bounds.width - 12
        let center = bounds.midX

        return switch item {
        case .seek: box(12, 0, right, 22)
        case .previous: box(center - 100, 24, center - 66, 56)
        case .back: box(center - 60, 24, center - 26, 56)
        case .play: box(center - 20, 22, center + 20, 58)
        case .forward: box(center + 26, 24, center + 60, 56)
        case .next: box(center + 66, 24, center + 100, 56)
        case .mute: box(12, 24, 44, 56)
        case .volume: box(48, 24, 140, 56)
        case .speed: box(right - 124, 26, right - 76, 54)
        case .edit: box(right - 70, 24, right - 38, 56)
        case .fullscreen: box(right - 32, 24, right, 56)
        }
    }

    private var track: CGRect { box(16, 9, bounds.width - 16, 13) }
    private var volumeTrack: CGRect { box(52, 38, 136, 42) }

    override func hit(_ point: CGPoint) -> BarItem? {
        [.seek, .previous, .back, .play, .forward, .next, .mute, .volume, .speed, .edit, .fullscreen].first { area($0).contains(point) }
    }

    override func moved(_ point: CGPoint) {
        trim.poke()
    }

    override func mouseDown(with event: NSEvent) {
        let item = hit(location(event))

        guard trim.loaded, item == .seek || item == .volume else { return super.mouseDown(with: event) }

        window?.makeFirstResponder(trim)
        drag = item
        follow(event, exact: false)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        follow(event, exact: false)
    }

    override func mouseUp(with event: NSEvent) {
        follow(event, exact: true)
        drag = nil
        super.mouseUp(with: event)
    }

    private func follow(_ event: NSEvent, exact: Bool) {
        let x = location(event).x

        switch drag {
        case .seek: trim.seek(share(x, track) * trim.duration, exact: exact)
        case .volume: trim.setVolume(share(x, volumeTrack))
        default: break
        }
    }

    private func share(_ x: CGFloat, _ track: CGRect) -> Double {
        Double(min(max((x - track.minX) / track.width, 0), 1))
    }

    override func activate(_ item: BarItem) {
        switch item {
        case .play: trim.togglePlay()
        case .previous: trim.openSibling(-1)
        case .next: trim.openSibling(1)
        case .back: trim.seek(by: -seekStep)
        case .forward: trim.seek(by: seekStep)
        case .mute: trim.toggleMute()
        case .speed: trim.pickSpeed(area(.speed))
        case .edit: trim.toggleView()
        case .fullscreen: trim.toggleFullscreen()
        case .seek, .volume: break
        }
    }

    private func x(_ seconds: Double) -> CGFloat {
        track.minX + (trim.duration > 0 ? min(max(seconds / trim.duration, 0), 1) : 0) * track.width
    }

    override func paint(_ p: Painter) {
        let position = trim.position
        let knob = x(position)
        let silent = trim.player.isMuted || trim.player.volume == 0
        let volumeKnob = volumeTrack.minX + (trim.player.isMuted ? 0 : CGFloat(trim.player.volume)) * volumeTrack.width

        p.fill(bounds, Palette.panel)
        p.round(track, 2, Palette.trackOff)
        p.round(box(track.minX, track.minY, knob, track.maxY), 2, Palette.accent)

        if trim.editView, trim.loaded {
            for cut in trim.cuts {
                if trim.mode == .lossless { band(p, cut.keyframe.seconds, cut.start, leadInColor) }

                band(p, cut.start, cut.end, segmentColor)
            }

            if let start = trim.inPoint { band(p, start, trim.outPoint ?? max(position, start), Palette.knobDim) }
        }

        p.circle(knob, track.midY, hover == .seek || drag == .seek ? 7 : 5, Palette.knob)

        for (item, name) in [(BarItem.previous, "backward.end"), (.back, "backward"), (.play, trim.playing ? "pause" : "play"), (.forward, "forward"), (.next, "forward.end"), (.mute, silent ? "speaker.slash" : "speaker.wave.2")] {
            p.iconButton(area(item), name, hover == item)
        }

        p.round(volumeTrack, 2, Palette.trackOff)
        p.round(box(volumeTrack.minX, volumeTrack.minY, volumeKnob, volumeTrack.maxY), 2, Palette.knob)
        p.circle(volumeKnob, volumeTrack.midY, hover == .volume || drag == .volume ? 6 : 4.5, Palette.knob)
        p.text("\(Units.time(position))  /  \(Units.time(trim.duration))", .body, box(152, 24, bounds.midX - 108, 56), Palette.text)

        if hover == .speed { p.round(area(.speed), 6, Palette.buttonHover) }

        p.text(speedLabel(trim.speed), .button, area(.speed), Palette.text)

        if trim.editView { p.round(area(.edit), 6, Palette.button) }

        p.iconButton(area(.edit), "pencil", hover == .edit)
        p.iconButton(area(.fullscreen), trim.fullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", hover == .fullscreen)
    }

    private func band(_ p: Painter, _ start: Double, _ end: Double, _ color: UInt32) {
        p.round(box(x(start), track.minY - 3, max(x(end), x(start) + 2), track.maxY + 3), 2, color)
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let self else { return nil }

        return try await transform(self)
    }
}
