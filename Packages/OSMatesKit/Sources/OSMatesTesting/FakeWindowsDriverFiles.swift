import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A driver set of the app's folders and names with small files of their own, and the files it serves; a file may be
// served changed or not at all (ADR-0114).
public final class FakeWindowsDriverFiles: WindowsDriverFiles {
    private let state = Mutex((changed: Set<String>(), missing: Set<String>(), reads: [String]()))

    public init() {}

    public static func contents(of folder: String, _ name: String) -> Data {
        Data("\(folder)/\(name) of the fake set".utf8)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func faked(_ files: [String: String], in folder: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: files.keys.map { ($0, sha256(contents(of: folder, $0))) })
    }

    public static let set: WindowsDriverSet = {
        let current = WindowsDriverSet.current
        var installer = current.installer
        installer.files = faked(installer.files, in: installer.folder)
        return WindowsDriverSet(
            name: "fake drivers 1.0",
            drivers: current.drivers.map { driver in
                var faked = driver
                faked.files = FakeWindowsDriverFiles.faked(driver.files, in: driver.folder)
                return faked
            }, installer: installer, service: current.service)
    }()

    // The Windows 3D driver package with a file and a published INF of its own (ADR-0193).
    public static let graphicsDriver: WindowsGraphicsDriver = {
        var package = WindowsGraphicsDriver.current
        package.file.sha256 = sha256(contents(of: package.file.folder, package.file.name))
        package.setupFileDigests = [sha256(publishedSetupFile)]
        return package
    }()

    public static let publishedSetupFile = contents(of: "viogpu3d", "viogpu3d.inf")

    public var reads: [String] {
        state.withLock { $0.reads }
    }

    public func contents(of file: WindowsDriverFile) throws -> Data {
        let (changed, missing) = state.withLock { state in
            state.reads.append(file.description)
            return (state.changed.contains(file.description), state.missing.contains(file.description))
        }
        if missing {
            throw WindowsDriverFileError.missing(file, reason: "No such file")
        }
        let data = Self.contents(of: file.folder, file.name) + (changed ? Data([0]) : Data())
        let digest = Self.sha256(data)
        guard digest == file.sha256 else { throw WindowsDriverFileError.changed(file, sha256: digest) }
        return data
    }
}
