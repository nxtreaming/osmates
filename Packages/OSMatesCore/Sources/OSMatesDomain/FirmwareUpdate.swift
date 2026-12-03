import Foundation

// The EDK2 build in a machine's firmware.fd, which its TPM measured; config.json and each snapshot keep it
// (ADR-0172).
public struct FirmwareRecord: Codable, Hashable, Sendable {
    public var version: String
    // Of firmware.fd, in lowercase hex.
    public var sha256: String

    public init(version: String, sha256: String) {
        self.version = version
        self.sha256 = sha256.lowercased()
    }

    // "EDK2 2025.02-8+deb13u1"
    public var spoken: String { "EDK2 \(version)" }
}

// Why BitLocker needed no suspension, as the guest agent read the system volume (ADR-0172).
public enum BitLockerNotNeeded: String, Codable, Hashable, Sendable, CaseIterable {
    // No BitLocker in Windows, or no system volume it knows.
    case notPresent
    case notEncrypted
    // No protector the TPM unseals, so a firmware change asks for nothing the TPM holds.
    case noTPMProtector = "noTpmProtector"

    public var spoken: String {
        switch self {
        case .notPresent: "Windows has no BitLocker volume"
        case .notEncrypted: "BitLocker does not encrypt the system drive"
        case .noTPMProtector: "BitLocker does not unlock the system drive with the TPM"
        }
    }
}

// What a firmware update did about BitLocker in Windows (ADR-0172).
public enum BitLockerStep: Codable, Hashable, Sendable {
    // Windows suspended BitLocker for one start before the swap, and resumed it on the new firmware.
    case suspendedAndResumed
    // Protection was suspended already, for that many restarts (0 until someone resumes it); the update left it so.
    case alreadySuspended(reboots: Int)
    case notNeeded(BitLockerNotNeeded)
    // Updated without asking Windows.
    case notAsked
    // Suspended for one start, and Windows did not resume it on the new firmware.
    case notResumed

    public var spoken: String {
        switch self {
        case .suspendedAndResumed: "BitLocker was suspended for one start and resumed on the new firmware"
        case .alreadySuspended(0): "BitLocker was suspended already, until it is resumed, and stays so"
        case .alreadySuspended(let reboots):
            "BitLocker was suspended already, for \(reboots) restart\(reboots == 1 ? "" : "s"), and stays so"
        case .notNeeded(let reason): "nothing was asked of BitLocker: \(reason.spoken)"
        case .notAsked: "Windows was not asked to suspend BitLocker"
        case .notResumed: "BitLocker was suspended for one start and is not resumed yet"
        }
    }
}

// What `vm update-firmware` did (ADR-0172).
public struct FirmwareUpdateResult: Codable, Hashable, Sendable {
    public var machine: String
    // Nil when firmware.fd is not the build config.json records, as a hand copy or a machine made before the record.
    public var from: FirmwareRecord?
    public var to: FirmwareRecord
    // False when the machine had that build already, and nothing changed.
    public var updated: Bool
    // "Before firmware <version>", taken before anything else.
    public var snapshot: SnapshotReference?
    public var bitLocker: BitLockerStep?

    public init(
        machine: String, from: FirmwareRecord?, to: FirmwareRecord, updated: Bool, snapshot: SnapshotReference? = nil,
        bitLocker: BitLockerStep? = nil
    ) {
        self.machine = machine
        self.from = from
        self.to = to
        self.updated = updated
        self.snapshot = snapshot
        self.bitLocker = bitLocker
    }

    public var text: HostText {
        guard updated else { return "\(host: machine) has \(host: to.spoken) already; nothing changed." }
        var text: HostText =
            "\(host: machine) went from \(host: from?.spoken ?? "an unrecorded build") to \(host: to.spoken)"
        if let bitLocker {
            text += ", and \(host: bitLocker.spoken)"
        }
        text += "."
        if let snapshot {
            text += " To go back, revert to \"\(host: snapshot.name)\" (\(host: snapshot.id.uuidString))."
        }
        return text
    }
}

// Why a firmware update stopped, before anything changed or after a step in Windows (ADR-0172).
public enum FirmwareUpdateProblem: Codable, Hashable, Sendable {
    case notWindowsOnTheEngine
    case temporary
    case running
    case updating(job: JobID)
    // The new build's code is not the 64 MiB bank the engine maps.
    case codeSize(bytes: UInt64)
    // The new build's variable store is laid out otherwise than the machine's; nothing is migrated.
    case storeLayout(String)
    case notSaved(String)
    // The guest agent did not answer within its wait, so Windows was not asked.
    case agentSilent(minutes: Int)
    // Windows showed a stop code before its agent answered, so it was not asked.
    case stopCode(WindowsStopCode)
    // Windows waited at BitLocker's screen before it started, for a PIN, a key or the recovery key.
    case preBootScreen
    // The guest's words.
    case notSuspended(String)
    // The new firmware did not bring Windows up; the snapshot holds the old one.
    case didNotBoot(snapshot: SnapshotReference, bitLockerScreen: Bool)
    // The update is done, and Windows did not resume BitLocker: its key stays unprotected on the disk.
    case notResumed(String)
    // A step of OSMates' own failed once the suspension's stop began: the swap, the record, a start or a stop.
    // `updated` when firmware.fd is the new build, `suspended` when the job's suspension was not resumed.
    case notFinished(snapshot: SnapshotReference, updated: Bool, suspended: Bool, reason: String)

    // The guest's words stay guest pieces (ADR-0102).
    public func text(machine: String) -> HostText {
        switch self {
        case .notWindowsOnTheEngine:
            "\(host: machine) is not a Windows machine. Only a Windows machine has firmware OSMates updates."
        case .temporary: "\(host: machine) is temporary: it is deleted when it stops, so its firmware stays."
        case .running: "Shut down \(host: machine) first: its firmware changes only while it is stopped."
        case .updating(let job):
            "OSMates is updating the firmware of \(host: machine) already (job \(host: job.description))."
        case .codeSize(let bytes):
            "The new firmware is \(bytes) bytes, and a machine maps exactly \(FirmwareUpdate.codeSize) bytes of code."
        case .storeLayout(let difference):
            "The new firmware lays out its variables otherwise than \(host: machine)'s store: \(host: difference)."
        case .notSaved(let reason):
            "OSMates could not save \(host: machine) first, so its firmware stays: \(host: reason)"
        case .agentSilent(let minutes):
            "OSMates could not ask Windows on \(host: machine) to suspend BitLocker: its guest agent did not answer "
                + "within \(minutes) minutes. The firmware was not changed."
        case .stopCode(let code):
            "Windows on \(host: machine) stopped before its guest agent answered (\(code)), so OSMates could not ask "
                + "it to suspend BitLocker. The firmware was not changed."
        case .preBootScreen:
            "Windows on \(host: machine) waits at BitLocker's screen before it starts, for a PIN, a key or the "
                + "recovery key. The firmware was not changed."
        case .notSuspended(let reason):
            "Windows on \(host: machine) did not suspend BitLocker, so the firmware was not changed: \(guest: reason)"
        case .didNotBoot(let snapshot, true):
            "Windows on \(host: machine) asks for its BitLocker recovery key on the new firmware. Snapshot "
                + "\"\(host: snapshot.name)\" has the old firmware."
        case .didNotBoot(let snapshot, false):
            "Windows on \(host: machine) did not start on the new firmware. Snapshot \"\(host: snapshot.name)\" has the "
                + "old firmware."
        case .notResumed(let reason):
            "The firmware of \(host: machine) is updated, and Windows did not resume BitLocker, so the drive's key "
                + "stays unprotected on its disk: \(guest: reason)"
        case .notFinished(let snapshot, let updated, let suspended, let reason):
            Self.notFinished(machine, snapshot: snapshot, updated: updated, suspended: suspended, reason: reason)
        }
    }

    private static func notFinished(
        _ machine: String, snapshot: SnapshotReference, updated: Bool, suspended: Bool, reason: String
    ) -> HostText {
        var text: HostText =
            updated
            ? "The firmware of \(host: machine) is updated, and OSMates could not finish: \(host: reason)"
            : "The firmware of \(host: machine) was not changed: \(host: reason)"
        if suspended {
            text +=
                " BitLocker was not resumed, so the drive's key may stay unprotected on its disk until Windows "
                + "starts once more."
        }
        if updated {
            text += " Snapshot \"\(host: snapshot.name)\" has the old firmware."
        }
        return text
    }
}

// How the worker's wait for Windows after a start ended (ADR-0172).
public enum WindowsBootWait: Codable, Hashable, Sendable {
    case agentAnswered
    case bitLockerScreen
    case stopCode(WindowsStopCode)
    // The agent did not answer in time; `updateWorkShown` when Windows showed update work meanwhile.
    case noAgent(updateWorkShown: Bool)
}

public enum FirmwareUpdate {
    // The code bank at 0, as the engine maps it (ADR-0018).
    public static let codeSize: UInt64 = 64 << 20
    // A Windows start, an agent update included; Windows' own update work extends it to the longest.
    public static let bootWait = Duration.seconds(10 * 60)
    public static let longestBootWait = Duration.seconds(30 * 60)
    public static let suspendedRestarts = 1

    // Refusals the machine's record decides, before its state is read.
    public static func refusal(of machine: MachineConfiguration) -> FirmwareUpdateProblem? {
        if machine.operatingSystem != .windows { return .notWindowsOnTheEngine }
        if machine.isEphemeral { return .temporary }
        return nil
    }

    // The record as `from`: nil unless firmware.fd is the build config.json names.
    public static func from(_ record: FirmwareRecord?, digest: String) -> FirmwareRecord? {
        guard let record, record.sha256 == digest.lowercased() else { return nil }
        return record
    }
}
