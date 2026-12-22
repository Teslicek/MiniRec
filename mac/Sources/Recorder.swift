import AVFoundation
import ScreenCaptureKit

struct Ring {
    private var video: [CMSampleBuffer] = []
    private var audio: [CMSampleBuffer] = []
    private(set) var bytes = 0
    var seconds: Int

    init(_ seconds: Int) {
        self.seconds = seconds
    }

    var isEmpty: Bool { video.isEmpty }

    mutating func push(video sample: CMSampleBuffer) {
        guard !video.isEmpty || sample.isKeyframe else { return }

        let cutoff = sample.presentationTimeStamp - CMTime(value: Int64(seconds), timescale: 1)
        var expired = 0

        video.append(sample)
        bytes += sample.totalSampleSize

        while let next = video[(expired + 1)...].firstIndex(where: \.isKeyframe), video[next].presentationTimeStamp <= cutoff {
            expired = next
        }

        guard expired > 0 else { return }

        bytes -= video[..<expired].reduce(0) { $0 + $1.totalSampleSize }
        video.removeFirst(expired)

        let start = video[0].presentationTimeStamp
        let silent = audio.firstIndex { $0.presentationTimeStamp >= start } ?? audio.count

        bytes -= audio[..<silent].reduce(0) { $0 + $1.totalSampleSize }
        audio.removeFirst(silent)
    }

    mutating func push(audio sample: CMSampleBuffer) {
        guard !video.isEmpty else { return }

        audio.append(sample)
        bytes += sample.totalSampleSize
    }

    func save(_ url: URL, audio hasAudio: Bool) async throws -> URL {
        guard let first = video.first, let format = first.formatDescription else { throw Failure("Replay clip has no video") }

        let muxer = try Muxer(url, video: format, audio: hasAudio, start: first.presentationTimeStamp)
        var sound = audio[...]

        for sample in video {
            while let chunk = sound.first, chunk.presentationTimeStamp < sample.presentationTimeStamp {
                try muxer.append(audio: chunk)
                sound.removeFirst()
            }

            try muxer.append(video: sample)
        }

        try sound.forEach { try muxer.append(audio: $0) }
        return try await muxer.finish()
    }
}

final class PreviewSink: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private let lock = NSLock()
    private var shown = false

    var visible: Bool {
        get { lock.withLock { shown } }
        set { lock.withLock { shown = newValue } }
    }

    func show(_ image: CVPixelBuffer, at time: CMTime) throws {
        guard visible else { return }

        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(imageBuffer: image, formatDescription: CMFormatDescription(imageBuffer: image), sampleTiming: timing)

        if layer.sampleBufferRenderer.status == .failed {
            layer.sampleBufferRenderer.flush()
        }

        sample.sampleAttachments[0][.displayImmediately] = true
        layer.sampleBufferRenderer.enqueue(sample)
    }
}

struct Minimized: LocalizedError {
    let process: String
    let label: String

    var errorDescription: String? { "\(label) is minimized. Restore it and try again." }
}

private let programClosed = Failure("The program being captured was closed")

var displayAsleep: Bool {
    CGDisplayIsAsleep(CGMainDisplayID()) != 0
}

class Capture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let size: (width: Int, height: Int)
    fileprivate let media = DispatchQueue(label: "MiniRec.media", qos: .userInteractive)
    fileprivate var stopped = false
    private var started = false
    private let preview: PreviewSink
    private let failed: @MainActor (Capture, Error) -> Void
    private var stream: SCStream?
    private var filter = SCContentFilter()
    private var configuration = SCStreamConfiguration()
    private var interrupted = false
    private var watch: DispatchSourceTimer?

    fileprivate init(_ size: (width: Int, height: Int), _ preview: PreviewSink, _ failed: @escaping @MainActor (Capture, Error) -> Void) {
        self.size = size
        self.preview = preview
        self.failed = failed
    }

    fileprivate func start(_ source: Source, _ filter: SCContentFilter, _ native: (width: Int, height: Int), fps: Int, cursor: Bool, configure: (SCStreamConfiguration) -> Void = { _ in }) async throws {
        let scale = min(Double(size.width) / Double(native.width), Double(size.height) / Double(native.height))
        let fitted = CGSize(width: Double(native.width) * scale, height: Double(native.height) * scale)

        configuration.width = size.width
        configuration.height = size.height
        configuration.destinationRect = CGRect(x: (Double(size.width) - fitted.width) / 2, y: (Double(size.height) - fitted.height) / 2, width: fitted.width, height: fitted.height)
        configuration.scalesToFit = true
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.backgroundColor = .black
        configuration.showsCursor = cursor
        configuration.ignoreShadowsSingleWindow = true
        configuration.queueDepth = 8
        configure(configuration)
        self.filter = filter
        try await open()

        if case .program(let program) = source, !program.window.isOnScreen, await !deliversFrames() {
            await stop()
            throw Minimized(process: program.process, label: program.label)
        }

        if case .program(let program) = source {
            watchWindow(program.window.windowID)
        }
    }

    private func watchWindow(_ id: CGWindowID) {
        let timer = DispatchSource.makeTimerSource(queue: media)

        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            if let found = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [Any], found.isEmpty {
                self?.fail(programClosed)
            }
        }
        timer.resume()
        watch = timer
    }

    private func open() async throws {
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)

        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: media)

        if configuration.capturesAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: media)
        }

        if configuration.captureMicrophone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: media)
        }

        try await stream.startCapture()
        self.stream = stream
    }

    func resume() async {
        while media.sync(execute: { interrupted && !stopped }), !displayAsleep {
            do {
                try await open()
                media.sync { interrupted = false }
            } catch {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func deliversFrames() async -> Bool {
        for _ in 0..<20 where !media.sync(execute: { started }) {
            try? await Task.sleep(for: .milliseconds(50))
        }

        return media.sync { started }
    }

    func stop() async {
        media.sync { stopped = true }
        watch?.cancel()
        try? await stream?.stopCapture()
        stream = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        media.async {
            if displayAsleep {
                self.interrupted = true
            } else {
                let closed = self.filter.style == .window && (error as? SCStreamError)?.code == .noCaptureSource

                self.fail(closed ? programClosed : error)
            }
        }
    }

    fileprivate func fail(_ error: Error) {
        guard !stopped else { return }

        stopped = true
        Task { @MainActor in failed(self, error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopped, sample.isValid else { return }

        do {
            guard type == .screen else { return try audio(sample, microphone: type == .microphone) }

            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]

            guard attachments?.first?[.status] as? Int == SCFrameStatus.complete.rawValue, let image = sample.imageBuffer else { return }

            // The frames hold the screen's sRGB values, but macOS labels them Rec. 709.
            CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)

            started = true
            try video(image, at: sample.presentationTimeStamp)
            try preview.show(image, at: sample.presentationTimeStamp)
        } catch {
            fail(error)
        }
    }

    fileprivate func video(_ image: CVPixelBuffer, at time: CMTime) throws {}
    fileprivate func audio(_ sample: CMSampleBuffer, microphone: Bool) throws {}
}

final class PreviewSession: Capture, @unchecked Sendable {
    private static let longestSide = 1360

    static func start(_ source: Source, cursor: Bool, _ preview: PreviewSink, failed: @escaping @MainActor (Capture, Error) -> Void) async throws -> PreviewSession {
        let (filter, native) = try await source.open()
        let scale = min(1, Double(longestSide) / Double(max(native.width, native.height)))
        let session = PreviewSession((Int(Double(native.width) * scale) & ~1, Int(Double(native.height) * scale) & ~1), preview, failed)

        try await session.start(source, filter, native, fps: 30, cursor: cursor)
        return session
    }
}

final class Session: Capture, @unchecked Sendable {
    private enum Recording {
        case idle
        case waiting(URL)
        case writing(Muxer)
    }

    private static let pendingLimit = 16
    private static let starvedSeconds = 2

    let missingMicrophone: Bool
    private let fps: Int
    private let origin = CMClock.hostTimeClock.time
    private let encoder: VideoEncoder
    private let mixer: AudioMixer?
    private var ticker: DispatchSourceTimer?
    private var recording = Recording.idle
    private var ring: Ring?
    private var latest: CVPixelBuffer?
    private var slot = -1
    private var starved = 0
    private var keyframe = false

    static func start(_ source: Source, _ settings: Settings, replay: Int?, _ preview: PreviewSink, failed: @escaping @MainActor (Capture, Error) -> Void) async throws -> Session {
        let (filter, native) = try await source.open()
        let microphone = settings.microphone ? await availableMicrophone(settings.microphoneDevice) : nil
        let session = try Session(settings.output.map(fixedSize) ?? native, settings, microphone, replay, preview, failed)

        try await session.start(source, filter, native, fps: settings.fps, cursor: settings.cursor) {
            $0.capturesAudio = settings.systemAudio
            $0.sampleRate = sampleRate
            $0.channelCount = 2
            $0.captureMicrophone = microphone != nil
            $0.microphoneCaptureDeviceID = microphone
        }
        session.media.sync(execute: session.startTicking)
        return session
    }

    private static func availableMicrophone(_ id: String?) async -> String? {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { return nil }

        return id == nil ? Microphone.preferred()?.id : Microphone.all().first { $0.id == id }?.id
    }

    private init(_ size: (width: Int, height: Int), _ settings: Settings, _ microphone: String?, _ replay: Int?, _ preview: PreviewSink, _ failed: @escaping @MainActor (Capture, Error) -> Void) throws {
        fps = settings.fps
        missingMicrophone = settings.microphone && microphone == nil
        encoder = try VideoEncoder(size, fps: settings.fps, bitrate: settings.bitrate)
        mixer = settings.systemAudio || microphone != nil ? try AudioMixer(origin) : nil
        ring = replay.map(Ring.init)
        super.init(size, preview, failed)
    }

    private func startTicking() {
        let ticker = DispatchSource.makeTimerSource(flags: .strict, queue: media)

        ticker.schedule(deadline: .now(), repeating: 1 / Double(fps), leeway: .milliseconds(1))
        ticker.setEventHandler { [weak self] in self?.tick() }
        ticker.resume()
        self.ticker = ticker
    }

    private func tick() {
        guard !stopped else { return }

        do {
            let delay = max(CMTime(value: 3, timescale: Int32(fps)), CMTime(value: 1, timescale: 20))

            try fill(through: frame(at: CMClock.hostTimeClock.time - delay))
            try flushAudio()
        } catch {
            fail(error)
        }
    }

    private func frame(at time: CMTime) -> Int {
        Int(((time - origin).seconds * Double(fps)).rounded())
    }

    override fileprivate func video(_ image: CVPixelBuffer, at time: CMTime) throws {
        let next = frame(at: time)

        try fill(through: next - 1)
        latest = image
        try fill(through: next)
    }

    private func fill(through last: Int) throws {
        guard let latest else { return slot = max(slot, last) }

        slot = max(slot, last - fps)

        while slot < last {
            slot += 1
            try encode(latest, slot)
        }
    }

    private func encode(_ image: CVPixelBuffer, _ slot: Int) throws {
        guard encoder.pending < Self.pendingLimit else {
            starved += 1

            if starved > fps * Self.starvedSeconds {
                throw Failure("The video encoder has not accepted a frame for \(Self.starvedSeconds) seconds")
            }

            return
        }

        starved = 0
        try encoder.encode(image, at: origin + CMTime(value: Int64(slot), timescale: Int32(fps)), duration: CMTime(value: 1, timescale: Int32(fps)), keyframe: keyframe, on: media) { [weak self] result in
            guard let self, !stopped else { return }

            do {
                try encoded(result.get())
            } catch {
                fail(error)
            }
        }
        keyframe = false
    }

    private func encoded(_ sample: CMSampleBuffer) throws {
        if case .waiting(let url) = recording, sample.isKeyframe, let format = sample.formatDescription {
            recording = .writing(try Muxer(url, video: format, audio: mixer != nil, start: sample.presentationTimeStamp))
        }

        if case .writing(let muxer) = recording {
            try muxer.append(video: sample)
        }

        ring?.push(video: sample)
    }

    override fileprivate func audio(_ sample: CMSampleBuffer, microphone: Bool) throws {
        try mixer?.add(sample, microphone: microphone)
        try flushAudio()
    }

    private func flushAudio() throws {
        guard let chunk = try mixer?.flush(until: CMClock.hostTimeClock.time - CMTime(value: 1, timescale: 10)) else { return }

        if case .writing(let muxer) = recording {
            try muxer.append(audio: chunk)
        }

        ring?.push(audio: chunk)
    }

    func beginRecording(_ url: URL) {
        media.sync {
            recording = .waiting(url)
            keyframe = true
        }
    }

    func endRecording() async throws -> URL? {
        let finished = media.sync {
            defer { recording = .idle }

            return recording
        }

        guard case .writing(let muxer) = finished else { return nil }

        return try await muxer.finish()
    }

    func setReplay(_ seconds: Int?) {
        media.sync {
            guard let seconds else { return ring = nil }

            if ring == nil {
                ring = Ring(seconds)
                keyframe = true
            }

            ring?.seconds = seconds
        }
    }

    var replayBytes: Int? {
        media.sync { ring?.bytes }
    }

    func clip() -> ((URL) async throws -> URL)? {
        guard let ring = media.sync(execute: { ring }), !ring.isEmpty else { return nil }

        let hasAudio = mixer != nil

        return { try await ring.save($0, audio: hasAudio) }
    }

    override func stop() async {
        media.sync {
            ticker?.cancel()
            ticker = nil
        }
        await super.stop()
    }
}
