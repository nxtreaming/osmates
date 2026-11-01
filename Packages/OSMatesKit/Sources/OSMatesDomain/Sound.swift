import Foundation

// An engine machine's sound: whether the Mac plays what the guest plays, and whether the Mac's microphone reaches the
// guest (ADR-0099).
public struct SoundSettings: Codable, Hashable, Sendable {
    public var muted: Bool
    public var microphone: Bool

    public init(muted: Bool, microphone: Bool) {
        self.muted = muted
        self.microphone = microphone
    }

    // A machine the person makes.
    public static let standard = SoundSettings(muted: false, microphone: false)
    // An engine machine whose config.json has no sound, and one an agent makes, clones or runs.
    public static let quiet = SoundSettings(muted: true, microphone: false)
}

public enum MicrophoneState: String, Codable, Hashable, Sendable, CaseIterable {
    // The machine's microphone is off: the guest records zeros and macOS is not asked.
    case off
    // On, while the guest records nothing.
    case idle
    // macOS asks the person, and the guest records zeros meanwhile.
    case asking
    // macOS said no; System Settings > Privacy & Security > Microphone changes it.
    case denied
    // The Mac's input reaches the guest.
    case live
    // An agent drives the machine, and the guest records zeros until the person takes control (ADR-0077).
    case heldForAgent
    // The Mac's input did not start: the Mac has none, or its start failed.
    case unavailable
}

extension MicrophoneState {
    // "The microphone is ...".
    public var spoken: String {
        switch self {
        case .off: "off"
        case .idle: "on, and the guest records nothing"
        case .asking: "waiting for macOS to ask you"
        case .denied: "denied by macOS: allow OSMates in System Settings > Privacy & Security > Microphone"
        case .live: "live"
        case .heldForAgent: "held while an agent drives the machine"
        case .unavailable: "unavailable: the Mac's input did not start"
        }
    }
}

// macOS's answer for the machine's worker.
public enum MicrophoneAccess: String, Codable, Hashable, Sendable, CaseIterable {
    case undetermined, granted, denied
}

// OSMates' share of the delay, its ring and I/O buffer, beside the Mac device's own.
public struct SoundLatency: Codable, Hashable, Sendable {
    public var osmates: Milliseconds
    public var device: Milliseconds

    public init(osmates: Milliseconds, device: Milliseconds) {
        self.osmates = osmates
        self.device = device
    }
}

public struct SoundOutput: Codable, Hashable, Sendable {
    // What the guest played since the machine started, muted or not.
    public var frames: UInt64
    // The loudest sample of the last second, nil for silence.
    public var peak: Double?
    // The Mac's device while the Mac plays.
    public var device: String?
    public var underruns: Int
    public var latency: SoundLatency?

    public init(
        frames: UInt64, peak: Double? = nil, device: String? = nil, underruns: Int = 0, latency: SoundLatency? = nil
    ) {
        self.frames = frames
        self.peak = peak
        self.device = device
        self.underruns = underruns
        self.latency = latency
    }
}

public struct SoundInput: Codable, Hashable, Sendable {
    // What the guest recorded from the Mac since the machine started.
    public var frames: UInt64
    public var device: String?
    public var latency: SoundLatency?

    public init(frames: UInt64, device: String? = nil, latency: SoundLatency? = nil) {
        self.frames = frames
        self.device = device
        self.latency = latency
    }
}

// What `vm info` shows of a machine's sound: the worker's while it runs, the settings alone while it is stopped.
public struct SoundStatus: Codable, Hashable, Sendable {
    public var settings: SoundSettings
    public var output: SoundOutput?
    public var input: SoundInput?
    public var microphone: MicrophoneState
    // Nil where no worker asked macOS.
    public var access: MicrophoneAccess?
    // Isochronous transfers the controller skipped because their time passed.
    public var missedServices: Int

    public init(
        settings: SoundSettings, output: SoundOutput? = nil, input: SoundInput? = nil,
        microphone: MicrophoneState? = nil, access: MicrophoneAccess? = nil, missedServices: Int = 0
    ) {
        self.settings = settings
        self.output = output
        self.input = input
        self.microphone = microphone ?? (settings.microphone ? .idle : .off)
        self.access = access
        self.missedServices = missedServices
    }
}

extension SoundStatus {
    // As an agent reads it: without the names of the Mac's devices (ADR-0099).
    public var withoutMacDevices: SoundStatus {
        var status = self
        status.output?.device = nil
        status.input?.device = nil
        return status
    }
}

// What the machine's window shows, which changes only with a setting, the microphone or a Mac device.
public struct SoundReport: Codable, Hashable, Sendable {
    public var settings: SoundSettings
    public var microphone: MicrophoneState
    public var access: MicrophoneAccess?
    public var output: String?
    public var input: String?

    public init(
        settings: SoundSettings, microphone: MicrophoneState, access: MicrophoneAccess? = nil, output: String? = nil,
        input: String? = nil
    ) {
        self.settings = settings
        self.microphone = microphone
        self.access = access
        self.output = output
        self.input = input
    }
}

public enum SoundError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOnThisEngine

    public var description: String {
        switch self {
        case .notOnThisEngine: "Linux and macOS machines on Virtualization.framework have no sound yet."
        }
    }
}

// When macOS is asked for the microphone, when the Mac's input runs and what the machine shows (ADR-0099 point 10).
// Times are the host's, which runs on while the guest is held, so a held guest's capture ends.
public struct MicrophonePolicy: Hashable, Sendable {
    // How long the Mac's input stays on after the guest's last transfer from the microphone, and how long after a
    // failed start it is tried again while the guest captures.
    public static let linger = Duration.seconds(2)
    public static let inputRetry = Duration.seconds(1)

    public private(set) var setting: Bool
    public private(set) var access: MicrophoneAccess
    public private(set) var agentDrives: Bool
    // The Mac has an input device to record from, as far as the last start of its input showed.
    public private(set) var hasInput = true
    // When the Mac's input, which failed to start, is tried again; nil when it is not.
    private var inputRetryAt: Duration?
    private var hasAsked = false
    private var isAsking = false
    private var lastCapture: Duration?

    public init(setting: Bool, access: MicrophoneAccess, agentDrives: Bool = false) {
        self.setting = setting
        self.access = access
        self.agentDrives = agentDrives
    }

    // The person's change while the machine runs or is paused; true when macOS is to be asked now.
    public mutating func set(_ on: Bool) -> Bool {
        setting = on
        if !on { lastCapture = nil }
        // Turned on again after the Mac's input failed to start: it is tried afresh.
        if on, inputRetryAt != nil {
            hasInput = true
            inputRetryAt = nil
        }
        return on && ask()
    }

    // A transfer from the guest's microphone; true when macOS is to be asked now.
    public mutating func guestCaptures(at now: Duration) -> Bool {
        lastCapture = now
        return setting && ask()
    }

    public mutating func setAgentDrives(_ drives: Bool, at now: Duration) -> Bool {
        agentDrives = drives
        return setting && isCapturing(at: now) && ask()
    }

    public mutating func answered(_ access: MicrophoneAccess) {
        self.access = access
        isAsking = false
    }

    // Without a sound host the machine has nothing to record from, and nothing is tried.
    public mutating func setHasInput(_ hasInput: Bool) {
        self.hasInput = hasInput
        inputRetryAt = nil
    }

    public mutating func inputStarted() {
        hasInput = true
        inputRetryAt = nil
    }

    public mutating func inputFailed(at now: Duration) {
        hasInput = false
        inputRetryAt = now + Self.inputRetry
    }

    // Whether the Mac's input, which failed to start, is to be tried again now: while the guest captures, with macOS's
    // yes and no agent driving.
    public func retriesInput(at now: Duration) -> Bool {
        guard setting, access == .granted, !agentDrives, !isAsking, let inputRetryAt else { return false }
        return now >= inputRetryAt && isCapturing(at: now)
    }

    public func isCapturing(at now: Duration) -> Bool {
        lastCapture.map { now - $0 < Self.linger } ?? false
    }

    // Whether the Mac's input runs for the guest; it records zeros otherwise.
    public func captures(at now: Duration) -> Bool {
        state(at: now) == .live
    }

    public func state(at now: Duration) -> MicrophoneState {
        guard setting else { return .off }
        if isAsking { return .asking }
        if access == .denied { return .denied }
        if agentDrives { return .heldForAgent }
        if !hasInput { return .unavailable }
        return access == .granted && isCapturing(at: now) ? .live : .idle
    }

    // Once a run, only while the person has the machine and macOS has not answered.
    private mutating func ask() -> Bool {
        guard access == .undetermined, !agentDrives, !hasAsked, hasInput else { return false }
        hasAsked = true
        isAsking = true
        return true
    }
}
