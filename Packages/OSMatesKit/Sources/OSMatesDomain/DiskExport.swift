import Foundation

// A machine's disk written into a file a client opened, as RAW or qcow2 version 3 (ADR-0147 point 8).
public enum DiskExportFormat: String, Codable, Hashable, Sendable, CaseIterable {
    case raw, qcow2

    public var spoken: String {
        switch self {
        case .raw: "RAW"
        case .qcow2: "qcow2"
        }
    }
}

// Disk 1 is the root disk, 2 and on the disks an import brought.
public struct DiskExportRequest: Codable, Hashable, Sendable {
    public var machine: String
    public var disk: Int
    public var format: DiskExportFormat

    public init(machine: String, disk: Int = 1, format: DiskExportFormat = .raw) {
        self.machine = machine
        self.disk = disk
        self.format = format
    }

    public static let disks = 1...(1 + DataDisk.most)
}

public struct DiskExportResult: Codable, Hashable, Sendable {
    public var machine: String
    public var disk: Int
    public var format: DiskExportFormat
    public var virtualSize: UInt64
    // The bytes the file takes, as `du` counts them.
    public var written: UInt64

    public init(machine: String, disk: Int, format: DiskExportFormat, virtualSize: UInt64, written: UInt64) {
        self.machine = machine
        self.disk = disk
        self.format = format
        self.virtualSize = virtualSize
        self.written = written
    }

    // Such as "Exporting the disk, 7.1 of 13.2 GB", of the disk's allocated bytes read.
    public static func progress(_ read: UInt64, of total: UInt64) -> HostText {
        HostText(
            host: "Exporting the disk, \(CreationStep.gigabytes(read)) of \(CreationStep.gigabytes(total)) GB")
    }

    public var line: String {
        "Exported disk \(disk) of \(machine) as \(format.spoken): a \(DiskGrowth.spoken(virtualSize)) disk in "
            + "\(DiskGrowth.spoken(written))."
    }
}

// Why a disk is not exported (ADR-0104, ADR-0147 point 9). A suspended machine is ServiceError.machineSuspended.
public enum DiskExportProblem: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    case running(machine: String)
    // The file the client opened lies in OSMates' library.
    case intoLibrary
    case tooLargeForVolume(size: UInt64, volume: String)
    // The machine has no such disk.
    case noDisk(machine: String, disk: Int, disks: Int)

    public var explanation: Explanation {
        switch self {
        case .running(let machine):
            Explanation(
                problem: "\(machine) runs, and a disk is exported only while its machine is shut down.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: machine)], kind: .wrongInput)
        case .intoLibrary:
            Explanation(
                problem: "The file is in OSMates' library.", suggestion: "Choose a file outside it.", kind: .wrongInput)
        case .tooLargeForVolume(let size, let volume):
            Explanation(
                problem: "\(volume) does not take a file of \(DiskGrowth.spoken(size)).",
                suggestion: "Choose a volume formatted as APFS or exFAT.", kind: .wrongInput)
        case .noDisk(let machine, let disk, let disks):
            Explanation(
                problem: "\(machine) has no disk \(disk).",
                suggestion: disks == 1 ? "Its one disk is disk 1." : "Its disks are 1 to \(disks).",
                kind: .wrongInput)
        }
    }

    public var description: String {
        explanation.description
    }
}

extension DiskExportProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case running, intoLibrary, tooLargeForVolume, noDisk
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .running: .running
        case .intoLibrary: .intoLibrary
        case .tooLargeForVolume: .tooLargeForVolume
        case .noDisk: .noDisk
        }
    }
}
