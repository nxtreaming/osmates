import Foundation
import Synchronization

// An APFS disk image attached for a test: another volume than the library's, and one whose space nothing else
// changes, as the Mac's data volume's swings by gigabytes while other work runs.
public struct AttachedVolume: Sendable {
    public static let name = "OSMatesTest"

    public let image: URL
    public let mountPoint: URL
    // The image's whole disk, which an eject takes with its volume: an eject that unmounted the volume and did not
    // detach the image leaves the disk to the retry, where the mount point is gone.
    public let disk: String

    // hdiutil once failed beside other disk image tools in the unit plan, so these run one at a time, with one retry.
    private static let tools = Mutex(())

    // ExFAT for a volume that clones nothing and allocates a file's whole size when it is set.
    public init(in folder: URL, size: String = "32m", fileSystem: String = "APFS") throws {
        image = folder.appending(path: "volume-\(UUID().uuidString).dmg")
        mountPoint = folder.appending(path: "volume-\(UUID().uuidString)", directoryHint: .isDirectory)
        try Self.diskutil([
            "image", "create", "blank", "--size", size, "--fs", fileSystem, "--volumeName", Self.name, image.path,
        ])
        let attached = try Self.diskutil(["image", "attach", "--nobrowse", "--mountPoint", mountPoint.path, image.path])
        guard let disk = attached.split(whereSeparator: \.isWhitespace).first(where: { $0.hasPrefix("/dev/disk") })
        else {
            throw ToolFailure(command: "diskutil image attach \(image.path)", status: 0, output: attached)
        }
        self.disk = String(disk)
    }

    public func detach() throws {
        try Self.diskutil(["eject", disk])
    }

    @discardableResult
    private static func diskutil(_ arguments: [String]) throws -> String {
        try tools.withLock { _ in
            do {
                return try run(arguments)
            } catch {
                return try run(arguments)
            }
        }
    }

    private static func run(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/sbin/diskutil")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let said = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ToolFailure(
                command: (["diskutil"] + arguments).joined(separator: " "), status: process.terminationStatus,
                output: String(decoding: said, as: UTF8.self))
        }
        return String(decoding: said, as: UTF8.self)
    }

    public struct ToolFailure: Error, CustomStringConvertible {
        let command: String
        let status: Int32
        let output: String

        public var description: String { "\(command) exited with \(status): \(output)" }
    }
}
