import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// A Windows machine's firmware.fd: read, swapped in one step while the machine is stopped, and held by its snapshots
// (ADR-0172). nvram.bin is only read here.
extension FileMachineStore {
    public func snapshotHoldsFirmware(_ snapshot: UUID, of id: VirtualMachineID) async -> Bool {
        DiskImageFile.exists(bundle(for: id).snapshot(snapshot).firmwareCode)
    }

    public func firmwareFile(_ file: URL) async throws -> FirmwareFile {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hasher = SHA256()
            var size: UInt64 = 0
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
                size += UInt64(chunk.count)
            }
            return FirmwareFile(size: size, sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined())
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
    }

    public func variableStoreLayout(of file: URL) async throws -> FirmwareVariableStore.Layout {
        let head: Data
        let size: UInt64
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            head = try handle.read(upToCount: FirmwareVariableStore.layoutHead) ?? Data()
            size = try handle.seekToEnd()
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
        do {
            return try FirmwareVariableStore.layout(of: head, fileSize: size)
        } catch let error as FirmwareVariableStoreError {
            throw StorageError.readFailed(file.path, error.description)
        }
    }

    public func replaceFirmware(of id: VirtualMachineID, with code: URL) async throws {
        let bundle = bundle(for: id)
        guard DiskImageFile.exists(bundle.url) else { throw StorageError.noBundle(id) }
        try DiskImageFile.replace(bundle.firmwareCode, withCopyOf: code, discard: trash.discard)
    }
}
