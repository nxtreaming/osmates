import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import OSMatesXPC

@testable import OSMatesImages

// A folder of another app's machine files a test writes, opened as a client hands them (ADR-0117).
final class ImportTestFolder {
    let root: URL
    private var handles: [FileHandle] = []

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-import-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        for handle in handles { try? handle.close() }
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ name: String, _ data: Data) throws {
        let file = root.appending(path: name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    func folder(_ name: String) throws {
        try FileManager.default.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true)
    }

    // Every entry to depth 2, folders included, and every regular file handed.
    var entries: [String] {
        var found: [String] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names.sorted() {
            found.append(name)
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: root.appending(path: name).path, isDirectory: &isFolder),
                isFolder.boolValue
            {
                let inner =
                    (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: name).path)) ?? []
                found += inner.sorted().map { "\(name)/\($0)" }
            }
        }
        return found
    }

    private func isFile(_ entry: String) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.appending(path: entry).path, isDirectory: &isFolder)
            && !isFolder.boolValue
    }

    func source(chosen: String? = nil) throws -> HandedSource {
        let files = try entries.filter(isFile).map { entry in
            let handle = try FileHandle(forReadingFrom: root.appending(path: entry))
            handles.append(handle)
            return HandedFile(handle: handle, name: entry)
        }
        return HandedSource(folder: root.path, chosen: chosen, entries: entries, files: files)
    }

    func named(chosen: String? = nil, largestTables: Int = NamedFiles.largestTables) throws -> NamedFiles {
        let source = try source(chosen: chosen)
        var inputs: [String: ImageInput] = [:]
        for file in source.files {
            inputs[file.name] = try ImageInput(file.handle)
        }
        return NamedFiles(
            folder: root.path, sourceName: chosen ?? root.lastPathComponent, chosen: chosen, entries: source.entries,
            inputs: inputs, largestTables: largestTables)
    }

    // The platform files' bounds stand in for Virtualization.framework's initializers, which MacPlatformFilesTests run.
    func survey(chosen: String? = nil, macPlatform: MacPlatformFiles.Check = MacPlatformFiles.checkBounds) throws
        -> MachineImportSurveyor.Found
    {
        try MachineImportSurveyor.survey(named(chosen: chosen), macPlatform: macPlatform)
    }

    func refusal(chosen: String? = nil) throws -> ImportProblem? {
        do {
            _ = try survey(chosen: chosen)
            return nil
        } catch let problem as ImportProblem {
            return problem
        }
    }

    // The folder as the client walks and hands it, whose listing goes past depth 2 for saved states.
    func walkedRefusal() throws -> ImportProblem? {
        let source = try HandedFiles.openSource(root)
        handles += source.files.map(\.handle)
        var inputs: [String: ImageInput] = [:]
        for file in source.files {
            inputs[file.name] = try ImageInput(file.handle)
        }
        let named = NamedFiles(
            folder: source.folder, sourceName: root.lastPathComponent, chosen: nil, entries: source.entries,
            inputs: inputs)
        do {
            _ = try MachineImportSurveyor.survey(named, macPlatform: MacPlatformFiles.checkBounds)
            return nil
        } catch let problem as ImportProblem {
            return problem
        }
    }
}

extension MachineImportSurveyor.Source {
    var reader: (any VirtualDisk)? {
        if case .disk(let disk) = self { disk } else { nil }
    }
}

extension VirtualDisk {
    // The whole disk as its copy writes it.
    func contents() throws -> Data {
        try read(at: 0, count: Int(size))
    }

    func allocatedRanges() throws -> [Range<UInt64>] {
        var ranges: [Range<UInt64>] = []
        try forEachAllocatedRange { ranges.append($0) }
        return ranges
    }

    func sha256() throws -> String {
        SHA256.hash(data: try contents()).map { String(format: "%02x", $0) }.joined()
    }
}
