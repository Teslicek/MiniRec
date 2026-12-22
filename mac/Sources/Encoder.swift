import AVFoundation
import VideoToolbox

final class VideoEncoder {
    private let session: VTCompressionSession
    private(set) var pending = 0

    init(_ size: (width: Int, height: Int), fps: Int, bitrate: Int) throws {
        var created: VTCompressionSession?
        let hardware = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(size.width), height: Int32(size.height), codecType: kCMVideoCodecType_H264, encoderSpecification: hardware, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)

        guard status == noErr, let created else {
            throw Failure("The hardware H.264 encoder cannot record at \(size.width)×\(size.height) (code \(status)). Pick a smaller Output size.")
        }

        session = created

        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: max(fps / 2, 1),
            kVTCompressionPropertyKey_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCMFormatDescriptionTransferFunction_sRGB,
            kVTCompressionPropertyKey_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]

        try check(VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary))
        try check(VTCompressionSessionPrepareToEncodeFrames(session))
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }

    func encode(_ image: CVPixelBuffer, at time: CMTime, duration: CMTime, keyframe: Bool, on queue: DispatchQueue, deliver: @escaping (Result<CMSampleBuffer, Error>) -> Void) throws {
        let options = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil

        pending += 1
        try check(VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: time, duration: duration, frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, sample in
            queue.async {
                self?.pending -= 1

                guard let sample else {
                    if status != noErr { deliver(.failure(Failure("The video encoder failed (code \(status))"))) }
                    return
                }

                deliver(Result { try sample.detached() })
            }
        })
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw Failure("The video encoder failed (code \(status))") }
    }
}

extension CMSampleBuffer {
    var isKeyframe: Bool {
        sampleAttachments.first?[.notSync] as? Bool != true
    }

    fileprivate func detached() throws -> CMSampleBuffer {
        guard let data = dataBuffer else { throw Failure("The encoder returned no data") }

        let block = try data.withContiguousStorage { try copiedBlock($0) }
        let copy = try CMSampleBuffer(dataBuffer: block, formatDescription: formatDescription, numSamples: 1, sampleTimings: [CMSampleTimingInfo(duration: duration, presentationTimeStamp: presentationTimeStamp, decodeTimeStamp: .invalid)], sampleSizes: [block.dataLength])

        copy.sampleAttachments[0][.notSync] = isKeyframe ? nil : true
        return copy
    }
}

final class Muxer {
    let url: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput?
    private let start: CMTime

    init(_ url: URL, video format: CMFormatDescription, audio hasAudio: Bool, start: CMTime) throws {
        self.url = url
        self.start = start
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        audio = hasAudio ? AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000]) : nil

        for input in [video, audio].compactMap({ $0 }) {
            input.expectsMediaDataInRealTime = true
            writer.add(input)
        }

        guard writer.startWriting() else { throw failure }

        writer.startSession(atSourceTime: start)
    }

    func append(video sample: CMSampleBuffer) throws {
        try append(sample, video)
    }

    func append(audio sample: CMSampleBuffer) throws {
        if let audio, sample.presentationTimeStamp >= start {
            try append(sample, audio)
        }
    }

    private func append(_ sample: CMSampleBuffer, _ input: AVAssetWriterInput) throws {
        let deadline = ContinuousClock.now + .seconds(2)

        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing, ContinuousClock.now < deadline else { throw failure }

            usleep(500)
        }

        guard input.append(sample) else { throw failure }
    }

    func finish() async throws -> URL {
        video.markAsFinished()
        audio?.markAsFinished()
        await writer.finishWriting()

        guard writer.status == .completed else { throw failure }

        return url
    }

    private var failure: Error {
        writer.error ?? Failure("Cannot write \(url.path)")
    }
}
