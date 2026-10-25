import Foundation

// What a creation does now, as a step with the figures a client shows (ADR-0047).
public enum CreationStep: Codable, Hashable, Sendable, CustomStringConvertible {
    case preparing
    // Bytes of the image downloaded, an earlier attempt's part included, and the whole image's when known.
    case downloading(received: UInt64, total: UInt64?)
    case verifying
    case unpacking
    case copyingInstallationFile(copied: UInt64, total: UInt64)
    case installingMacOS(fraction: Double)
    // Windows Setup reports no progress.
    case installingWindows
    // A macOS creation's set-up boot (ADR-0080).
    case startingMacOS
    case installingGuestAgent
    case finishing
    // The creation was cancelled, deleted or failed, and its install worker ends first (ADR-0063).
    case stopping

    public var fraction: Double? {
        switch self {
        case .downloading(let received, let total?) where total > 0: min(1, Double(received) / Double(total))
        case .copyingInstallationFile(let copied, let total) where total > 0: min(1, Double(copied) / Double(total))
        case .installingMacOS(let fraction): Self.clamped(fraction)
        default: nil
        }
    }

    // A fraction that is not a number counts as none.
    private static func clamped(_ fraction: Double) -> Double? {
        fraction.isFinite ? min(max(fraction, 0), 1) : nil
    }

    public var description: String {
        switch self {
        case .preparing: "Preparing"
        case .downloading(let received, let total?): "Downloading \(received >> 20) of \(total >> 20) MiB"
        case .downloading(let received, nil): "Downloading, \(received >> 20) MiB so far"
        case .verifying: "Verifying the image"
        case .unpacking: "Unpacking the image"
        case .copyingInstallationFile(let copied, let total):
            "Copying the installation file, \(copied >> 20) of \(total >> 20) MiB"
        case .installingMacOS(let fraction): "Installing macOS, \(Int((Self.clamped(fraction) ?? 0) * 100))%"
        case .installingWindows: "Installing Windows"
        case .startingMacOS: "Starting macOS for the first time"
        case .installingGuestAgent: "Installing the guest agent"
        case .finishing: "Finishing"
        case .stopping: "Stopping the installation"
        }
    }

    public var isMacOSSetUp: Bool {
        switch self {
        case .startingMacOS, .installingGuestAgent, .finishing: true
        default: false
        }
    }
}

// Where a creation is, which says how it goes on after osmatesd restarts.
public enum CreationPhase: String, Codable, Hashable, Sendable {
    // Downloading, verifying or unpacking an image: it resumes by itself.
    case download
    // Copying a handed file into the staging bundle: cut by a restart, it needs the file again.
    case copy
    // A worker installs the system: it goes on if the worker rejoins, and starts over on Resume.
    case install
    // The first boot of a macOS machine makes its account and installs its agent; Resume runs it again (ADR-0080).
    case setUp

    // Goes on if the worker rejoins a restarted osmatesd (ADR-0063).
    public var hasWorker: Bool {
        self == .install || self == .setUp
    }
}

public enum CreationInterruption: Codable, Hashable, Sendable, CustomStringConvertible {
    // osmatesd restarted while it copied the handed file, whose descriptor ended with it.
    case installationFileNeeded(String)
    // The worker that installed the system is gone, as after a restart of the Mac.
    case installerStopped
    // The worker of a macOS machine's set-up boot is gone (ADR-0080).
    case setUpStopped
    case failed(String)

    public var description: String {
        switch self {
        case .installationFileNeeded(let name): "osmatesd restarted while it copied \(name); hand it over again."
        case .installerStopped: "The installation stopped with its worker, as when the Mac restarts."
        case .setUpStopped: "The set-up stopped with its worker, as when the Mac restarts; Resume starts it again."
        case .failed(let reason): reason
        }
    }
}

public struct InstallationFileRecord: Codable, Hashable, Sendable {
    public var name: String
    public var size: UInt64

    public init(name: String, size: UInt64) {
        self.name = name
        self.size = size
    }
}

// A creation as osmatesd records it in its staging bundle, as `creation.json`, before anything is downloaded or
// copied. The request keeps no password: the Keychain does.
public struct MachineCreation: Codable, Hashable, Sendable, Identifiable {
    // The machine's own identifier, which it keeps when it joins the library.
    public var id: VirtualMachineID
    public var request: MachineRequest
    public var startedAt: Date
    public var phase: CreationPhase
    public var installationFile: InstallationFileRecord?
    // The handed file is copied whole into the staging bundle.
    public var mediaStaged: Bool
    // The restore image a macOS creation installs, once it is known: a resumed download fetches the same, and the
    // library shows the version of an IPSW once it is copied.
    public var restoreImage: RestoreImage?
    // Why the creation's last run failed; it waits for Resume or Delete, also after osmatesd restarts.
    public var failure: String?

    public init(
        id: VirtualMachineID = VirtualMachineID(), request: MachineRequest, startedAt: Date = .now,
        phase: CreationPhase = .download, installationFile: InstallationFileRecord? = nil, mediaStaged: Bool = false,
        restoreImage: RestoreImage? = nil, failure: String? = nil
    ) {
        self.id = id
        var request = request
        request.password = nil
        self.request = request
        self.startedAt = Date(timeIntervalSince1970: startedAt.timeIntervalSince1970.rounded(.down))
        self.phase = phase
        self.installationFile = installationFile
        self.mediaStaged = mediaStaged
        self.restoreImage = restoreImage
        self.failure = failure
    }

    public var name: String { request.name }

    // A copy that did not finish died with the descriptor it read.
    public var needsInstallationFile: Bool {
        installationFile != nil && !mediaStaged
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var record = self
        record.request.password = nil
        return try encoder.encode(record)
    }

    public static func decode(_ data: Data) throws -> MachineCreation {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MachineCreation.self, from: data)
    }
}

public enum CreationState: Codable, Hashable, Sendable {
    case inProgress(step: CreationStep, job: JobID?)
    case interrupted(CreationInterruption)
}

// A creation as clients see it.
public struct CreationStatus: Codable, Hashable, Sendable, Identifiable {
    public var creation: MachineCreation
    public var state: CreationState
    // Why the installing machine is paused, such as a full host volume, while it is; it goes on by itself (ADR-0046).
    public var pauseReason: String?

    public init(creation: MachineCreation, state: CreationState, pauseReason: String? = nil) {
        self.creation = creation
        self.state = state
        self.pauseReason = pauseReason
    }

    public var id: VirtualMachineID { creation.id }
    public var name: String { creation.name }
}
