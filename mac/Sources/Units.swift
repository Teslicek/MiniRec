import Foundation

enum BitrateUnit: String, CaseIterable {
    case kilobits = "kb/s"
    case kilobytes = "kB/s"
    case megabits = "Mb/s"
    case megabytes = "MB/s"

    var bits: Double {
        switch self {
        case .kilobits: 1e3
        case .kilobytes: 8e3
        case .megabits: 1e6
        case .megabytes: 8e6
        }
    }
}

enum TimeUnit: String, CaseIterable {
    case seconds = "sec"
    case minutes = "min"

    var seconds: Double { self == .seconds ? 1 : 60 }
}

enum Units {
    static let bitrates = 100_000...500_000_000
    static let frameRates = 1...360
    static let replayLengths = 10...20 * 60
    static let qualities = 1...100
    static let sizes: ClosedRange<Int64> = 1 << 20...100 << 30

    static func trimmed(_ value: Double) -> String {
        var text = String(format: "%.2f", value)

        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    static func length(_ seconds: Int, _ unit: TimeUnit) -> String {
        trimmed(Double(seconds) / unit.seconds)
    }

    static func amount(_ bits: Int, _ unit: BitrateUnit) -> String {
        trimmed(Double(bits) / unit.bits)
    }

    static func bitrate(_ bits: Int, _ unit: BitrateUnit) -> String {
        "\(amount(bits, unit)) \(unit.rawValue)"
    }

    static func bitrate(_ bits: Int) -> String {
        bitrate(bits, bits >= 1_000_000 ? .megabits : .kilobits)
    }

    static func duration(_ seconds: Int) -> String {
        switch (seconds / 60, seconds % 60) {
        case (0, let rest): "\(rest) s"
        case (let minutes, 0): "\(minutes) min"
        case (let minutes, let rest): "\(minutes) min \(rest) s"
        }
    }

    static func clock(_ seconds: Int) -> String {
        String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    static func megabytes(_ bytes: Int64) -> String {
        trimmed(Double(bytes) / Double(1 << 20))
    }

    static func bytes(_ bytes: Int64) -> String {
        bytes >= 1 << 30 ? "\(trimmed(Double(bytes) / Double(1 << 30))) GB" : "\(megabytes(bytes)) MB"
    }

    static func time(_ seconds: Double) -> String {
        let centis = Int((max(seconds, 0) * 100).rounded())
        let (hours, minutes, secs, cs) = (centis / 360_000, centis / 6000 % 60, centis / 100 % 60, centis % 100)

        return hours == 0 ? String(format: "%d:%02d.%02d", minutes, secs, cs) : String(format: "%d:%02d:%02d.%02d", hours, minutes, secs, cs)
    }

    static func parseBitrate(_ text: String, _ unit: BitrateUnit) throws -> Int {
        let compact = compacted(text)

        if let value = Double(compact) {
            return try checkBitrate(value * unit.bits)
        }

        guard let match = compact.wholeMatch(of: /([0-9.]+)([kKmMgG]?)([bB])(?:\/s|ps)?/), let value = Double(match.1) else {
            throw Failure("\"\(text)\" is not a bitrate.\n\nType a number with a unit, for example 25Mb, 3MB or 800kb.\nb = bits per second, B = bytes per second, k = thousand, M = million.")
        }

        let multipliers = ["k": 1e3, "m": 1e6, "g": 1e9]
        let multiplier = multipliers[match.2.lowercased()] ?? 1

        return try checkBitrate(value * multiplier * (match.3 == "B" ? 8 : 1))
    }

    private static func checkBitrate(_ value: Double) throws -> Int {
        guard value.isFinite, value < 1e15, bitrates.contains(Int(value.rounded())) else {
            throw Failure("\(value.isFinite && value < 1e15 ? bitrate(Int(value.rounded())) : "That") is out of range. Use \(bitrate(bitrates.lowerBound)) to \(bitrate(bitrates.upperBound)).")
        }

        return Int(value.rounded())
    }

    static func parseFrameRate(_ text: String) throws -> Int {
        guard let fps = Int(compacted(text).lowercased().replacing("fps", with: "")) else {
            throw Failure("\"\(text)\" is not a frame rate. Type a whole number like 60.")
        }

        guard frameRates.contains(fps) else {
            throw Failure("\(fps) FPS is out of range. Use \(frameRates.lowerBound) to \(frameRates.upperBound).")
        }

        return fps
    }

    static func parseQuality(_ text: String) throws -> Int {
        guard let quality = Int(compacted(text)) else {
            throw Failure("\"\(text)\" is not a quality level. Type a whole number like 85.")
        }

        guard qualities.contains(quality) else {
            throw Failure("Quality \(quality) is out of range. Use \(qualities.lowerBound) to \(qualities.upperBound).")
        }

        return quality
    }

    static func parseReplayLength(_ text: String, _ unit: TimeUnit) throws -> Int {
        let compact = compacted(text).lowercased()
        let seconds: Double?

        if let match = compact.wholeMatch(of: /([0-9]+):([0-5]?[0-9])/), let minutes = Double(match.1), let rest = Double(match.2) {
            seconds = minutes * 60 + rest
        } else if let match = compact.wholeMatch(of: /([0-9.]+)(m|min|s|sec)?/), let value = Double(match.1) {
            seconds = value * (match.2.map { $0.hasPrefix("m") ? 60 : 1 } ?? unit.seconds)
        } else {
            seconds = nil
        }

        guard let seconds else {
            throw Failure("\"\(text)\" is not a length. Type seconds like 30, or minutes like 2m or 1:30.")
        }

        guard seconds < 1e9, replayLengths.contains(Int(seconds.rounded())) else {
            throw Failure("Use \(duration(replayLengths.lowerBound)) to \(duration(replayLengths.upperBound)).")
        }

        return Int(seconds.rounded())
    }

    static func parseSize(_ text: String) throws -> Int64 {
        guard let match = compacted(text).uppercased().wholeMatch(of: /([0-9.]+)(GB|G|MB|M)?/), let value = Double(match.1) else {
            throw Failure("\"\(text)\" is not a file size. Type megabytes like 25, or add a unit: 500MB, 1.5GB.")
        }

        let size = value * Double(match.2?.hasPrefix("G") == true ? 1 << 30 : 1 << 20)

        guard size < 1e15, sizes.contains(Int64(size.rounded())) else {
            throw Failure("Use \(bytes(sizes.lowerBound)) to \(bytes(sizes.upperBound)).")
        }

        return Int64(size.rounded())
    }

    static func parseTime(_ text: String) throws -> Double {
        let parts = compacted(text).split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }

        guard parts.count <= 3, parts.allSatisfy({ $0.map { $0 >= 0 && $0.isFinite } == true }) else {
            throw Failure("\"\(text)\" is not a time. Use seconds (83.5), m:ss (1:23.5) or h:mm:ss (0:01:23.5).")
        }

        return parts.reduce(0) { $0 * 60 + ($1 ?? 0) }
    }

    private static func compacted(_ text: String) -> String {
        text.filter { !$0.isWhitespace }.replacing(",", with: ".")
    }
}
