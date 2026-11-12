import Foundation

// A machine's sound: whether the Mac plays what the guest plays, and whether the Mac's microphone reaches the guest
// (ADR-0099, ADR-0144).
public struct SoundSettings: Codable, Hashable, Sendable {
    public var muted: Bool
    public var microphone: Bool

    public init(muted: Bool, microphone: Bool) {
        self.muted = muted
        self.microphone = microphone
    }

    // A machine the person makes.
    public static let standard = SoundSettings(muted: false, microphone: false)
    // A machine whose config.json has no sound, and one an agent makes, clones or runs.
    public static let quiet = SoundSettings(muted: true, microphone: false)
}

extension VirtualMachineEngineKind {
    // Whether every machine of this system on this engine has sound. A Linux machine on Virtualization.framework has it
    // only with settings, which a desktop whose kernel loads virtio_snd gets at its creation (ADR-0144 point 10).
    public func takesSound(_ system: GuestOperatingSystem?) -> Bool {
        has(.sound, for: system)
    }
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
    // A run on Virtualization.framework records the Mac's input; its streams hold for the run (ADR-0144).
    case connected
    // Turned off, while this run still records the Mac's input.
    case untilStop
    // On, while this run records silence: it started with the microphone off or under an agent's lease.
    case nextStart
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
        case .connected: "on for this run: the guest hears the Mac's microphone when it records"
        case .untilStop: "off from the next start from its disk; this run still hears the Mac's microphone"
        case .nextStart: "on from the next start from its disk that no agent's session holds"
        }
    }

    // The Mac's input reaches the guest, or can at any time in this run.
    public var reachesGuest: Bool {
        switch self {
        case .live, .connected, .untilStop: true
        case .off, .idle, .asking, .denied, .heldForAgent, .unavailable, .nextStart: false
        }
    }
}

// What a run on Virtualization.framework plays and records. Its sound device has no change while it runs, so osmatesd
// decides this at the launch and it holds until the run ends (ADR-0144).
public struct FrameworkSound: Codable, Hashable, Sendable {
    public var plays: Bool
    public var records: Bool
    // The input stream has a source: the run records, and the Mac had a default input when the worker built it. Nil
    // until a worker builds the run; saved memory keeps it, as a restore takes no other set (ADR-0144 point 8).
    public var source: Bool?

    public init(plays: Bool, records: Bool, source: Bool? = nil) {
        self.plays = plays
        self.records = records
        self.source = source
    }

    // A lease, active or paused, keeps the Mac's input out of the whole run.
    public init(_ settings: SoundSettings, leased: Bool) {
        self.init(plays: !settings.muted, records: settings.microphone && !leased)
    }

    // A creation's install and set-up boots.
    public static let silent = FrameworkSound(plays: false, records: false)

    // What a worker builds: a source only for a run that records on a Mac with a default input, and never where the
    // saved run had none, so a restore does not read the Mac's input for a set it cannot take.
    public func built(macHasInput: () -> Bool) -> FrameworkSound {
        FrameworkSound(plays: plays, records: records, source: records && source != false && macHasInput())
    }

    // What the settings alone give a start without a lease.
    public func follows(_ settings: SoundSettings) -> Bool {
        plays == !settings.muted && records == settings.microphone
    }

    // `access` is macOS's answer for the worker, which macOS asks when the framework opens the Mac's input. A run that
    // records without a source is unavailable; one not built yet counts as connected.
    public func microphone(setting: Bool, agentDrives: Bool, access: MicrophoneAccess?) -> MicrophoneState {
        switch (setting, records) {
        case (false, false): .off
        case (false, true): .untilStop
        case (true, true): access == .denied ? .denied : source == false ? .unavailable : .connected
        case (true, false): agentDrives ? .heldForAgent : .nextStart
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

// What `vm info` shows of a machine's sound: the worker's while it runs, the settings alone while it is stopped, with a
// suspension's saved streams on Virtualization.framework (ADR-0144).
public struct SoundStatus: Codable, Hashable, Sendable {
    public var settings: SoundSettings
    // A run on Virtualization.framework, which keeps it whatever the settings say since (ADR-0144).
    public var thisRun: FrameworkSound?
    public var output: SoundOutput?
    public var input: SoundInput?
    public var microphone: MicrophoneState
    // Nil where no worker asked macOS.
    public var access: MicrophoneAccess?
    // Isochronous transfers the controller skipped because their time passed.
    public var missedServices: Int

    public init(
        settings: SoundSettings, thisRun: FrameworkSound? = nil, output: SoundOutput? = nil, input: SoundInput? = nil,
        microphone: MicrophoneState? = nil, access: MicrophoneAccess? = nil, missedServices: Int = 0
    ) {
        self.settings = settings
        self.thisRun = thisRun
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
    public var thisRun: FrameworkSound?
    public var microphone: MicrophoneState
    public var access: MicrophoneAccess?
    public var output: String?
    public var input: String?

    public init(
        settings: SoundSettings, thisRun: FrameworkSound? = nil, microphone: MicrophoneState,
        access: MicrophoneAccess? = nil, output: String? = nil, input: String? = nil
    ) {
        self.settings = settings
        self.thisRun = thisRun
        self.microphone = microphone
        self.access = access
        self.output = output
        self.input = input
    }
}

public enum SoundError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOnThisMachine
    // A change for a spec file's machine on Virtualization.framework, which has no config.json for its next start.
    case takenFromSpecFile

    public var description: String {
        switch self {
        case .notOnThisMachine:
            "This Linux machine has no sound device: only machines on OSMates' own engine, and Debian 13 Desktop and "
                + "Omarchy machines and their clones, have one."
        case .takenFromSpecFile:
            "A machine from a spec file takes its mute and microphone from the spec file when it starts."
        }
    }
}

// When macOS is asked for an engine machine's microphone, when the Mac's input runs and what the machine shows
// (ADR-0099 point 10).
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
