import Foundation
import OSMatesDomain

// The guest's end of the tar stream is the agent's own `archive`, on the desktop, so the guest's files are read and
// written with the user's rights. Windows' tar takes names only in the ANSI code page (ADR-0045).
public struct ClipboardFiles: Sendable {
    static let archive = ["osmates-agent", "archive"]

    public typealias Progress = @Sendable (Double?) async -> Void

    private let clipboard: any GuestClipboard
    private let host: any HostFileSystem

    public init(clipboard: any GuestClipboard, host: any HostFileSystem) {
        self.clipboard = clipboard
        self.host = host
    }

    // The Mac's files and folders, measured against the limits before anything is copied.
    public func measure(_ paths: [String]) throws -> (count: Int, bytes: UInt64) {
        var count = 0
        var bytes: UInt64 = 0
        for path in paths {
            guard let item = try host.item(at: path) else {
                throw ServiceError.invalidGuestRequest("\(path) does not exist on this Mac.")
            }
            count += item.count
            bytes += item.size
        }
        guard ClipboardLimits.filesFit(count: count, bytes: bytes) else {
            throw ServiceError.clipboardLeftOut(ClipboardError.filesTooLarge(count: count, bytes: bytes).description)
        }
        return (count, bytes)
    }

    // The guest's clipboard is empty while the Mac's files unpack into a new folder of its staging folder, and then
    // holds them. A file in one of `shares` is not copied: the guest's clipboard names it on the share's drive
    // (ADR-0043). Returns where they are in the guest, and the clipboard's sequence.
    public func put(
        _ paths: [String], shares: SharePaths? = nil, origin: ClipboardOrigin, concealed: Bool, progress: Progress
    ) async throws -> (copy: ClipboardFileCopy, sequence: UInt64) {
        let placement = try place(paths, shares: shares)
        if !placement.copied.isEmpty {
            _ = try await clipboard.set(ClipboardContent(), origin: origin, concealed: false)
        }
        let copy = try await copy(placement, progress: progress)
        let sequence = try await clipboard.set(
            ClipboardContent(files: copy.paths), origin: origin, concealed: concealed)
        return (copy, sequence)
    }

    // The Mac's files where the guest can open them, as for a drop (ADR-0043): those in a share on its drive, the
    // others copied into a new folder of the user's staging folder.
    public func copyIntoGuest(_ paths: [String], shares: SharePaths?, progress: Progress) async throws
        -> ClipboardFileCopy
    {
        try await copy(try place(paths, shares: shares), progress: progress)
    }

    // The guest's path of each file, or nil for one to copy, checked against the limits before anything changes.
    private struct Placement {
        var guestPaths: [String?]
        var copied: [String]
        var names: [String]
        var bytes: UInt64
    }

    // A file in a share goes as its path when folders lead to it there: the guest cannot follow a link.
    private func place(_ paths: [String], shares: SharePaths?) throws -> Placement {
        guard paths.count <= ClipboardLimits.maximumFiles else {
            throw ServiceError.clipboardLeftOut(ClipboardError.tooManyFiles(paths.count).description)
        }
        // A folder's file URL ends with a slash.
        let paths = paths.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        let guestPaths = paths.map { path -> String? in
            guard let (share, guestPath) = shares?.guestPath(of: path),
                host.plainPath(path, inside: share.folder.path(percentEncoded: false)) != nil
            else { return nil }
            return guestPath
        }
        let copied = zip(paths, guestPaths).filter { $0.1 == nil }.map(\.0)
        guard !copied.isEmpty else { return Placement(guestPaths: guestPaths, copied: [], names: [], bytes: 0) }
        let (_, bytes) = try measure(copied)
        return Placement(guestPaths: guestPaths, copied: copied, names: try Self.windowsNames(of: copied), bytes: bytes)
    }

    private func copy(_ placement: Placement, progress: Progress) async throws -> ClipboardFileCopy {
        guard !placement.copied.isEmpty else {
            return ClipboardFileCopy(paths: placement.guestPaths.compactMap(\.self), bytes: 0)
        }
        let staging = try await clipboard.state().folder
        await progress(0)
        let name = Self.folderName()
        let archive = try host.archive(items: placement.copied, under: name)
        let channel: any GuestProcessChannel
        do {
            channel = try await clipboard.startOnDesktop(Self.archive + ["extract", staging], takesInput: true)
        } catch {
            await archive.cancel()
            throw error
        }
        let bytes = placement.bytes
        let sent = try await GuestArchiveStream.send(
            archive, to: channel, failure: "The guest could not unpack the files"
        ) { sent in
            await progress(bytes > 0 ? min(1, Double(sent) / Double(bytes)) : nil)
        }
        let target = GuestFile.appending(name, to: staging)
        var copies = placement.names.map { GuestFile.appending($0, to: target) }.makeIterator()
        let paths = placement.guestPaths.compactMap { $0 ?? copies.next() }
        return ClipboardFileCopy(paths: paths, bytes: sent)
    }

    // As the guest's tar names them, and Windows takes two names that differ only in case for one.
    static func windowsNames(of paths: [String]) throws -> [String] {
        let names: [String]
        do {
            names = try paths.map { try WindowsFileName.of(URL(filePath: $0).lastPathComponent) }
        } catch let error as ClipboardError {
            throw ServiceError.clipboardLeftOut(error.description)
        }
        guard Set(names.map { $0.lowercased() }).count == names.count else {
            throw ServiceError.clipboardLeftOut(
                "Two of the files have one name in Windows, which does not tell case apart; rename one on the Mac first."
            )
        }
        return names
    }

    // Packs the files the guest's clipboard lists, as the user, and unpacks them into `folder` on the Mac. A file on
    // the drive of one of `shares` is not copied: the Mac gets its path in the share's folder (ADR-0043).
    public func copyToMac(
        _ state: GuestClipboardState, into folder: String, shares: SharePaths? = nil, progress: Progress
    ) async throws -> ClipboardFileCopy {
        guard state.files != nil else {
            throw ServiceError.invalidGuestRequest("The guest's clipboard holds no files.")
        }
        let (parts, leftOut) = state.fitting()
        guard parts.contains(.files), let files = state.files else {
            throw ServiceError.clipboardLeftOut(leftOut.first { $0.part == .files }?.reason ?? "")
        }
        let listed = try await clipboard.read(.files, of: state).files ?? []
        let macPaths = listed.map { path -> String? in
            guard let (share, macPath) = shares?.macPath(of: path) else { return nil }
            return host.plainPath(macPath, inside: share.folder.path(percentEncoded: false))
        }
        let paths = zip(listed, macPaths).filter { $0.1 == nil }.map(\.0)
        guard !paths.isEmpty else { return ClipboardFileCopy(paths: macPaths.compactMap(\.self), bytes: 0) }
        let copy = try await unpack(paths, count: files.count, bytes: files.bytes, into: folder, progress: progress)
        var unpacked = copy.paths.makeIterator()
        return ClipboardFileCopy(paths: macPaths.compactMap { $0 ?? unpacked.next() }, bytes: copy.bytes)
    }

    // A file or folder the user dragged off the guest's window, unpacked into `folder` (ADR-0043). Returns its path
    // there.
    public func copyDragged(_ file: GuestDraggedFile, into folder: String, progress: Progress) async throws -> String {
        guard ClipboardLimits.filesFit(count: file.count, bytes: file.bytes) else {
            throw ServiceError.clipboardLeftOut(
                ClipboardError.filesTooLarge(count: file.count, bytes: file.bytes).description)
        }
        let copy = try await unpack([file.path], count: file.count, bytes: file.bytes, into: folder, progress: progress)
        return copy.paths[0]
    }

    // Packs the guest's files and folders as the user and unpacks them into `folder`, within the guest's own measure
    // of them: `count` items of `bytes` bytes.
    private func unpack(_ paths: [String], count: Int, bytes: UInt64, into folder: String, progress: Progress)
        async throws -> ClipboardFileCopy
    {
        let arguments = try Self.packing(paths)
        let names = paths.map(GuestFile.lastComponent)
        let sink = try host.extract(into: folder)
        let channel: any GuestProcessChannel
        do {
            channel = try await clipboard.startOnDesktop(arguments, takesInput: false)
        } catch {
            await sink.cancel()
            throw error
        }
        // A tar archive adds a header and padding to each entry, and two empty blocks at its end.
        let limit = bytes + UInt64(count + 2) * 3 * 512 + (1 << 20)
        let received = try await GuestArchiveStream.receive(
            into: sink, from: channel, limit: limit, failure: "The guest could not pack the files"
        ) { received in
            await progress(bytes > 0 ? min(1, Double(received) / Double(bytes)) : nil)
        }
        // A link would lead a program given the files out of the folder, to a file of the Mac's.
        do {
            try host.checkPlainItems(names, in: folder)
        } catch {
            throw ServiceError.guestRequestFailed("The guest sent what is not only files and folders: \(error)")
        }
        return ClipboardFileCopy(paths: names.map { URL(filePath: folder).appending(path: $0).path }, bytes: received)
    }

    // The guest is untrusted, and Windows ends a command line at 32767 characters. -C starts a folder's names.
    static func packing(_ paths: [String]) throws -> [String] {
        guard !paths.isEmpty, paths.count <= ClipboardLimits.maximumFiles else {
            throw ServiceError.guestRequestFailed("The guest listed \(paths.count) files.")
        }
        var arguments = archive + ["create"]
        var parent: String?
        var names = Set<String>()
        for path in paths {
            let name = GuestFile.lastComponent(of: path)
            guard GuestFile.isWindowsPath(path), !path.contains("\0"), !["", ".", "..", "-C"].contains(name),
                names.insert(name.lowercased()).inserted
            else { throw ServiceError.guestRequestFailed("The guest listed a file \(path.debugDescription).") }
            let folder = GuestFile.parent(of: path)
            if folder != parent {
                arguments += ["-C", folder]
                parent = folder
            }
            arguments.append(name)
        }
        guard arguments.reduce(0, { $0 + $1.utf16.count + 3 }) < 32000 else {
            throw ServiceError.clipboardLeftOut(
                "The files' names are too long together for a command line in the guest; copy them with "
                    + "`osmates vm copy`.")
        }
        return arguments
    }

    public static func folderName() -> String {
        String(UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12))
    }
}
