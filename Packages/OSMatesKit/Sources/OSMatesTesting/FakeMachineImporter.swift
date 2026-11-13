import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The import child as a test sets it: a survey or a refusal, a volume that fills, and what it was asked (ADR-0117,
// ADR-0147).
public final class FakeMachineImporter: MachineImporter, Sendable {
    public struct Conversion: Hashable, Sendable {
        public var folder: URL
        public var limit: UInt64
        public var files: [String]
        public var options: ImportConversion
    }

    private struct State {
        var survey: ImportSurvey = .sample()
        var refusal: ImportProblem?
        var fillsVolume: String?
        var exceedsRoom = false
        // A convert that finds another disk than the survey did, as when a file changed in between.
        var convertedFile: String?
        // A convert that reads another machine, as a resume handed other files.
        var convertedSurvey: ImportSurvey?
        var surveys: [[String]] = []
        var conversions: [Conversion] = []
        // A convert that stops halfway until released, as the child while it writes; a cancel ends it there.
        var holdsConversion = false
        var cancelledConversions = 0
    }

    private let state = Mutex(State())

    public init(_ survey: ImportSurvey = .sample()) {
        state.withLock { $0.survey = survey }
    }

    public func setSurvey(_ survey: ImportSurvey) {
        state.withLock { $0.survey = survey }
    }

    public func refuse(_ problem: ImportProblem?) {
        state.withLock { $0.refusal = problem }
    }

    public func fillVolume(_ volume: String?) {
        state.withLock { $0.fillsVolume = volume }
    }

    public func exceedRoom(_ exceeds: Bool) {
        state.withLock { $0.exceedsRoom = exceeds }
    }

    public func convertAnother(_ file: String?) {
        state.withLock { $0.convertedFile = file }
    }

    public func convertAs(_ survey: ImportSurvey?) {
        state.withLock { $0.convertedSurvey = survey }
    }

    public func holdConversion(_ holds: Bool) {
        state.withLock { $0.holdsConversion = holds }
    }

    public var surveys: [[String]] { state.withLock(\.surveys) }
    public var conversions: [Conversion] { state.withLock(\.conversions) }
    public var cancelledConversions: Int { state.withLock(\.cancelledConversions) }

    public func survey(_ source: HandedSource) async throws -> ImportSurvey {
        let (survey, refusal) = state.withLock { state in
            state.surveys.append(source.files.map(\.name))
            return (state.survey, state.refusal)
        }
        if let refusal { throw refusal }
        return survey
    }

    public func convert(
        _ source: HandedSource, into folder: URL, limit: UInt64, options: ImportConversion,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws -> ImportSurvey {
        let (survey, refusal, fills, exceeds, other) = state.withLock { state in
            state.conversions.append(
                Conversion(folder: folder, limit: limit, files: source.files.map(\.name), options: options))
            return (
                state.convertedSurvey ?? state.survey, state.refusal, state.fillsVolume, state.exceedsRoom,
                state.convertedFile
            )
        }
        if let refusal { throw refusal }
        progress(survey.disk.estimate / 2)
        if let fills { throw VolumeFilled(volume: fills) }
        if exceeds { throw ImportRoomExceeded(needed: survey.disk.estimate, available: limit) }
        do {
            while state.withLock(\.holdsConversion) {
                try await Task.sleep(for: .milliseconds(10))
            }
            try Task.checkCancellation()
        } catch {
            state.withLock { $0.cancelledConversions += 1 }
            throw error
        }
        progress(survey.disk.estimate)
        var converted = survey
        if let other {
            converted.disk.file = other
        }
        // An ASIF disk's size and boot come from its conversion, which lowers a file's size past its disk's to the
        // disk's, as the child does (ADR-0147 point 1).
        func convertedASIF(_ disk: inout ImportedDisk) {
            guard disk.virtualSize == nil else { return }
            disk.virtualSize = ImportSurvey.convertedASIFSize
            disk.estimate = min(disk.estimate, ImportSurvey.convertedASIFSize)
        }
        if converted.disk.virtualSize == nil {
            convertedASIF(&converted.disk)
            converted.boot = converted.boot ?? ImportSurvey.sampleBoot(for: converted.system)
        }
        for index in converted.otherDisks.indices where options.otherDisks {
            convertedASIF(&converted.otherDisks[index])
        }
        return converted
    }
}

extension ImportSurvey {
    // A VMX folder's Windows 11 for Arm: a 64 GiB disk in 2 GB pieces, 13 GiB used, BitLocker on its third partition.
    public static func sample(
        systemUUID: UUID? = UUID(uuidString: "B6D43842-9000-753E-9406-B310EAFA2B1E"), sparseOnly: Bool = true,
        estimate: UInt64 = 13 << 30, cpuCount: Int? = 4, memorySize: UInt64? = 6 << 30
    ) -> ImportSurvey {
        ImportSurvey(
            layout: .vmx, sourceName: "Windows 11", suggestedName: "windows-11",
            disk: ImportedDisk(
                format: .vmdkSplitSparse, file: "Windows 11-000001.vmdk", snapshotsBelow: 1, virtualSize: 64 << 30,
                estimate: estimate, sparseOnly: sparseOnly, controller: .nvme),
            systemUUID: systemUUID, uuidOrigin: systemUUID == nil ? nil : .vmx, cpuCount: cpuCount,
            memorySize: memorySize, settingsEncrypted: false, boot: sampleBoot(for: .windows),
            savedStates: 0,
            leftBehind: [.tpm(known: true), .firmwareVariables, .snapshots(1), .guestTools, .appSettings])
    }

    // What a fake conversion gives an ASIF disk.
    public static let convertedASIFSize: UInt64 = 32 << 30

    public static func sampleBoot(for system: GuestOperatingSystem) -> ImportedBoot {
        let guid = UUID(uuidString: "7A8C2D11-4E52-4B9C-9D6A-6B1C0E2F3A41") ?? UUID()
        return switch system {
        case .windows:
            .windows(
                WindowsBoot(
                    machine: 0xAA64, partition: 1, firstLBA: 2048, sectors: 204_800, partitionGUID: guid,
                    hasRemovableLoader: true, bitLockerPartitions: [3]))
        case .linux, .freeBSD:
            .linux(
                LinuxBoot(
                    partition: 1, firstLBA: 2048, sectors: 262_144, partitionGUID: guid,
                    description: "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1 (EFI system)"))
        case .macOS:
            .macOS(
                MacBoot(container: 2, firstLBA: 1_026_048, blocks: 122_683_392, partitionGUID: guid, hasRecovery: true))
        }
    }

    // A VMX folder's Debian for Arm on NVMe with its MAC address and one other disk, or a config.plist bundle of an
    // Apple backend with an ASIF disk, whose size the conversion gives.
    public static func linuxSample(
        macAddress: MACAddress? = MACAddress("00:0c:29:3e:4f:51"), controller: ImportController = .nvme,
        asif: Bool = false, otherDisks: Int = 1
    ) -> ImportSurvey {
        ImportSurvey(
            layout: asif ? .machinePlist : .vmx, system: .linux, sourceName: "Debian", suggestedName: "debian",
            disk: ImportedDisk(
                format: asif ? .asif : .vmdkSplitSparse, file: asif ? "Data/disk.asif" : "Debian.vmdk",
                snapshotsBelow: 0, virtualSize: asif ? nil : 32 << 30, estimate: 6 << 30, sparseOnly: true,
                controller: controller),
            otherDisks: (0..<otherDisks).map { index in
                ImportedDisk(
                    format: .vmdkSparse, file: "Debian-\(index + 1).vmdk", snapshotsBelow: 0, virtualSize: 64 << 20,
                    estimate: 64 << 20, sparseOnly: true, controller: controller)
            },
            systemUUID: nil, uuidOrigin: nil, macAddress: macAddress, cpuCount: 2, memorySize: 2 << 30,
            settingsEncrypted: false, boot: asif ? nil : sampleBoot(for: .linux), savedStates: 0,
            leftBehind: [.firmwareVariables, .guestTools, .appSettings])
    }

    // Apple's VM.bundle layout of macOS, its platform files' digest in place of their bytes.
    public static func macOSSample(asif: Bool = false) -> ImportSurvey {
        ImportSurvey(
            layout: .vmBundle, system: .macOS, sourceName: "VM.bundle", suggestedName: "vm",
            disk: ImportedDisk(
                format: asif ? .asif : .raw, file: "Disk.img", snapshotsBelow: 0, virtualSize: asif ? nil : 64 << 30,
                estimate: 20 << 30, sparseOnly: asif, controller: nil),
            systemUUID: nil, uuidOrigin: nil, platformDigest: String(repeating: "ab", count: 32), cpuCount: 4,
            memorySize: 8 << 30, settingsEncrypted: false, boot: asif ? nil : sampleBoot(for: .macOS),
            savedStates: 0, leftBehind: [.guestTools, .appSettings])
    }
}
