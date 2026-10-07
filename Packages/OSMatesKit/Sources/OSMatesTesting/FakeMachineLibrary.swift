import Foundation
import OSMatesApplication
import OSMatesDomain

/// A `MachineStore` that keeps bundles in memory and records what each was created from.
public actor FakeMachineStore: MachineStore {
    public private(set) var configurations: [VirtualMachineID: MachineConfiguration] = [:]
    public private(set) var seeds: [VirtualMachineID: CloudInitSeed] = [:]
    public private(set) var baseImages: [VirtualMachineID: URL] = [:]
    public var failure: (any Error)?

    public init() {}

    public func setFailure(_ error: (any Error)?) {
        failure = error
    }

    public func machines() async throws -> [MachineConfiguration] {
        configurations.values.sorted { $0.name < $1.name }
    }

    public func create(_ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: CloudInitSeed)
        async throws -> MachineBundle
    {
        if let failure { throw failure }
        configurations[configuration.id] = configuration
        seeds[configuration.id] = seed
        baseImages[configuration.id] = baseImage
        return bundle(for: configuration.id)
    }

    public func delete(_ id: VirtualMachineID) async throws {
        if let failure { throw failure }
        configurations[id] = nil
    }

    public nonisolated func bundle(for id: VirtualMachineID) -> MachineBundle {
        MachineBundle(library: URL(filePath: "/fake/Machines", directoryHint: .isDirectory), id: id)
    }
}

/// An `ImageProvider` that answers at once, or after `release()` when it is told to wait.
public actor FakeImageProvider: ImageProvider {
    public private(set) var requests: [String] = []
    public var failure: (any Error)?
    private var waiting = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func setFailure(_ error: (any Error)?) {
        failure = error
    }

    /// Makes later requests wait until `release()`, like a long download.
    public func holdRequests() {
        waiting = true
    }

    public func release() {
        waiting = false
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    public func baseImage(of image: GuestImage) async throws -> BaseImage {
        requests.append(image.id)
        if waiting {
            await withCheckedContinuation { waiters.append($0) }
        }
        if let failure { throw failure }
        return BaseImage(
            url: URL(filePath: "/fake/Images/\(image.id).img"),
            digest: FileDigest(algorithm: image.digestAlgorithm, hex: "ab"))
    }
}

public struct FakeHostResolvers: HostResolvers {
    public var servers: [IPv4Address]

    public init(_ servers: [IPv4Address] = []) {
        self.servers = servers
    }

    public func nameservers() -> [IPv4Address] {
        servers
    }
}

extension MachineLibrary {
    /// A library on fakes.
    public static func fake(
        store: FakeMachineStore = FakeMachineStore(),
        images: FakeImageProvider = FakeImageProvider(),
        resolvers: FakeHostResolvers = FakeHostResolvers(),
        defaultUser: String = "dat"
    ) -> MachineLibrary {
        MachineLibrary(store: store, images: images, resolvers: resolvers, defaultUser: defaultUser)
    }
}
