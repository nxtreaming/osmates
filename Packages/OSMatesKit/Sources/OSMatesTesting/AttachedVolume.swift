import Foundation
import OSMatesApplication
import OSMatesStorage

// An APFS disk image attached for a test: another volume than the library's, and one whose space nothing else
// changes, as the Mac's data volume's swings by gigabytes while other work runs.
public struct AttachedVolume: Sendable {
    public static let name = "OSMatesTest"

    public let image: URL
    private let point: PrivateMountPoint
    // The image's whole disk, which an eject takes with its volume: an eject that unmounted the volume and did not
    // detach the image leaves the disk to the retry, with nothing mounted on the mount point.
    public let disk: String

    public var mountPoint: URL { point.url }

    // hdiutil once failed beside other disk image tools in the unit plan, so these run one at a time, with one retry.
    private static let tools = TurnQueue()

    // ExFAT for a volume that clones nothing and allocates a file's whole size when it is set.
    public nonisolated(nonsending) static func attach<Value>(
        in folder: URL, size: String = "32m", fileSystem: String = "APFS",
        _ body: (AttachedVolume) async throws -> Value
    ) async throws -> Value {
        let volume = try await AttachedVolume(in: folder, size: size, fileSystem: fileSystem)
        let value: Value
        do {
            value = try await body(volume)
        } catch {
            try? await volume.detach()
            throw error
        }
        try await volume.detach()
        return value
    }

    private init(in folder: URL, size: String, fileSystem: String) async throws {
        image = folder.appending(path: "volume-\(UUID().uuidString).dmg")
        try await Self.diskutil([
            "image", "create", "blank", "--size", size, "--fs", fileSystem, "--volumeName", Self.name, image.path,
        ])
        let point = try PrivateMountPoint(in: folder)
        let attached: String
        do {
            attached = try await Self.diskutil([
                "image", "attach", "--nobrowse", "--mountPoint", point.url.path, image.path,
            ])
        } catch {
            try? point.remove()
            throw error
        }
        guard let disk = attached.split(whereSeparator: \.isWhitespace).first(where: { $0.hasPrefix("/dev/disk") })
        else {
            throw ToolFailure(command: "diskutil image attach \(image.path)", status: 0, output: attached)
        }
        self.point = point
        self.disk = String(disk)
    }

    private func detach() async throws {
        try await Self.diskutil(["eject", disk])
        try point.remove()
    }

    @discardableResult
    private static func diskutil(_ arguments: [String]) async throws -> String {
        try await tools.run {
            do {
                return try await run(arguments)
            } catch {
                return try await run(arguments)
            }
        }
    }

    private static func run(_ arguments: [String]) async throws -> String {
        let ran = try await HostTool.run("/usr/sbin/diskutil", arguments, errorsInOutput: true)
        let said = String(decoding: ran.output, as: UTF8.self)
        guard ran.status == 0 else {
            throw ToolFailure(
                command: (["diskutil"] + arguments).joined(separator: " "), status: ran.status, output: said)
        }
        return said
    }

    public struct ToolFailure: Error, CustomStringConvertible {
        let command: String
        let status: Int32
        let output: String

        public var description: String { "\(command) exited with \(status): \(output)" }
    }
}
