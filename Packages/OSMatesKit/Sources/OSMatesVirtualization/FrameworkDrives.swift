import Foundation
import OSMatesApplication
import OSMatesDomain
import Virtualization

// A run's DVD drives on Virtualization.framework, which opens an image only by its URL: each disc the runner opened is
// cloned into the folder osmatesd named, which no share reaches, so that the framework reads the very file the worker
// checked (ADR-0152).
@MainActor
struct FrameworkDrives {
    struct Disc {
        var opened: OpenedDisc
        var clone: URL
    }

    let machine: VirtualMachineID
    let count: Int
    // The drives that hold OSMates' own disc, by drive from 0.
    let required: Set<Int>
    // This run's alone; without one no disc goes in.
    let folder: URL?
    let images: (any DiscImages)?
    private(set) var discs: [Int: Disc] = [:]
    // What a clone could not take as the machine was made, which the machine's events then say.
    private(set) var unavailable: [(drive: Int, name: String, reason: DiscRefusal)] = []

    var clones: [Int: URL] {
        discs.mapValues(\.clone)
    }

    // A required disc that cannot be cloned fails the start, as one that does not open does, and takes the clones made
    // so far with it; so does any disc of a machine that starts from its discs, which has nothing else to start from
    // (ADR-0204). Another leaves its drive empty.
    static func make(for spec: VirtualMachineSpec, discs opened: MachineDiscs, images: (any DiscImages)?) async throws
        -> FrameworkDrives
    {
        let drives = spec.discDrives ?? []
        var made = FrameworkDrives(
            machine: spec.id, count: drives.count,
            required: Set(drives.indices.filter { drives[$0].required }), folder: opened.clones, images: images)
        // What a run that ended without removing its clones left.
        if let folder = made.folder { Self.remove(folder) }
        for index in 0..<made.count {
            guard let disc = opened.disc(inDrive: index) else { continue }
            let folder = made.folder
            let clone = await Self.work(images, within: nil) { images throws(DiscRefusal) in
                try images.clone(disc, into: try Self.folder(folder))
            }
            switch clone {
            case .success(let clone):
                made.discs[index] = Disc(opened: disc, clone: clone)
            case .failure(let reason) where made.required.contains(index):
                made.removeAll()
                throw ServiceError.discUnavailable(disc: disc.name, reason: reason)
            case .failure(let reason) where opened.startsFromThem:
                made.removeAll()
                throw StartFailure.nothingToStartFrom(disc: disc.name, reason: reason)
            case .failure(let reason):
                made.unavailable.append((index, disc.name, reason))
            }
        }
        return made
    }

    // A disc a restore could not attach again leaves its drive empty, with the event that says so; a required one fails
    // the restore.
    mutating func restoreFailed(_ index: Int, reason: DiscRefusal) throws -> MachineEvent? {
        guard let gone = discs[index] else { return nil }
        put(nil, in: index)
        if required.contains(index) {
            throw ServiceError.discUnavailable(disc: gone.opened.name, reason: reason)
        }
        return .discUnavailable(drive: index, name: gone.opened.name, reason: reason)
    }

    // The clone and the device that opens it, off the main queue within `limit`, before the drive's disc goes: a
    // preparation that comes later goes again.
    func prepare(_ disc: OpenedDisc, for index: Int, within limit: Duration) async throws(DiscRefusal)
        -> FrameworkDisc
    {
        let (folder, uuid) = (folder, uuid(of: index))
        let discard: @Sendable (FrameworkDisc) -> Void = { $0.discard() }
        return try await Self.work(images, within: limit, late: discard) { images throws(DiscRefusal) in
            let clone = try images.clone(disc, into: try Self.folder(folder))
            do {
                return FrameworkDisc(
                    opened: disc, clone: clone,
                    device: try VirtualMachineConfigurationBuilder.discDevice(clone, uuid: uuid))
            } catch {
                Self.remove(clone)
                throw .unreadable(error.frameworkReason)
            }
        }.get()
    }

    private nonisolated static func work<Value: Sendable>(
        _ images: (any DiscImages)?, within limit: Duration?, late: @escaping @Sendable (Value) -> Void = { _ in },
        _ body: @escaping @Sendable (any DiscImages) throws(DiscRefusal) -> Value
    ) async -> Result<Value, DiscRefusal> {
        guard let images else { return .failure(.unreadable("this worker clones no discs")) }
        let result = await discWork(within: limit, late: late) { () throws(DiscRefusal) in try body(images) }
        return result ?? .failure(.unreadable("the Mac took too long to prepare it"))
    }

    private nonisolated static func folder(_ folder: URL?) throws(DiscRefusal) -> URL {
        guard let folder else { throw .unreadable("OSMates named no folder for its clone") }
        return folder
    }

    func uuid(of index: Int) -> UUID {
        VirtualMachineConfigurationBuilder.discUUID(of: machine, drive: index)
    }

    mutating func put(_ disc: Disc?, in index: Int) {
        if let gone = discs[index], gone.clone != disc?.clone {
            Self.remove(gone.clone)
        }
        discs[index] = disc
    }

    // At the machine's end: the clones go, and the folder stays for the next run.
    mutating func removeAll() {
        for disc in discs.values {
            Self.remove(disc.clone)
        }
        discs = [:]
    }

    nonisolated static func remove(_ clone: URL) {
        try? FileManager.default.removeItem(at: clone)
    }
}

// Made off the main queue and read only on it after, as the framework's configurations are used from one thread at a
// time.
final class FrameworkDisc: PreparedDisc, @unchecked Sendable {
    let opened: OpenedDisc
    let clone: URL
    let device: VZUSBMassStorageDeviceConfiguration

    init(opened: OpenedDisc, clone: URL, device: VZUSBMassStorageDeviceConfiguration) {
        self.opened = opened
        self.clone = clone
        self.device = device
    }

    func discard() {
        FrameworkDrives.remove(clone)
    }
}
