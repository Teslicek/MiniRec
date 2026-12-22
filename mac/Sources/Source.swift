import AppKit
import AVFoundation
import CoreAudio
import ScreenCaptureKit

struct Monitor {
    let display: CGDirectDisplayID
    let id: String
    let name: String
    let size: (width: Int, height: Int)
    let refresh: Int

    var label: String { "\(name) · \(size.width)×\(size.height) · \(refresh) Hz" }

    @MainActor static func all() throws -> [Monitor] {
        let monitors = NSScreen.screens.compactMap { screen -> Monitor? in
            guard let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }

            let id = CGDisplayCreateUUIDFromDisplayID(display).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? "\(display)"

            return Monitor(display: display, id: id, name: screen.localizedName.replacing(/\ (Retina\ )?Display$/, with: ""), size: pixels(screen.frame.size, screen.backingScaleFactor), refresh: screen.maximumFramesPerSecond)
        }

        guard !monitors.isEmpty else { throw Failure("No monitors were found") }

        return monitors
    }
}

private func pixels(_ size: CGSize, _ scale: CGFloat) -> (width: Int, height: Int) {
    (Int(size.width * scale) & ~1, Int(size.height * scale) & ~1)
}

func fixedSize(_ height: Int) -> (width: Int, height: Int) {
    ((height * 16 / 9 + 1) & ~1, height)
}

struct Program {
    let window: SCWindow
    let process: String

    var label: String { "\(window.title ?? "")  (\(process))" }

    static func all() async throws -> [Program] {
        let own = ProcessInfo.processInfo.processIdentifier

        return try await shareable().windows.compactMap { window in
            guard window.windowLayer == 0, let app = window.owningApplication, app.processID != own, window.title?.isEmpty == false, window.frame.width >= 2, window.frame.height >= 2 else { return nil }
            guard window.isOnScreen || NSRunningApplication(processIdentifier: app.processID)?.activationPolicy == .regular else { return nil }

            return Program(window: window, process: app.applicationName)
        }
    }

    static func running(_ process: String) async throws -> Program? {
        let windows = try await all().filter { $0.process.caseInsensitiveCompare(process) == .orderedSame }

        return windows.first { $0.window.isOnScreen } ?? windows.first
    }
}

func shareable() async throws -> SCShareableContent {
    guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
        throw Failure("MiniRec needs permission to record the screen.\n\nTurn on MiniRec in System Settings › Privacy & Security › Screen & System Audio Recording, then open MiniRec again.")
    }

    return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
}

enum Source {
    case monitor(Monitor)
    case program(Program)

    func open() async throws -> (filter: SCContentFilter, size: (width: Int, height: Int)) {
        switch self {
        case .monitor(let monitor):
            guard let display = try await shareable().displays.first(where: { $0.displayID == monitor.display }) else {
                throw Failure("\(monitor.name) is not connected")
            }

            return (SCContentFilter(display: display, excludingWindows: []), monitor.size)
        case .program(let program):
            let filter = SCContentFilter(desktopIndependentWindow: program.window)

            return (filter, pixels(filter.contentRect.size, CGFloat(filter.pointPixelScale)))
        }
    }
}

struct Microphone {
    let id: String
    let name: String

    static func all() -> [Microphone] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices.map { Microphone(id: $0.uniqueID, name: $0.localizedName) }
    }

    static func preferred() -> Microphone? {
        AVCaptureDevice.default(for: .audio).map { Microphone(id: $0.uniqueID, name: $0.localizedName) }
    }
}

func outputDeviceName() -> String? {
    var device = AudioDeviceID()
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return nil }

    var name: Unmanaged<CFString>?

    size = UInt32(MemoryLayout<CFString?>.size)
    address.mSelector = kAudioObjectPropertyName

    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return nil }

    return name?.takeRetainedValue() as String?
}
