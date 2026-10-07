import Foundation
import OSMatesDomain

enum SeedImage {
    static let volumeName = "cidata"

    static func write(_ seed: CloudInitSeed, guestAgent: URL?, to iso: URL) throws {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-seed-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, text) in seed.files {
                try Data(text.utf8).write(to: folder.appending(path: name))
            }
            if let guestAgent {
                try FileManager.default.copyItem(
                    at: guestAgent, to: folder.appending(path: CloudInitSeed.agentFileName))
            }
        } catch {
            throw StorageError.seedFailed(error.localizedDescription)
        }

        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = [
            "makehybrid", "-quiet", "-ov", "-iso", "-joliet", "-default-volume-name", volumeName,
            "-o", iso.path, folder.path,
        ]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw StorageError.seedFailed(error.localizedDescription)
        }
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw StorageError.seedFailed("hdiutil exited with \(process.terminationStatus): \(message)")
        }
    }
}
