import AppKit

private let open = box(20, 16, 132, 48)
private let info = box(20, 54, 620, 80)
private let targetRow = box(20, 92, 620, 136)
private let tabs = box(150, 100, 400, 128)
private let qualityTab = box(152, 102, 274, 126)
private let sizeTab = box(276, 102, 398, 126)
private let valueRow = box(20, 144, 620, 188)
private let valueField = box(150, 152, 230, 180)
private let presets = box(238, 152, 372, 180)
private let replaceRow = box(20, 196, 620, 240)
private let hint = box(20, 248, 620, 292)
private let statusArea = box(20, 312, 456, 348)
private let start = box(470, 312, 620, 348)

enum Status {
    case hint
    case info(String)
    case saved(URL, String)
}

enum CompressItem: CaseIterable {
    case open, qualityTab, sizeTab, value, presets, replace, start, status

    var rect: CGRect {
        switch self {
        case .open: MiniRec.open
        case .qualityTab: MiniRec.qualityTab
        case .sizeTab: MiniRec.sizeTab
        case .value: valueField
        case .presets: MiniRec.presets
        case .replace: replaceRow
        case .start: MiniRec.start
        case .status: statusArea
        }
    }
}

@MainActor
final class CompressWindow: NSObject, NSWindowDelegate {
    private let view = CompressView(frame: CGRect(x: 0, y: 0, width: 640, height: 368))
    private lazy var window = makeWindow("MiniRec Compress", view.frame.size, [.titled, .closable, .miniaturizable], view, self)

    func open(_ folder: URL) throws {
        if !window.isVisible, !window.isMiniaturized {
            try view.reset(folder)
            window.title = "MiniRec Compress"
        }

        present(window)
    }

    func windowWillClose(_ notification: Notification) {
        view.cancelEdit()
        Task { await shutDown() }
        leaveDock()
    }

    func shutDown() async {
        await view.stop()
    }
}

final class CompressView: ItemView<CompressItem> {
    private var folder = URL.moviesDirectory
    private var file: URL?
    private var probe: Probe?
    private var facts = ""
    private var choices = CompressSettings()
    private var job: Job?
    private var estimate: (quality: Int, job: Job)?
    private var expected: (quality: Int, bytes: Int64)?
    private var status = Status.hint
    private var timer: Timer?

    func reset(_ folder: URL) throws {
        self.folder = folder
        choices = try CompressSettings.load()
        file = nil
        probe = nil
        facts = ""
        expected = nil
        status = .hint
        needsDisplay = true
    }

    func stop() async {
        let running = [job, estimate?.job].compactMap { $0 }

        file = nil
        running.forEach { $0.cancel() }

        for job in running {
            try? await job.finish()
        }
    }

    override func hit(_ point: CGPoint) -> CompressItem? {
        CompressItem.allCases.first { $0.rect.contains(point) }
    }

    override func enabled(_ item: CompressItem) -> Bool {
        switch item {
        case .start: return file != nil
        case .status:
            if case .saved = status { return true }

            return false
        default: return job == nil
        }
    }

    override func activate(_ item: CompressItem) {
        attempt {
            switch item {
            case .open: if let url = pickVideo(folder) { load(url) }
            case .qualityTab, .sizeTab:
                choices.fitSize = item == .sizeTab
                try save()
            case .value:
                edit(item, fieldTextArea(valueField), choices.fitSize ? Units.megabytes(choices.size) : "\(choices.quality)") { text in
                    attempt {
                        if self.choices.fitSize {
                            self.choices.size = try Units.parseSize(text)
                        } else {
                            self.choices.quality = try Units.parseQuality(text)
                        }

                        try self.save()
                    }
                }
            case .presets: choosePreset()
            case .replace:
                choices.replace.toggle()
                try save()
            case .start:
                if let job {
                    job.cancel()
                } else {
                    compress()
                }
            case .status: if case .saved(let url, _) = status { reveal(url) }
            }
        }
        needsDisplay = true
    }

    private func load(_ url: URL) {
        Task {
            do {
                let probe = try await Probe(url)

                facts = "\(Units.bytes(try fileSize(url)))  ·  \(Units.time(probe.seconds))  ·  video \(Units.bitrate(Int(probe.videoBitrate)))"
                folder = url.deletingLastPathComponent()
                file = url
                self.probe = probe
                expected = nil
                status = .hint
                window?.title = "MiniRec Compress  ·  \(url.lastPathComponent)"
                refreshEstimate()
            } catch {
                showError(error)
            }
        }
    }

    private func choosePreset() {
        let anchor = CGPoint(x: presets.minX, y: presets.maxY + 4)

        if choices.fitSize {
            popupMenu(self, anchor, sizePresets.map(Units.bytes), sizePresets.indices.filter { sizePresets[$0] == choices.size }) { index in
                self.choices.size = sizePresets[index]
                attempt(self.save)
            }
        } else {
            popupMenu(self, anchor, qualityPresets.map { "\($0.0)  ·  \($0.1)" }, qualityPresets.indices.filter { qualityPresets[$0].1 == choices.quality }) { index in
                self.choices.quality = qualityPresets[index].1
                attempt(self.save)
            }
        }
    }

    private func save() throws {
        try choices.save()
        status = .hint
        refreshEstimate()
    }

    private func refreshEstimate() {
        needsDisplay = true
        syncTimer()

        if let estimate {
            return estimate.job.cancel()
        }

        guard !choices.fitSize, job == nil, expected?.quality != choices.quality, let file, let probe else { return }

        let quality = choices.quality
        let sample = Job(file, outputURL(file, "estimate"), probe.sampleSegments, .compress(.quality(quality)))

        estimate = (quality, sample)
        syncTimer()

        Task {
            do {
                try await sample.finish()

                let bytes = try fileSize(sample.output)

                try FileManager.default.removeItem(at: sample.output)

                if self.file == file {
                    expected = (quality, Int64(Double(bytes) / probe.sampledSeconds * probe.seconds))
                }
            } catch is CancellationError {
            } catch {
                expected = (quality, 0)
                showError(error)
            }

            estimate = nil
            refreshEstimate()
        }
    }

    private func compress() {
        guard let file, let probe else { return }

        if choices.fitSize {
            do {
                _ = try probe.fitBitrate(choices.size)
            } catch {
                return status = .info(error.localizedDescription)
            }
        }

        let running = Job(file, outputURL(file, choices.replace ? "compressing" : "compressed"), [], .compress(choices.fitSize ? .size(choices.size) : .quality(choices.quality)))

        estimate?.job.cancel()
        job = running
        status = .hint
        syncTimer()

        Task {
            do {
                try await running.finish()
                status = try finished(file, running.output)
            } catch is CancellationError {
                status = .info("Compression cancelled.")
            } catch {
                status = .info("Compression failed, the original is untouched.")
                showError(error)
            }

            job = nil
            refreshEstimate()
        }
    }

    private func finished(_ source: URL, _ output: URL) throws -> Status {
        let (before, after) = (try fileSize(source), try fileSize(output))

        guard after < before else {
            try FileManager.default.removeItem(at: output)
            return .info("That setting would make it bigger (\(Units.bytes(after)) vs \(Units.bytes(before))). Original kept, try a lower value.")
        }

        let summary = String(format: "%@ to %@, %.0f%% smaller", Units.bytes(before), Units.bytes(after), (1 - Double(after) / Double(before)) * 100)

        guard choices.replace else { return .saved(output, summary) }

        do {
            try FileManager.default.trashItem(at: source, resultingItemURL: nil)
        } catch {
            try FileManager.default.removeItem(at: output)
            throw Failure("\(error.localizedDescription)\n\nThe original was kept and the compressed copy was discarded.")
        }

        try FileManager.default.moveItem(at: output, to: source)
        return .saved(source, summary)
    }

    private func syncTimer() {
        guard job != nil || estimate != nil else {
            timer?.invalidate()
            return timer = nil
        }

        if timer == nil {
            let ticking = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.needsDisplay = true }
            }

            RunLoop.main.add(ticking, forMode: .common)
            timer = ticking
        }
    }

    private var note: String {
        if choices.fitSize {
            guard let probe else { return "Lands just under this size" }

            do {
                return "about \(Units.bitrate(Int(try probe.fitBitrate(choices.size)))) video for this file"
            } catch {
                return error.localizedDescription
            }
        }

        if let expected, expected.quality == choices.quality, expected.bytes > 0, let file, let original = try? fileSize(file) {
            let change = (1 - Double(expected.bytes) / Double(original)) * 100

            return String(format: "≈ %@, about %.0f%% %@", Units.bytes(expected.bytes), abs(change), change > 0 ? "smaller" : "bigger")
        }

        return estimate == nil ? "Lower = smaller file" : "Estimating size…"
    }

    override func paint(_ p: Painter) {
        let idle = job == nil
        let fitSize = choices.fitSize
        let percent = job.map { String(format: "%.0f%%", $0.progress * 100) } ?? ""

        p.fill(bounds, Palette.background)
        p.button(open, "Open video", idle, hovered(.open))
        p.text(file?.lastPathComponent ?? "No video open", .body, box(146, 16, 620, 48), file == nil ? Palette.muted : Palette.text)
        p.text(facts, .small, info, Palette.muted)

        p.round(targetRow, 8, Palette.panel)
        p.text("Compress to", .body, box(targetRow.minX + 16, targetRow.minY, tabs.minX - 8, targetRow.maxY), Palette.muted)
        p.round(tabs, 7, Palette.field)

        for (item, label, selected) in [(CompressItem.qualityTab, "Quality", !fitSize), (.sizeTab, "File size", fitSize)] {
            p.round(item.rect, 6, selected ? Palette.buttonHover : hovered(item) ? Palette.panelHover : Palette.field)
            p.text(label, .button, item.rect, selected ? Palette.text : Palette.muted)
        }

        let preset = fitSize ? "MB" : qualityPresets.first { $0.1 == choices.quality }?.0 ?? "Custom"

        p.round(valueRow, 8, Palette.panel)
        p.text(fitSize ? "File size" : "Quality", .body, box(valueRow.minX + 16, valueRow.minY, valueField.minX - 8, valueRow.maxY), Palette.muted)
        p.field(valueField, fitSize ? Units.megabytes(choices.size) : "\(choices.quality)", idle, hovered(.value), editing != nil)
        p.button(presets, "\(preset)  ▾", idle, hovered(.presets))
        p.text(note, .small, box(presets.maxX + 16, valueRow.minY, valueRow.maxX - 16, valueRow.maxY), Palette.muted)

        p.round(replaceRow, 8, hovered(.replace) ? Palette.panelHover : Palette.panel)
        p.text("Replace original  (moves it to the Trash)", .body, box(replaceRow.minX + 16, replaceRow.minY, replaceRow.maxX - 72, replaceRow.maxY), Palette.muted)
        p.toggle(box(replaceRow.maxX - 56, replaceRow.midY - 11, replaceRow.maxX - 16, replaceRow.midY + 11), choices.replace, idle)

        p.text(fitSize ? "Picks the bitrate that fits, and re-encodes once if it lands over." : "Keeps quality where the picture moves and saves space where it doesn't.", .small, box(hint.minX, hint.minY, hint.maxX, hint.minY + 20), Palette.muted)
        p.text(choices.replace ? "The compressed file takes the original's name." : "Saved next to the original as \"name (compressed).mp4\".", .small, box(hint.minX, hint.minY + 20, hint.maxX, hint.maxY), Palette.muted)

        switch status {
        case _ where !idle: p.text("Compressing…  \(percent)", .body, statusArea, Palette.text)
        case .saved(_, let summary): p.text("Saved  ·  \(summary)  ·  click to show", .body, statusArea, Palette.accentHover)
        case .info(let message): p.text(message, .body, statusArea, Palette.text)
        case .hint: p.text(file == nil ? "Open a video to start." : "Ready.", .body, statusArea, Palette.muted)
        }

        p.primaryButton(start, idle ? "Compress" : "Cancel  \(percent)", file != nil, hovered(.start))
    }
}
