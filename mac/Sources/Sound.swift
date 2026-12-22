import AppKit

enum Cue {
    case recordStart, recordStop, replayOn, replayOff

    private var notes: [Float] {
        switch self {
        case .recordStart: [587.33, 880]
        case .recordStop: [880, 587.33]
        case .replayOn: [1046.5, 1318.51, 1567.98]
        case .replayOff: [1567.98, 1318.51, 1046.5]
        }
    }

    @MainActor private static var playing: NSSound?

    @MainActor func play() async {
        Self.playing = NSSound(data: wave())
        Self.playing?.play()
        try? await Task.sleep(for: .seconds(Self.playing?.duration ?? 0))
    }

    private func wave() -> Data {
        let rate: Float = 44100
        var samples = [Int16](repeating: 0, count: Int(0.2 * rate))

        for (index, frequency) in notes.enumerated() {
            let count = Int((index + 1 == notes.count ? 0.2 : 0.085) * rate)

            for sample in 0..<count {
                let time = Float(sample) / rate
                let envelope = min(time / 0.004, 1) * exp(-time * 18) * (1 - Float(sample) / Float(count))

                samples.append(Int16(sin(2 * .pi * frequency * time) * envelope * 0.22 * Float(Int16.max)))
            }
        }

        let size = UInt32(samples.count * 2)
        var data = Data("RIFF".utf8)

        func append<T>(_ value: T) {
            withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
        }

        append(36 + size)
        data.append(Data("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(rate))
        append(UInt32(rate) * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(Data("data".utf8))
        append(size)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
