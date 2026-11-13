import Foundation

// A machine's camera on OSMates' own engine: whether the guest has one, and which of the Mac's cameras feeds it
// (ADR-0198).
public struct CameraSettings: Codable, Hashable, Sendable {
    public var on: Bool
    // The unique ID or the name of the Mac's camera, as macOS gives them; nil follows the camera macOS prefers.
    public var device: String?

    public init(on: Bool, device: String? = nil) {
        self.on = on
        self.device = device
    }

    // Every new machine and every clone, and a config.json without one.
    public static let off = CameraSettings(on: false)

    // A name or an ID macOS could give: 1 to 256 bytes of UTF-8 without control characters.
    public static func validate(device: String) throws {
        guard !device.isEmpty, device.utf8.count <= 256,
            !device.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw CameraError.invalidDevice }
    }
}

extension VirtualMachineEngineKind {
    public func takesCamera(_ system: GuestOperatingSystem?) -> Bool {
        has(.camera, for: system)
    }
}

public enum CameraState: String, Codable, Hashable, Sendable, CaseIterable {
    // The guest has no camera.
    case off
    // The guest has its camera and streams nothing.
    case idle
    // macOS asks the person, and the guest gets black frames meanwhile.
    case asking
    // macOS said no; System Settings > Privacy & Security > Camera changes it.
    case denied
    // The Mac's camera reaches the guest, and its light is on.
    case live
    // An agent drives the machine, and the guest gets black frames until the person takes control (ADR-0077).
    case heldForAgent
    // The Mac's camera did not start: the Mac has none, the chosen one is not connected, or its start failed.
    case unavailable
}

extension CameraState {
    // "The camera is ...".
    public var spoken: String {
        switch self {
        case .off: "off"
        case .idle: "on, and the guest streams nothing"
        case .asking: "waiting for macOS to ask you"
        case .denied: "denied by macOS: allow OSMates in System Settings > Privacy & Security > Camera"
        case .live: "live"
        case .heldForAgent: "held while an agent drives the machine"
        case .unavailable: "unavailable: the Mac's camera did not start"
        }
    }
}

// macOS's answer for the machine's worker.
public enum CameraAccess: String, Codable, Hashable, Sendable, CaseIterable {
    case undetermined, granted, denied
}

// What the guest streams: the format, size and rate it committed (ADR-0198).
public struct CameraStream: Codable, Hashable, Sendable, CustomStringConvertible {
    public enum Format: String, Codable, Hashable, Sendable, CaseIterable {
        // Motion JPEG: each frame a baseline JPEG.
        case mjpeg
        // Uncompressed 4:2:2, Y0 U Y1 V.
        case yuy2
    }

    public var format: Format
    public var width: Int
    public var height: Int
    public var framesPerSecond: Int

    public init(format: Format, width: Int, height: Int, framesPerSecond: Int) {
        self.format = format
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
    }

    public var description: String {
        "\(format == .mjpeg ? "MJPEG" : "YUY2") \(width) x \(height) at \(framesPerSecond) fps"
    }
}

// One of the Mac's cameras, as Machine Settings offers it.
public struct MacCameraChoice: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

// What `vm info` shows of a machine's camera: the worker's while it runs, the settings alone while it is stopped.
public struct CameraStatus: Codable, Hashable, Sendable {
    public var settings: CameraSettings
    public var state: CameraState
    // Nil where no worker asked macOS.
    public var access: CameraAccess?
    // What the guest last committed while the machine runs.
    public var stream: CameraStream?
    // The frames the guest got since the machine started, black ones among them.
    public var frames: UInt64
    // The Mac's camera while it is live.
    public var device: String?

    public init(
        settings: CameraSettings, state: CameraState? = nil, access: CameraAccess? = nil, stream: CameraStream? = nil,
        frames: UInt64 = 0, device: String? = nil
    ) {
        self.settings = settings
        self.state = state ?? (settings.on ? .idle : .off)
        self.access = access
        self.stream = stream
        self.frames = frames
        self.device = device
    }
}

extension CameraStatus {
    // As an agent reads it: without the Mac's cameras (ADR-0198).
    public var withoutMacDevices: CameraStatus {
        var status = self
        status.settings.device = nil
        status.device = nil
        return status
    }
}

// What the machine's window shows, which changes only with a setting, the state or the Mac's camera.
public struct CameraReport: Codable, Hashable, Sendable {
    public var settings: CameraSettings
    public var state: CameraState
    public var access: CameraAccess?
    public var device: String?

    public init(settings: CameraSettings, state: CameraState, access: CameraAccess? = nil, device: String? = nil) {
        self.settings = settings
        self.state = state
        self.access = access
        self.device = device
    }
}

public enum CameraError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOnThisMachine
    case invalidDevice

    public var description: String {
        switch self {
        case .notOnThisMachine:
            "Only Windows and Linux machines on OSMates' own engine have a camera."
        case .invalidDevice:
            "A camera is named by its name or unique ID: 1 to 256 bytes without control characters, or default."
        }
    }
}

// When macOS is asked for an engine machine's camera, when the Mac's camera runs and what the machine shows
// (ADR-0198). Times are the host's, which runs on while the guest is held, so a held guest's stream ends.
public struct CameraPolicy: Hashable, Sendable {
    // How long the Mac's camera stays on after the guest's last read of its stream, and how long after a failed start
    // it is tried again while the guest streams.
    public static let linger = Duration.seconds(2)
    public static let retry = Duration.seconds(1)

    public private(set) var setting: Bool
    public private(set) var access: CameraAccess
    public private(set) var agentDrives: Bool
    // The Mac's camera started, as far as its last start showed.
    public private(set) var hasCamera = true
    private var retryAt: Duration?
    private var hasAsked = false
    private var isAsking = false
    private var lastRead: Duration?

    public init(setting: Bool, access: CameraAccess, agentDrives: Bool = false) {
        self.setting = setting
        self.access = access
        self.agentDrives = agentDrives
    }

    // The person's change while the machine runs or is paused; true when macOS is to be asked now.
    public mutating func set(_ on: Bool) -> Bool {
        setting = on
        if !on { lastRead = nil }
        // Turned on again after the Mac's camera failed to start: it is tried afresh.
        if on, retryAt != nil {
            hasCamera = true
            retryAt = nil
        }
        return on && ask()
    }

    // The guest committed a stream or read one; true when macOS is to be asked now.
    public mutating func guestReads(at now: Duration) -> Bool {
        lastRead = now
        return setting && ask()
    }

    // The guest's stream ended: the Mac's camera has nothing to stay on for.
    public mutating func guestStopped() {
        lastRead = nil
    }

    public mutating func setAgentDrives(_ drives: Bool, at now: Duration) -> Bool {
        agentDrives = drives
        return setting && isStreaming(at: now) && ask()
    }

    public mutating func answered(_ access: CameraAccess) {
        self.access = access
        isAsking = false
    }

    // Without a camera host the machine has nothing to stream, and nothing is tried.
    public mutating func setHasCamera(_ hasCamera: Bool) {
        self.hasCamera = hasCamera
        retryAt = nil
    }

    // The chosen camera changed: the next start tries it.
    public mutating func deviceChanged() {
        hasCamera = true
        retryAt = nil
    }

    public mutating func cameraStarted() {
        hasCamera = true
        retryAt = nil
    }

    public mutating func cameraFailed(at now: Duration) {
        hasCamera = false
        retryAt = now + Self.retry
    }

    // Whether the Mac's camera, which failed to start, is to be tried again now: while the guest streams, with macOS's
    // yes and no agent driving.
    public func retries(at now: Duration) -> Bool {
        guard setting, access == .granted, !agentDrives, !isAsking, let retryAt else { return false }
        return now >= retryAt && isStreaming(at: now)
    }

    public func isStreaming(at now: Duration) -> Bool {
        lastRead.map { now - $0 < Self.linger } ?? false
    }

    // Whether the Mac's camera runs for the guest; it gets black frames otherwise.
    public func captures(at now: Duration) -> Bool {
        state(at: now) == .live
    }

    public func state(at now: Duration) -> CameraState {
        guard setting else { return .off }
        if isAsking { return .asking }
        if access == .denied { return .denied }
        if agentDrives { return .heldForAgent }
        if !hasCamera { return .unavailable }
        return access == .granted && isStreaming(at: now) ? .live : .idle
    }

    // Once a run, only while the person has the machine and macOS has not answered.
    private mutating func ask() -> Bool {
        guard access == .undetermined, !agentDrives, !hasAsked, hasCamera else { return false }
        hasAsked = true
        isAsking = true
        return true
    }
}
