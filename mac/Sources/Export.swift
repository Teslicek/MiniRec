@preconcurrency import AVFoundation
import os
import VideoToolbox

private let sizeMargin = 0.96
private let sampleCount = 12
private let minimumFitBitrate = 400_000.0

typealias Segment = (start: CMTime, end: CMTime)

func time(_ seconds: Double) -> CMTime {
    CMTime(seconds: seconds, preferredTimescale: 90_000)
}

enum Target {
    case quality(Int)
    case size(Int64)
}

enum Plan {
    case lossless
    case exact
    case compress(Target)
}

struct Probe {
    let seconds: Double
    let videoBitrate: Double
    let audioBitrate: Double

    init(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let (video, audio) = try await tracks(asset)

        seconds = try await asset.load(.duration).seconds
        videoBitrate = Double(try await video.load(.estimatedDataRate))
        audioBitrate = Double(try await audio?.load(.estimatedDataRate) ?? 0)
    }

    var sampledSeconds: Double {
        min(max(seconds * 0.2, 20), 60, seconds)
    }

    var sampleSegments: [Segment] {
        guard sampledSeconds < seconds else { return [(.zero, time(seconds))] }

        let slice = sampledSeconds / Double(sampleCount)

        return (0..<sampleCount).map { index in
            let start = seconds * Double(2 * index + 1) / Double(2 * sampleCount) - slice / 2

            return (time(start), time(start + slice))
        }
    }

    func fitBitrate(_ bytes: Int64, seconds: Double? = nil) throws -> Double {
        let seconds = seconds ?? self.seconds
        let bitrate = Double(bytes) * 8 * sizeMargin / seconds - audioBitrate

        guard bitrate >= minimumFitBitrate else {
            let smallest = Int64(((minimumFitBitrate + audioBitrate) * seconds / 8 / sizeMargin).rounded(.up))

            throw Failure("\(Units.bytes(bytes)) is too small for a \(Units.time(seconds)) video. The smallest size that still looks watchable is about \(Units.bytes(smallest)).")
        }

        return bitrate
    }
}

private func tracks(_ asset: AVAsset) async throws -> (video: AVAssetTrack, audio: AVAssetTrack?) {
    guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure("This file has no video stream") }

    return (video, try await asset.loadTracks(withMediaType: .audio).first)
}

func keyframe(_ url: URL, before moment: Double) async throws -> CMTime {
    let track = try await tracks(AVURLAsset(url: url)).video

    guard let cursor = track.makeSampleCursor(presentationTimeStamp: time(moment)) else {
        throw Failure("There is no video frame at \(Units.time(moment))")
    }

    while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue, cursor.stepInDecodeOrder(byCount: -1) != 0 {}

    return cursor.presentationTimeStamp
}

func outputURL(_ source: URL, _ label: String) -> URL {
    let name = source.deletingPathExtension().lastPathComponent

    return unusedURL(source.deletingLastPathComponent()) { $0 == 1 ? "\(name) (\(label)).mp4" : "\(name) (\(label) \($0)).mp4" }
}

final class Job: Sendable {
    let output: URL
    private let source: URL
    private let state = OSAllocatedUnfairLock(initialState: 0.0)
    private let task = OSAllocatedUnfairLock<Task<Void, Error>?>(initialState: nil)

    var progress: Double { state.withLock { $0 } }

    init(_ source: URL, _ output: URL, _ segments: [Segment], _ plan: Plan) {
        self.source = source
        self.output = output
        task.withLock { $0 = Task.detached { try await self.run(segments, plan) } }
    }

    func cancel() {
        task.withLock { $0?.cancel() }
    }

    func finish() async throws {
        do {
            try await task.withLock { $0 }?.value
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    private func run(_ segments: [Segment], _ plan: Plan) async throws {
        let asset = AVURLAsset(url: source)
        let (video, _) = try await tracks(asset)
        let segments = segments.isEmpty ? [(.zero, try await asset.load(.duration))] : segments
        let bitrate = Double(try await video.load(.estimatedDataRate))
        let joined = try await joined(asset, segments)

        switch plan {
        case .lossless: try await copy(joined)
        case .exact: try await encode(joined, [AVVideoAverageBitRateKey: bitrate])
        case .compress(.quality(let quality)): try await encode(joined, [kVTCompressionPropertyKey_Quality as String: Double(quality) / 100])
        case .compress(.size(let bytes)): try await fit(joined, bytes)
        }

        try Task.checkCancellation()
    }

    private func joined(_ asset: AVAsset, _ segments: [Segment]) async throws -> AVComposition {
        let composition = AVMutableComposition()
        let (video, audio) = try await tracks(asset)

        for track in [video, audio].compactMap({ $0 }) {
            guard let copy = composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure("Cannot read \(source.lastPathComponent)") }

            let available = try await track.load(.timeRange)
            var position = CMTime.zero

            copy.preferredTransform = try await track.load(.preferredTransform)

            for (start, end) in segments {
                let range = CMTimeRange(start: start, end: end).intersection(available)

                if !range.isEmpty {
                    try copy.insertTimeRange(range, of: track, at: position + range.start - start)
                }

                position = position + end - start
            }
        }

        return composition
    }

    private func copy(_ asset: AVAsset) async throws {
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { throw Failure("Cannot export \(source.lastPathComponent)") }

        let updates = Task {
            for await update in export.states(updateInterval: 0.1) {
                if case .exporting(let progress) = update { state.withLock { $0 = progress.fractionCompleted } }
            }
        }

        defer { updates.cancel() }

        try await export.export(to: output, as: .mp4)
    }

    private func fit(_ asset: AVAsset, _ bytes: Int64) async throws {
        let bitrate = try await Probe(source).fitBitrate(bytes, seconds: asset.load(.duration).seconds)

        try await encode(asset, [AVVideoAverageBitRateKey: bitrate])

        let first = try fileSize(output)

        guard first > bytes else { return }

        state.withLock { $0 = 0 }
        try FileManager.default.removeItem(at: output)
        try await encode(asset, [AVVideoAverageBitRateKey: bitrate * Double(bytes) / Double(first) * sizeMargin])

        let second = try fileSize(URL(filePath: output.path))

        guard second <= bytes else {
            throw Failure("The result was \(Units.bytes(second)), still over \(Units.bytes(bytes)). Try a slightly smaller target.")
        }
    }

    private func encode(_ asset: AVAsset, _ control: [String: Any]) async throws {
        nonisolated(unsafe) let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let (video, audio) = try await tracks(asset)
        let size = try await video.load(.naturalSize)
        let rate = Double(try await video.load(.nominalFrameRate))
        let length = try await asset.load(.duration).seconds
        let compression = control.merging([
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoExpectedSourceFrameRateKey: max(Int(rate.rounded()), 1),
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
        ]) { $1 }
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height, AVVideoCompressionPropertiesKey: compression]
        let frames = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        let encoded = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(frames, encoded)]

        encoded.transform = try await video.load(.preferredTransform)

        if let audio {
            pairs.append((AVAssetReaderTrackOutput(track: audio, outputSettings: nil), AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: try await audio.load(.formatDescriptions).first)))
        }

        for (output, input) in pairs {
            output.alwaysCopiesSampleData = false
            reader.add(output)
            writer.add(input)
        }

        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? Failure("Cannot re-encode \(source.lastPathComponent)")
        }

        writer.startSession(atSourceTime: .zero)

        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                for (index, pair) in pairs.enumerated() {
                    group.addTask { [state] in
                        await pump(pair.0, pair.1) { moment in
                            if index == 0 { state.withLock { $0 = min(max(moment.seconds / length, 0), 1) } }
                        }
                    }
                }
            }
        } onCancel: {
            reader.cancelReading()
        }

        guard !Task.isCancelled, reader.status == .completed else {
            writer.cancelWriting()
            try Task.checkCancellation()
            throw reader.error ?? writer.error ?? Failure("Cannot read \(source.lastPathComponent)")
        }

        await writer.finishWriting()

        guard writer.status == .completed else { throw writer.error ?? Failure("Cannot write \(output.lastPathComponent)") }
    }
}

private func pump(_ output: AVAssetReaderOutput, _ input: AVAssetWriterInput, _ report: @escaping @Sendable (CMTime) -> Void) async {
    nonisolated(unsafe) let (output, input) = (output, input)

    await withCheckedContinuation { finished in
        input.requestMediaDataWhenReady(on: DispatchQueue(label: "MiniRec.export")) {
            while input.isReadyForMoreMediaData {
                guard let sample = output.copyNextSampleBuffer(), input.append(sample) else {
                    input.markAsFinished()
                    return finished.resume()
                }

                report(sample.presentationTimeStamp)
            }
        }
    }
}
