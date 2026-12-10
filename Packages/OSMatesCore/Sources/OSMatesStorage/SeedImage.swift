import Foundation
import OSMatesDomain
import OSMatesProcess
import os

enum SeedImage {
    static let volumeName = CloudInitSeed.volumeName

    static func write(
        _ seed: CloudInitSeed, guestAgent: URL?, to iso: URL, hdiutil: String = DiscImage.hdiutil
    ) async throws {
        try await write(.cloudInit(seed), guestAgent: guestAgent, to: iso, hdiutil: hdiutil)
    }

    static func write(
        _ seed: MachineSeed, guestAgent: URL?, to iso: URL, hdiutil: String = DiscImage.hdiutil
    ) async throws {
        do {
            try await DiscImage.write(to: iso, volumeName: volumeName, hdiutil: hdiutil) { folder in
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
        } catch let failure as ToolFailure {
            throw StorageError.seedFailed(failure.description)
        }
    }
}

struct DiscImageError: Error {
    var reason: String
}

// An ISO 9660 image with Joliet names, which `hdiutil` writes from a folder. A disc that boots has `bootImage`, a file
// of the folder, as its El Torito image for UEFI, without emulation, as Microsoft's oscdimg masters Windows media.
enum DiscImage {
    static let hdiutil = "/usr/bin/hdiutil"

    static func write(
        to iso: URL, volumeName: String, bootImage: String? = nil, hdiutil: String = hdiutil,
        files populate: (URL) async throws -> Void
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
        } catch let failure as ToolFailure {
            throw failure
        } catch {
            throw DiscImageError(reason: error.localizedDescription)
        }

        // Without -quiet, which keeps hdiutil from saying why it failed too.
        var arguments = ["makehybrid", "-ov", "-iso", "-joliet", "-default-volume-name", volumeName]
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
        _ = try await Tool.run(hdiutil, arguments + ["-o", iso.path, folder.path])
    }
}

// Files of a disc image, read from the volume macOS mounts read-only and keeps out of the Finder. An image macOS
// mounts no volume from, or that lacks an item, is the wrong file (ADR-0104).
enum MountedImage {
    static let diskutil = "/usr/sbin/diskutil"

    static let logger = Logger(subsystem: "com.osmates.OSMates", category: "storage")

    // What diskutil(8) and hdiutil(1) say of a file they mount no volume from or do not recognize; nothing else says the
    // file is wrong (ADR-0104). A mount point they cannot use, a busy device or a denied permission is not the file's.
    static let refusals = ["failed to mount", "no mountable file system", "not recognized"]

    static func refuses(_ failure: ToolFailure) -> Bool {
        guard case .exited = failure.end else { return false }
        let said = failure.said.lowercased()
        return refusals.contains { said.contains($0) }
    }

    // Copies `items` under the same paths; an eject that fails leaves the copy standing (ADR-0244).
    static func copy(
        _ items: [String], from image: URL, to folder: URL, diskutil: String = diskutil,
        ejectFailed: (ToolFailure) -> Void = { logger.error("\($0.description, privacy: .public)") }
    ) async throws {
        // A fresh folder of this user's, so a failed mount is the image's.
        let mountPoint = try PrivateMountPoint()
        defer { try? mountPoint.remove() }
        let attach = [
            "image", "attach", "--plist", "--readOnly", "--nobrowse", "--mountPoint", mountPoint.url.path, image.path,
        ]
        let output: Data
        do {
            output = try await Tool.run(diskutil, attach)
        } catch let failure as ToolFailure where refuses(failure) {
            throw WindowsMediaProblem.notUDF
        }
        let plist = try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any]
        let entities = plist?["system-entities"] as? [[String: Any]] ?? []
        let disk =
            entities.compactMap { $0["dev-entry"] as? String }.min { $0.count < $1.count } ?? mountPoint.url.path
        let copied = Result {
            guard plist != nil else {
                throw DiscImageError(
                    reason: "\(ToolFailure.command(URL(filePath: diskutil), attach)) printed no property list")
            }
            guard let volume = entities.lazy.compactMap({ $0["mount-point"] as? String }).first else {
                throw WindowsMediaProblem.notUDF
            }
            for item in items {
                try copyTree(
                    URL(filePath: volume, directoryHint: .isDirectory).appending(path: item),
                    to: folder.appending(path: item), named: item)
            }
        }
        do {
            _ = try await Tool.run(diskutil, ["eject", disk])
        } catch let failure as ToolFailure {
            ejectFailed(failure)
        }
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

// The Mac's tools the library runs.
struct StorageTools: Sendable {
    var hdiutil = DiscImage.hdiutil
    var diskutil = MountedImage.diskutil
    var sshKeygen = "/usr/bin/ssh-keygen"
}

enum Tool {
    // hdiutil, diskutil and ssh-keygen end in seconds; past this a run is ended.
    static let limit = Duration.seconds(10 * 60)

    // Its own task, which a cancel of the caller leaves to finish: an image is ejected once diskutil said where.
    static func run(_ path: String, _ arguments: [String]) async throws -> Data {
        let tool = URL(filePath: path)
        return try await Task { try await ChildProcess.succeeding(tool, arguments, within: Self.limit) }.value.output
    }
}
