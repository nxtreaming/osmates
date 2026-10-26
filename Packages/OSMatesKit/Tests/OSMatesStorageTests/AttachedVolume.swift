import Foundation
import Synchronization
import Testing

// An APFS disk image attached for a test: another volume than the library's, and one whose space nothing else
// changes, as the Mac's data volume's swings by gigabytes while other work runs.
struct AttachedVolume {
    static let name = "OSMatesTest"

    let image: URL
    let mountPoint: URL

    // hdiutil once failed beside other disk image tools in the unit plan, so these run one at a time, with one retry.
    private static let tools = Mutex(())

    // ExFAT for a volume that clones nothing.
    init(in folder: URL, size: String = "32m", fileSystem: String = "APFS") throws {
        image = folder.appending(path: "volume-\(UUID().uuidString).dmg")
        mountPoint = folder.appending(path: "volume-\(UUID().uuidString)", directoryHint: .isDirectory)
        try Self.diskutil([
            "image", "create", "blank", "--size", size, "--fs", fileSystem, "--volumeName", Self.name, image.path,
        ])
        try Self.diskutil(["image", "attach", "--nobrowse", "--mountPoint", mountPoint.path, image.path])
    }

    func detach() {
        do {
            try Self.diskutil(["eject", mountPoint.path])
        } catch {
            Issue.record(error)
        }
    }

    private static func diskutil(_ arguments: [String]) throws {
        try tools.withLock { _ in
            do {
                try run(arguments)
            } catch {
                try run(arguments)
            }
        }
    }

    private static func run(_ arguments: [String]) throws {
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
    }

    struct ToolFailure: Error, CustomStringConvertible {
        let command: String
        let status: Int32
        let output: String

        var description: String { "\(command) exited with \(status): \(output)" }
    }
}
