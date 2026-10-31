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
                verification: Self.compare(local, copy.sha256, bytes: copy.size),
                sha256: local == copy.sha256 ? local : nil)
        case .folder:
            let archive = try host.archive(source, as: GuestFile.lastComponent(of: destination))
            let parent = GuestFile.parent(of: destination)
            let unpack = Self.tar(["-x", "-f", "-", "-C", parent], windows: GuestFile.isWindowsPath(parent))
            let channel: FollowedProcess
            do {
                channel = try await service.startFollowing(
                    GuestProcessRequest(unpack, user: transfer.owner, takesInput: true), in: id,
                    machine: transfer.machine, note: Self.waiting(for: transfer.machine, progress))
            } catch {
                await archive.cancel()
                throw error
            }
            let sent = try await GuestArchiveStream.send(
                archive, to: channel, failure: "The guest's tar could not unpack \(name)"
            ) { sent in
                await progress(Self.progress(sent, of: item.size, "Copying \(name)"))
            }
            return TransferResult(
                destination: destination, bytes: sent, files: 0,
                verification: Verification(.verified, "The guest's tar unpacked every entry (exit status 0)."))
        }
    }

    // MARK: - Guest to Mac

    // What arrives on the Mac is quarantined, as a download is (ADR-0129).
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
            let file = try host.createFileFromGuest(destination)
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
                verification: Self.compare(local, original.sha256, bytes: original.size),
                sha256: local == original.sha256 ? local : nil)
        case .directory:
            let folder = try host.extractFromGuest(into: destination, .tree)
            let pack = Self.tar(["-c", "-f", "-", "-C", source, "."], windows: GuestFile.isWindowsPath(source))
            let channel: FollowedProcess
            do {
                channel = try await service.startFollowing(
                    GuestProcessRequest(pack), in: id, machine: transfer.machine,
                    note: Self.waiting(for: transfer.machine, progress))
            } catch {
                await folder.cancel()
                throw error
            }
            let received = try await GuestArchiveStream.receive(
                into: folder, from: channel, failure: "The guest's tar could not pack \(source)"
            ) { received in
                await progress(JobProgress(message: "Copying \(host: name): \(received) bytes"))
            }
            return TransferResult(
                destination: destination, bytes: received, files: 0,
                verification: Verification(.verified, "Both ends' tar finished without errors."))
        case .symlink, .other:
            throw ServiceError.invalidGuestRequest("\(source) is neither a file nor a folder.")
        }
    }

    // MARK: - Helpers

    // What a job's progress says while the guest's agent does not answer; the transfer's own progress follows.
    static func waiting(for machine: String, _ progress: @escaping Progress) -> FollowedProcess.Note {
        { silence in
            guard let silence else { return }
            await progress(JobProgress(message: "Waiting for the guest agent of \(host: machine): \(silence)"))
        }
    }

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

    private static func progress(_ done: UInt64, of total: UInt64, _ message: String) -> JobProgress {
        JobProgress(fraction: total > 0 ? min(1, Double(done) / Double(total)) : nil, message: HostText(host: message))
    }

    private static func compare(_ local: String, _ remote: String, bytes: UInt64) -> Verification {
        local == remote
            ? Verification(.verified, "Both ends have \(bytes) bytes with SHA-256 \(remote).")
            : Verification(.failed, "The copy's SHA-256 \(remote) differs from the original's \(local).")
    }
}
