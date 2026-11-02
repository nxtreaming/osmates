import CryptoKit
import Foundation
import OSMatesDomain
import Virtualization

// Their bytes stay in the import's child; the survey carries only their digest (ADR-0147 point 4).
struct MacPlatformSource {
    var hardwareModel: Data
    var machineIdentifier: Data
    // The handed entry of the auxiliary storage, and its file.
    var auxiliaryStorageName: String
    var auxiliaryStorage: ImageInput

    static let largestModel = 64 << 10
    static let largestIdentifier = 4 << 10
    static let auxiliaryStorageSizes = UInt64(1)...UInt64(256 << 20)

    // The files' bounds, before anything reads them as what they hold.
    func checkBounds() throws(ImportProblem) {
        guard (1...Self.largestModel).contains(hardwareModel.count),
            (1...Self.largestIdentifier).contains(machineIdentifier.count)
        else { throw .malformed(.macPlatform) }
        guard Self.auxiliaryStorageSizes.contains(auxiliaryStorage.size) else { throw .malformed(.auxiliaryStorage) }
    }

    // SHA-256 over each file's length and bytes, as lowercase hex.
    var digest: String {
        var hash = SHA256()
        for data in [hardwareModel, machineIdentifier] {
            withUnsafeBytes(of: UInt64(data.count).littleEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum MacPlatformFiles {
    // What the survey runs on a source's platform files; the fuzz target runs a stub, as these are Apple's code.
    typealias Check = (MacPlatformSource) throws(ImportProblem) -> String

    static func check(_ source: MacPlatformSource) throws(ImportProblem) -> String {
        try source.checkBounds()
        guard let model = VZMacHardwareModel(dataRepresentation: source.hardwareModel) else {
            throw .malformed(.macPlatform)
        }
        guard model.isSupported else { throw .hardwareModelUnsupported }
        guard VZMacMachineIdentifier(dataRepresentation: source.machineIdentifier) != nil else {
            throw .malformed(.macPlatform)
        }
        return source.digest
    }

    static func checkBounds(_ source: MacPlatformSource) throws(ImportProblem) -> String {
        try source.checkBounds()
        return source.digest
    }

    // Into the staging bundle beside disk.img, as MachineBundle names them; a new identity leaves the identifier for
    // the first start to make.
    static func write(_ source: MacPlatformSource, into folder: URL, identifier: Bool) throws {
        let bundle = MachineBundle(url: folder)
        try source.hardwareModel.write(to: bundle.hardwareModel)
        if identifier {
            try source.machineIdentifier.write(to: bundle.machineIdentifier)
        }
        try SparseFileWriter(creating: bundle.auxiliaryStorage).copy(
            from: source.auxiliaryStorage, short: ImportProblem.malformed(.auxiliaryStorage))
    }

    static func files(in folder: URL) -> [URL] {
        let bundle = MachineBundle(url: folder)
        return [bundle.hardwareModel, bundle.machineIdentifier, bundle.auxiliaryStorage]
    }
}
