import Foundation
import OSMatesDomain

// Copies files and folders between the Mac and a running machine (ADR-0032). A file moves in chunks and is checked
// against its SHA-256 at the other end; a folder moves as a tar stream through the guest's tar, as root or, for a
// push, as the account that is to own it.
public struct FileTransfers: Sendable {
    public typealias Progress = @Sendable (JobProgress) async -> Void

    private let service: any VirtualMachineService
    private let host: any HostFileSystem

    public init(service: any VirtualMachineService, host: any HostFileSystem) {
        self.service = service
        self.host = host
    }

    public func perform(_ transfer: FileTransfer, in id: VirtualMachineID, progress: @escaping Progress)
        async throws -> TransferResult
    {
        switch transfer.direction {
        case .push: try await push(transfer, in: id, progress: progress)
        case .pull: try await pull(transfer, in: id, progress: progress)
        }
    }

    // MARK: - Mac to guest

    private func push(_ transfer: FileTransfer, in id: VirtualMachineID, progress: @escaping Progress) async throws
        -> TransferResult
    {
        let source = transfer.paths.host
        guard let item = try host.item(at: source) else {
            throw ServiceError.invalidGuestRequest("\(source) does not exist on this Mac.")
        }
        let name = URL(filePath: source).lastPathComponent
        let destination = try await destination(transfer.paths.guest, named: name, in: id)
        switch item.kind {
        case .file:
            let file = try host.openFile(source)
            var sent: UInt64 = 0
            do {
                try await service.writeFile(destination, mode: item.mode, owner: transfer.owner, in: id) {
                    guard let data = try await file.read(upTo: GuestFile.maximumChunk * GuestFile.transferDepth)
                    else { return nil }
                    sent += UInt64(data.count)
                    await progress(Self.progress(sent, of: item.size, "Copying \(name)"))
                    return data
                }
            } catch {
                await file.cancel()
                throw error
            }
            let local = try await file.finish()
            let copy = try await service.fileDigest(destination, in: id)
            return TransferResult(
                destination: destination, bytes: sent, files: 1,
                verification: Self.compare(local, copy.sha256, bytes: copy.size))
        case .folder:
            let archive = try host.archive(source, as: GuestFile.lastComponent(of: destination))
            let parent = GuestFile.parent(of: destination)
            let unpack = Self.tar(["-x", "-f", "-", "-C", parent], windows: GuestFile.isWindowsPath(parent))
            let process = try await service.startProcess(
                GuestProcessRequest(unpack, user: transfer.owner, takesInput: true), in: id)
            let channel = ServiceProcessChannel(service: service, process: process)
            var sent: UInt64 = 0
            let exit: GuestProcessState
            let errors: Data
            do {
                (errors, exit) = try await channel.killingOnCancel {
                    async let complaints = Self.collect(.standardError, of: channel)
                    try await channel.sendInput {
                        try Task.checkCancellation()
                        guard let data = try await archive.read(upTo: GuestFile.maximumChunk) else { return nil }
                        sent += UInt64(data.count)
                        await progress(Self.progress(sent, of: item.size, "Copying \(name)"))
                        return data
                    }
                    return (try await complaints, try await channel.waitForExit())
                }
                _ = try await archive.finish()
                try? await channel.release()
            } catch {
                await archive.cancel()
                try? await channel.release()
                throw error
            }
            guard exit.exitCode == 0 else {
                throw ServiceError.guestRequestFailed(
                    "The guest's tar could not unpack \(name): \(String(decoding: errors, as: UTF8.self))")
            }
            return TransferResult(
                destination: destination, bytes: sent, files: 0,
                verification: Verification(.verified, "The guest's tar unpacked every entry (exit status 0)."))
        }
    }

    // MARK: - Guest to Mac

    private func pull(_ transfer: FileTransfer, in id: VirtualMachineID, progress: @escaping Progress) async throws
        -> TransferResult
    {
        let source = transfer.paths.guest
        let status = try await service.fileStatus(source, in: id)
        let name = GuestFile.lastComponent(of: source)
        var destination = transfer.paths.host
        if try destination.hasSuffix("/") || host.item(at: destination)?.kind == .folder {
            destination = URL(filePath: destination).appending(path: name).path
        }
        switch status.kind {
        case .file:
            let file = try host.createFile(destination)
            var received: UInt64 = 0
            do {
                _ = try await service.readFile(source, in: id) { data in
                    try await file.write(data)
                    received += UInt64(data.count)
                    await progress(Self.progress(received, of: status.size, "Copying \(name)"))
                }
            } catch {
                await file.cancel()
                throw error
            }
            let local = try await file.finish()
            let original = try await service.fileDigest(source, in: id)
            return TransferResult(
                destination: destination, bytes: received, files: 1,
                verification: Self.compare(local, original.sha256, bytes: original.size))
        case .directory:
            let folder = try host.extract(into: destination)
            let pack = Self.tar(["-c", "-f", "-", "-C", source, "."], windows: GuestFile.isWindowsPath(source))
            let process = try await service.startProcess(GuestProcessRequest(pack), in: id)
            let channel = ServiceProcessChannel(service: service, process: process)
            var received: UInt64 = 0
            let exit: GuestProcessState
            let errors: Data
            do {
                (errors, exit) = try await channel.killingOnCancel {
                    async let complaints = Self.collect(.standardError, of: channel)
                    try await channel.receiveOutput(.standardOutput) { data in
                        try await folder.write(data)
                        received += UInt64(data.count)
                        await progress(JobProgress(message: "Copying \(name): \(received) bytes"))
                    }
                    return (try await complaints, try await channel.waitForExit())
                }
                try? await channel.release()
                try Task.checkCancellation()
            } catch {
                await folder.cancel()
                try? await channel.release()
                throw error
            }
            guard exit.exitCode == 0 else {
                await folder.cancel()
                throw ServiceError.guestRequestFailed(
                    "The guest's tar could not pack \(source): \(String(decoding: errors, as: UTF8.self))")
            }
            _ = try await folder.finish()
            return TransferResult(
                destination: destination, bytes: received, files: 0,
                verification: Verification(.verified, "Both ends' tar finished without errors."))
        case .symlink, .other:
            throw ServiceError.invalidGuestRequest("\(source) is neither a file nor a folder.")
        }
    }

    // MARK: - Helpers

    // A guest path that ends with a separator, or names a folder, takes the item into it under its own name.
    private func destination(_ path: String, named name: String, in id: VirtualMachineID) async throws -> String {
        if GuestFile.isFolder(path) {
            return path + name
        }
        if let status = try? await service.fileStatus(path, in: id), status.kind == .directory {
            return GuestFile.appending(name, to: path)
        }
        return path
    }

    // Root extracting a tar keeps the owners recorded in it, which are the Mac's; Windows' tar has no owners.
    static func tar(_ arguments: [String], windows: Bool) -> [String] {
        let extracting = arguments.first == "-x"
        return ["tar"] + arguments + (extracting && !windows ? ["--no-same-owner"] : [])
    }

    private static func collect(_ stream: GuestOutputStream, of channel: some GuestProcessChannel) async throws
        -> Data
    {
        var collected = Data()
        try await channel.receiveOutput(stream) { data in
            collected.append(data.prefix(64 * 1024 - collected.count))
        }
        return collected
    }

    private static func progress(_ done: UInt64, of total: UInt64, _ message: String) -> JobProgress {
        JobProgress(fraction: total > 0 ? min(1, Double(done) / Double(total)) : nil, message: message)
    }

    private static func compare(_ local: String, _ remote: String, bytes: UInt64) -> Verification {
        local == remote
            ? Verification(.verified, "Both ends have \(bytes) bytes with SHA-256 \(remote).")
            : Verification(.failed, "The copy's SHA-256 \(remote) differs from the original's \(local).")
    }
}
