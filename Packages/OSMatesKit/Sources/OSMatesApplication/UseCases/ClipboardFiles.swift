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
    // holds them. Returns where they are in the guest, and the clipboard's sequence.
    public func put(_ paths: [String], origin: ClipboardOrigin, concealed: Bool, progress: Progress) async throws
        -> (copy: ClipboardFileCopy, sequence: UInt64)
    {
        let (_, bytes) = try measure(paths)
        let names = try Self.windowsNames(of: paths)
        _ = try await clipboard.set(ClipboardContent(), origin: origin, concealed: false)
        let staging = try await clipboard.state().folder
        await progress(0)
        let name = Self.folderName()
        let archive = try host.archive(items: paths, under: name)
        let channel: any GuestProcessChannel
        do {
            channel = try await clipboard.startOnDesktop(Self.archive + ["extract", staging], takesInput: true)
        } catch {
            await archive.cancel()
            throw error
        }
        let sent = try await GuestArchiveStream.send(
            archive, to: channel, failure: "The guest could not unpack the files"
        ) { sent in
            await progress(bytes > 0 ? min(1, Double(sent) / Double(bytes)) : nil)
        }
        let target = GuestFile.appending(name, to: staging)
        let copy = ClipboardFileCopy(paths: names.map { GuestFile.appending($0, to: target) }, bytes: sent)
        let sequence = try await clipboard.set(
            ClipboardContent(files: copy.paths), origin: origin, concealed: concealed)
        return (copy, sequence)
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

    // Packs the files the guest's clipboard lists, as the user, and unpacks them into `folder` on the Mac.
    public func copyToMac(_ state: GuestClipboardState, into folder: String, progress: Progress) async throws
        -> ClipboardFileCopy
    {
        guard state.files != nil else {
            throw ServiceError.invalidGuestRequest("The guest's clipboard holds no files.")
        }
        let (parts, leftOut) = state.fitting()
        guard parts.contains(.files), let files = state.files else {
            throw ServiceError.clipboardLeftOut(leftOut.first { $0.part == .files }?.reason ?? "")
        }
        let paths = try await clipboard.read(.files, of: state).files ?? []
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
        let limit = files.bytes + UInt64(files.count + 2) * 3 * 512 + (1 << 20)
        let received = try await GuestArchiveStream.receive(
            into: sink, from: channel, limit: limit, failure: "The guest could not pack the files"
        ) { received in
            await progress(files.bytes > 0 ? min(1, Double(received) / Double(files.bytes)) : nil)
        }
        // A link would lead a program given the files out of the folder, to a file of the Mac's.
        do {
            try host.checkPlainItems(names, in: folder)
        } catch {
            throw ServiceError.guestRequestFailed("The guest sent what is not only files and folders: \(error)")
        }
        return ClipboardFileCopy(
            paths: names.map { URL(filePath: folder).appending(path: $0).path }, bytes: received)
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
