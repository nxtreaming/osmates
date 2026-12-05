import Foundation
import OSMatesDomain
import OSMatesProcess

enum SeedImage {
    static let volumeName = CloudInitSeed.volumeName

    static func write(_ seed: CloudInitSeed, guestAgent: URL?, to iso: URL) async throws {
        try await write(.cloudInit(seed), guestAgent: guestAgent, to: iso)
    }

    static func write(_ seed: MachineSeed, guestAgent: URL?, to iso: URL) async throws {
        do {
            try await DiscImage.write(to: iso, volumeName: volumeName) { folder in
                for (name, text) in seed.files {
                    try Data(text.utf8).write(to: folder.appending(path: name))
                }
                if let guestAgent, seed.carriesGuestAgent {
                    try FileManager.default.copyItem(
                        at: guestAgent, to: folder.appending(path: CloudInitSeed.agentFileName))
                }
            }
        } catch let error as DiscImageError {
            throw StorageError.seedFailed(error.reason)
        }
    }
}

struct DiscImageError: Error {
    var reason: String
    // What a tool that ran and failed printed; nil when it did not run.
    var said: String?

    // What diskutil(8) and hdiutil(1) say of a file they mount no volume from or do not recognize; nothing else says the
    // file is wrong (ADR-0104). A mount point they cannot use, a busy device or a denied permission is not the file's.
    static let refusals = ["failed to mount", "no mountable file system", "not recognized"]

    var refusesImage: Bool {
        guard let said = said?.lowercased() else { return false }
        return Self.refusals.contains { said.contains($0) }
    }
}

// An ISO 9660 image with Joliet names, which `hdiutil` writes from a folder. A disc that boots has `bootImage`, a file
// of the folder, as its El Torito image for UEFI, without emulation, as Microsoft's oscdimg masters Windows media.
enum DiscImage {
    static func write(
        to iso: URL, volumeName: String, bootImage: String? = nil, files populate: (URL) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-disc-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await populate(folder)
        } catch let error as DiscImageError {
            throw error
        } catch let problem as WindowsMediaProblem {
            throw problem
        } catch {
            throw DiscImageError(reason: error.localizedDescription)
        }

        var arguments = ["makehybrid", "-quiet", "-ov", "-iso", "-joliet", "-default-volume-name", volumeName]
        if let bootImage {
            let image = folder.appending(path: bootImage)
            let size = (try? FileManager.default.attributesOfItem(atPath: image.path)[.size] as? Int) ?? 0
            // The boot catalog counts 512-byte sectors in 16 bits.
            guard size > 0, size <= 0xFFFF * 512 else {
                throw DiscImageError(reason: "\(bootImage) is not an El Torito image")
            }
            // hdiutil names a disc that boots after its folder unless each file system is given the name.
            arguments += [
                "-iso-volume-name", volumeName, "-joliet-volume-name", volumeName, "-eltorito-boot", image.path,
                "-no-emul-boot", "-eltorito-platform", "0xEF", "-boot-load-size", String((size + 511) / 512),
            ]
        }
        _ = try await Tool.run("/usr/bin/hdiutil", arguments + ["-o", iso.path, folder.path])
    }
}

// Files of a disc image, read from the volume macOS mounts read-only and keeps out of the Finder. An image macOS
// mounts no volume from, or that lacks an item, is the wrong file (ADR-0104).
enum MountedImage {
    static let diskutil = "/usr/sbin/diskutil"

    // Copies `items`, files or folders, from the image into `folder` under the same paths.
    static func copy(_ items: [String], from image: URL, to folder: URL, diskutil: String = diskutil) async throws {
        // A fresh folder of this user's, so a failed mount is the image's.
        let mountPoint = try PrivateMountPoint()
        defer { try? mountPoint.remove() }
        let output: Data
        do {
            output = try await Tool.run(
                diskutil,
                [
                    "image", "attach", "--plist", "--readOnly", "--nobrowse", "--mountPoint", mountPoint.url.path,
                    image.path,
                ])
        } catch let error as DiscImageError where error.refusesImage {
            throw WindowsMediaProblem.notUDF
        }
        let entities =
            (try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any])?[
                "system-entities"] as? [[String: Any]] ?? []
        let disk =
            entities.compactMap { $0["dev-entry"] as? String }.min { $0.count < $1.count } ?? mountPoint.url.path
        let copied = Result {
            guard let volume = entities.lazy.compactMap({ $0["mount-point"] as? String }).first else {
                throw WindowsMediaProblem.notUDF
            }
            for item in items {
                try copyTree(
                    URL(filePath: volume, directoryHint: .isDirectory).appending(path: item),
                    to: folder.appending(path: item), named: item)
            }
        }
        _ = try? await Tool.run(diskutil, ["eject", disk])
        try copied.get()
    }

    // Folders are made anew, since the image's are read-only and the copy is deleted; only folders and regular
    // files are copied.
    private static func copyTree(_ source: URL, to destination: URL, named name: String) throws {
        let type = (try? FileManager.default.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType)
        switch type {
        case .typeDirectory?:
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            for entry in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                try copyTree(
                    source.appending(path: entry), to: destination.appending(path: entry), named: "\(name)/\(entry)")
            }
        case .typeRegular?:
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: destination)
        default:
            throw WindowsMediaProblem.missingSetupFile(name)
        }
    }
}

enum Tool {
    // hdiutil, diskutil and ssh-keygen end in seconds; past this a run is ended.
    static let limit = Duration.seconds(10 * 60)

    // Runs a tool of the system to its end and returns what it printed; one that fails throws what it said. It runs in
    // a task of its own, so a cancel of the caller leaves it to finish: an attached image is ejected only once diskutil
    // said where.
    static func run(_ path: String, _ arguments: [String]) async throws -> Data {
        let tool = URL(filePath: path)
        let ran: ChildProcess.Ran
        do {
            ran = try await Task { try await ChildProcess.run(tool, arguments, within: Self.limit) }.value
        } catch {
            throw DiscImageError(reason: error.localizedDescription)
        }
        guard !ran.timedOut else {
            throw DiscImageError(reason: "\(tool.lastPathComponent) did not finish within 10 minutes")
        }
        guard ran.status == 0 else {
            let errors = String(decoding: ran.errors, as: UTF8.self)
            // A tool that says nothing on standard error may say why on standard output.
            let message = errors.isEmpty ? String(decoding: ran.output, as: UTF8.self) : errors
            throw DiscImageError(
                reason: "\(tool.lastPathComponent) exited with \(ran.status): \(message)", said: message)
        }
        return ran.output
    }
}
