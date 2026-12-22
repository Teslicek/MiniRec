import AVFoundation

let sampleRate = 48000

final class AudioMixer {
    private static let maximumJitter = sampleRate / 50
    private static let minimumChunk = sampleRate / 100

    private let origin: CMTime
    private let format: CMFormatDescription
    private var mixed: [Float] = []
    private var written = 0
    private var next: [Int?] = [nil, nil]
    private var converter: AVAudioConverter?

    init(_ origin: CMTime) throws {
        let description = AudioStreamBasicDescription(mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM, mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)

        self.origin = origin
        format = try CMAudioFormatDescription(audioStreamBasicDescription: description)
    }

    func add(_ sample: CMSampleBuffer, microphone: Bool) throws {
        guard sample.isValid, sample.numSamples > 0, let description = sample.formatDescription else { return }

        let input = AVAudioFormat(cmAudioFormatDescription: description)

        try sample.withAudioBufferList { list, _ in
            guard let native = AVAudioPCMBuffer(pcmFormat: input, bufferListNoCopy: list.unsafePointer), let buffer = try resampled(native), let channels = buffer.floatChannelData else { return }

            let source = microphone ? 1 : 0
            let left = channels[0]
            let right = channels[buffer.format.channelCount > 1 ? 1 : 0]
            let measured = Int(((sample.presentationTimeStamp - origin).seconds * Double(sampleRate)).rounded())
            let start = next[source].flatMap { abs($0 - measured) < Self.maximumJitter ? $0 : nil } ?? measured
            let count = Int(buffer.frameLength)
            let needed = (start + count - written) * 2

            next[source] = start + count

            if needed > mixed.count {
                mixed.append(contentsOf: repeatElement(0, count: needed - mixed.count))
            }

            for frame in max(0, written - start)..<max(count, max(0, written - start)) {
                let slot = (start + frame - written) * 2

                mixed[slot] += left[frame]
                mixed[slot + 1] += right[frame]
            }
        }
    }

    private func resampled(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer? {
        if buffer.format.commonFormat == .pcmFormatFloat32, !buffer.format.isInterleaved, buffer.format.sampleRate == Double(sampleRate) {
            return buffer
        }

        guard let target = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: buffer.format.channelCount) else { return nil }

        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }

        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 64

        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

        var pending: AVAudioPCMBuffer? = buffer
        var failure: NSError?

        converter.convert(to: output, error: &failure) { _, status in
            defer { pending = nil }

            status.pointee = pending == nil ? .noDataNow : .haveData
            return pending
        }

        if let failure { throw failure }

        return output
    }

    func flush(until time: CMTime) throws -> CMSampleBuffer? {
        let frames = Int((time - origin).seconds * Double(sampleRate)) - written

        guard frames >= Self.minimumChunk else { return nil }

        let ready = min(frames * 2, mixed.count)
        var pcm = mixed[..<ready].map { Int16(min(max($0, -1), 1) * Float(Int16.max)) }

        pcm.append(contentsOf: repeatElement(0, count: frames * 2 - ready))
        mixed.removeFirst(ready)

        let block = try pcm.withUnsafeBytes { try copiedBlock($0) }
        let sample = try CMSampleBuffer(dataBuffer: block, formatDescription: format, numSamples: frames, presentationTimeStamp: origin + CMTime(value: Int64(written), timescale: Int32(sampleRate)), packetDescriptions: [])

        written += frames
        return sample
    }
}

func copiedBlock(_ bytes: UnsafeRawBufferPointer) throws -> CMBlockBuffer {
    let block = try CMBlockBuffer(length: bytes.count)

    try block.replaceDataBytes(with: bytes)
    return block
}
