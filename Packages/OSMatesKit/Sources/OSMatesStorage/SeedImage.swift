import Foundation
import OSMatesDomain

enum SeedImage {
    static let volumeName = "cidata"

    static func write(_ seed: CloudInitSeed, guestAgent: URL?, to iso: URL) throws {
        try write(.cloudInit(seed), guestAgent: guestAgent, to: iso)
    }

    static func write(_ seed: MachineSeed, guestAgent: URL?, to iso: URL) throws {
        do {
            try DiscImage.write(to: iso, volumeName: volumeName) { folder in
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

    // diskutil(8)'s word that it cannot mount or recognize the file; nothing else says the file is wrong (ADR-0104).
    var refusesImage: Bool {
        guard let said = said?.lowercased() else { return false }
        return said.contains("mount") || said.contains("recogni")
    }
}

// An ISO 9660 image with Joliet names, which `hdiutil` writes from a folder. A disc that boots has `bootImage`, a file
// of the folder, as its El Torito image for UEFI, without emulation, as Microsoft's oscdimg masters Windows media.
enum DiscImage {
    static func write(
        to iso: URL, volumeName: String, bootImage: String? = nil, files populate: (URL) throws -> Void
    ) throws {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-disc-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try populate(folder)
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
        _ = try Tool.run("/usr/bin/hdiutil", arguments + ["-o", iso.path, folder.path])
    }
}

// Files of a disc image, read from the volume macOS mounts read-only and keeps out of the Finder. An image macOS
// mounts no volume from, or that lacks an item, is the wrong file (ADR-0104).
enum MountedImage {
    // Copies `items`, files or folders, from the image into `folder` under the same paths.
    static func copy(_ items: [String], from image: URL, to folder: URL) throws {
        let mountPoint = FileManager.default.temporaryDirectory.appending(
            path: "osmates-media-\(UUID().uuidString)", directoryHint: .isDirectory)
        let output: Data
        do {
            output = try Tool.run(
                "/usr/sbin/diskutil",
                ["image", "attach", "--plist", "--readOnly", "--nobrowse", "--mountPoint", mountPoint.path, image.path])
        } catch let error as DiscImageError where error.refusesImage {
            throw WindowsMediaProblem.notUDF
        }
        let entities =
            (try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any])?[
                "system-entities"] as? [[String: Any]] ?? []
        let disk = entities.compactMap { $0["dev-entry"] as? String }.min { $0.count < $1.count } ?? mountPoint.path
        defer { _ = try? Tool.run("/usr/sbin/diskutil", ["eject", disk]) }
        guard let volume = entities.lazy.compactMap({ $0["mount-point"] as? String }).first else {
            throw WindowsMediaProblem.notUDF
        }
        for item in items {
            try copyTree(
                URL(filePath: volume, directoryHint: .isDirectory).appending(path: item),
                to: folder.appending(path: item), named: item)
        }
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
    // Runs a tool of the system to its end and returns what it printed; one that fails throws what it said.
    static func run(_ path: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            throw DiscImageError(reason: error.localizedDescription)
        }
        // Both pipes are read at once, so that neither fills while the tool waits to write the other. The reader is a
        // thread of its own: a work item on a queue may wait for the threads this waits on.
        let said = Said()
        let read = DispatchSemaphore(value: 0)
        Thread {
            said.data = errors.fileHandleForReading.readDataToEndOfFile()
            read.signal()
        }.start()
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        read.wait()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errors = String(decoding: said.data, as: UTF8.self)
            // A tool that says nothing on standard error may say why on standard output.
            let message = errors.isEmpty ? String(decoding: printed, as: UTF8.self) : errors
            let tool = URL(filePath: path).lastPathComponent
            throw DiscImageError(reason: "\(tool) exited with \(process.terminationStatus): \(message)", said: message)
        }
        return printed
    }

    // Written by the reader before it signals.
    private final class Said: @unchecked Sendable {
        var data = Data()
    }
}
