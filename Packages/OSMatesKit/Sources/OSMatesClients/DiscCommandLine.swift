import Foundation
import OSMatesApplication
import OSMatesDomain

// `vm disc insert` and `eject`: the image the person names is checked and resolved on this Mac, against the command's
// folder, before osmatesd hears of it (ADR-0152). Each returns the line the command prints.
public struct DiscCommandLine: Sendable {
    let service: any VirtualMachineService
    let folder: URL
    // HostDiscImages.chosen: the file itself, not a link or an alias, of a disc's size, by its folder's real path.
    let choose: @Sendable (URL) throws -> URL

    public init(
        service: any VirtualMachineService, folder: URL, choose: @escaping @Sendable (URL) throws -> URL
    ) {
        self.service = service
        self.folder = folder
        self.choose = choose
    }

    public func insert(_ image: String, into machine: String, drive: Int, force: Bool) async throws -> String {
        let named = URL(filePath: (image as NSString).expandingTildeInPath, relativeTo: folder)
        let disc = try choose(named.absoluteURL.standardizedFileURL)
        let info = try await service.change(.disc(.insert(disc, drive: drive, force: force)), of: machine)
        let name = DiscFile.name(of: disc)
        return info.status.state.isFinal
            ? "\(name) is in disc drive \(drive) of \(info.status.name) from its next start."
            : "\(name) is in disc drive \(drive) of \(info.status.name)."
    }

    public func eject(from machine: String, drive: Int, force: Bool) async throws -> String {
        let info = try await service.change(.disc(.eject(drive: drive, force: force)), of: machine)
        return "Disc drive \(drive) of \(info.status.name) is empty."
    }
}
