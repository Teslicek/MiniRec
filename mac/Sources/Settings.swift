import Foundation

private let defaultDevice = "default"
private let unbound = "none"
private let sourceOutput = "source"

let outputHeights = [2160, 1440, 1080, 720, 480]
let qualityPresets = [("Small", 40), ("Balanced", 50), ("High", 60)]
let sizePresets: [Int64] = [10 << 20, 25 << 20, 50 << 20, 100 << 20, 500 << 20]

enum Ini {
    static let url = URL.applicationSupportDirectory.appending(path: "MiniRec/MiniRec.ini")

    private static func lines() throws -> [(key: String, value: String)] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }

        return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).enumerated().map { index, line in
            guard let split = line.firstIndex(of: "=") else {
                throw Failure("Invalid line \(index + 1) in \(url.path):\n\(line)")
            }

            return (line[..<split].trimmingCharacters(in: .whitespaces), line[line.index(after: split)...].trimmingCharacters(in: .whitespaces))
        }
    }

    static func read() throws -> [String: String] {
        try Dictionary(lines(), uniquingKeysWith: { $1 })
    }

    static func write(_ values: [(String, String)]) throws {
        let kept = try lines().filter { line in !values.contains { $0.0 == line.key } }

        try createFolder(url.deletingLastPathComponent())
        try (values + kept).map { "\($0.0)=\($0.1)\n" }.joined().write(to: url, atomically: true, encoding: .utf8)
    }

    static func invalid(_ key: String, _ value: String) -> Failure {
        Failure("Invalid line in \(url.path):\n\(key)=\(value)")
    }

    static func apply<T>(_ values: [String: String], _ key: String, _ target: inout T, _ parse: (String) throws -> T?) throws {
        guard let value = values[key] else { return }
        guard let parsed = try? parse(value) else { throw invalid(key, value) }

        target = parsed
    }
}

struct CompressSettings {
    var fitSize = false
    var quality = qualityPresets[1].1
    var size = sizePresets[1]
    var replace = false

    static func load() throws -> Self {
        let values = try Ini.read()
        var choices = Self()

        try Ini.apply(values, "compress_fit_size", &choices.fitSize) { Bool($0) }
        try Ini.apply(values, "compress_quality", &choices.quality) { try Units.parseQuality($0) }
        try Ini.apply(values, "compress_size", &choices.size) { Int64($0).flatMap { Units.sizes.contains($0) ? $0 : nil } }
        try Ini.apply(values, "compress_replace", &choices.replace) { Bool($0) }
        return choices
    }

    func save() throws {
        try Ini.write([("compress_fit_size", "\(fitSize)"), ("compress_quality", "\(quality)"), ("compress_size", "\(size)"), ("compress_replace", "\(replace)")])
    }
}

struct PlayerSettings {
    var volume = 1.0
    var muted = false
    var window: CGRect?

    static func load() throws -> Self {
        let values = try Ini.read()
        var player = Self()

        try Ini.apply(values, "player_volume", &player.volume) { Double($0).flatMap { (0...1).contains($0) ? $0 : nil } }
        try Ini.apply(values, "player_muted", &player.muted) { Bool($0) }
        try Ini.apply(values, "player_window", &player.window) {
            let parts = $0.split(separator: ",").compactMap { Int($0) }

            return parts.count == 4 ? CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3]) : nil
        }
        return player
    }

    func save() throws {
        let frame = window.map { [("player_window", [$0.minX, $0.minY, $0.width, $0.height].map { String(Int($0)) }.joined(separator: ","))] } ?? []

        try Ini.write([("player_volume", "\(volume)"), ("player_muted", "\(muted)")] + frame)
    }
}

struct Settings {
    var monitor: String
    var captureProgram: String?
    var output: Int?
    var fps = 60
    var bitrate: Int
    var bitrateUnit = BitrateUnit.megabits
    var systemAudio = true
    var microphone = true
    var microphoneDevice: String?
    var cursor = true
    var replay = false
    var replaySeconds = 120
    var replayUnit = TimeUnit.seconds
    var hotkeys = defaultBindings
    var folder = URL.moviesDirectory.appending(path: "MiniRec")

    init(_ monitor: Monitor) {
        self.monitor = monitor.id
        bitrate = bitratePresets(monitor.size, fps, .megabits)[1].1
    }

    static func load(_ monitor: Monitor) throws -> Self {
        let values = try Ini.read()
        var settings = Self(monitor)

        try Ini.apply(values, "monitor", &settings.monitor) { $0 }
        try Ini.apply(values, "capture_program", &settings.captureProgram) { $0 == unbound ? .some(nil) : $0 }
        try Ini.apply(values, "output", &settings.output) { $0 == sourceOutput ? .some(nil) : Int($0).flatMap { outputHeights.contains($0) ? $0 : nil } }
        try Ini.apply(values, "fps", &settings.fps) { try Units.parseFrameRate($0) }
        try Ini.apply(values, "bitrate", &settings.bitrate) { try Units.parseBitrate($0, .kilobits) }
        try Ini.apply(values, "bitrate_unit", &settings.bitrateUnit) { BitrateUnit(rawValue: $0) }
        try Ini.apply(values, "system_audio", &settings.systemAudio) { Bool($0) }
        try Ini.apply(values, "microphone", &settings.microphone) { Bool($0) }
        try Ini.apply(values, "microphone_device", &settings.microphoneDevice) { $0 == defaultDevice ? .some(nil) : $0 }
        try Ini.apply(values, "cursor", &settings.cursor) { Bool($0) }
        try Ini.apply(values, "replay", &settings.replay) { Bool($0) }
        try Ini.apply(values, "replay_seconds", &settings.replaySeconds) { try Units.parseReplayLength($0, .seconds) }
        try Ini.apply(values, "replay_unit", &settings.replayUnit) { TimeUnit(rawValue: $0) }
        try Ini.apply(values, "folder", &settings.folder) { $0.isEmpty ? nil : URL(filePath: $0) }

        for action in Action.allCases {
            var hotkey = settings.hotkeys[action]

            try Ini.apply(values, action.key, &hotkey) { $0 == unbound ? .some(nil) : Hotkey($0) }
            settings.hotkeys[action] = hotkey
        }

        return settings
    }

    func save() throws {
        let values: [(String, String)] = [
            ("monitor", monitor),
            ("capture_program", captureProgram ?? unbound),
            ("output", output.map(String.init) ?? sourceOutput),
            ("fps", "\(fps)"),
            ("bitrate", "\(bitrate)b"),
            ("bitrate_unit", bitrateUnit.rawValue),
            ("system_audio", "\(systemAudio)"),
            ("microphone", "\(microphone)"),
            ("microphone_device", microphoneDevice ?? defaultDevice),
            ("cursor", "\(cursor)"),
            ("replay", "\(replay)"),
            ("replay_seconds", "\(replaySeconds)"),
            ("replay_unit", replayUnit.rawValue),
            ("folder", folder.path),
        ]

        try Ini.write(values + Action.allCases.map { ($0.key, hotkeys[$0]?.encoded ?? unbound) })
    }
}

func fpsPresets(_ refresh: Int) -> [Int] {
    Set([24, 30, 60, 120, 144, 165, 240, 360].filter { $0 <= refresh } + [refresh]).sorted()
}

func bitratePresets(_ size: (width: Int, height: Int), _ fps: Int, _ unit: BitrateUnit) -> [(String, Int)] {
    [("Low", 12), ("Medium", 6), ("High", 3)].map { name, divisor in
        let bits = size.width * size.height * fps / divisor

        return ("\(name)  ·  \(Units.bitrate(bits, unit))", bits)
    }
}
