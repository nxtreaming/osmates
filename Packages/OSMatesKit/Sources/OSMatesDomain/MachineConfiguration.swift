import Foundation

/// The persisted definition of a machine in the library: the `config.json` of its bundle (ADR-0014).
public struct MachineConfiguration: Codable, Hashable, Sendable, Identifiable {
    /// The version this OSMates writes. A new version adds a migration step to `decode(_:)`.
    public static let currentVersion = 1

    public var version: Int
    public var id: VirtualMachineID
    /// The name clients use to refer to the machine, and the guest's host name.
    public var name: String
    public var cpuCount: Int
    /// Guest memory in bytes.
    public var memorySize: UInt64
    /// The size of the root disk in bytes.
    public var diskSize: UInt64
    public var network: NetworkAttachment?
    public var display: DisplaySpec?
    /// The image the root disk was made from.
    public var source: ImageSource?
    public var createdAt: Date

    public init(
        id: VirtualMachineID = VirtualMachineID(),
        name: String,
        cpuCount: Int,
        memorySize: UInt64,
        diskSize: UInt64,
        network: NetworkAttachment?,
        display: DisplaySpec? = nil,
        source: ImageSource? = nil,
        createdAt: Date = .now
    ) {
        version = Self.currentVersion
        self.id = id
        self.name = name
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskSize = diskSize
        self.network = network
        self.display = display
        self.source = source
        // config.json keeps whole seconds.
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
    }

    /// The spec a worker runs this machine from, with the files of `bundle`.
    public func spec(in bundle: MachineBundle) -> VirtualMachineSpec {
        VirtualMachineSpec(
            id: id,
            name: name,
            cpuCount: cpuCount,
            memorySize: memorySize,
            boot: .uefi(UEFIBoot(variableStore: bundle.variableStore)),
            machineIdentifierFile: bundle.machineIdentifier,
            disks: [DiskSpec(image: bundle.rootDisk), DiskSpec(image: bundle.seed, readOnly: true)],
            network: network,
            display: display,
            serialConsoleLog: bundle.serialLog
        )
    }

    public func validate() throws {
        try MachineName.validate(name)
        try spec(in: MachineBundle(library: URL(filePath: "/"), id: id)).validate()
        guard diskSize >= Self.minimumDiskSize, diskSize % 512 == 0 else {
            throw MachineConfigurationError.invalidDiskSize(diskSize)
        }
    }

    /// The smallest root disk: enough for a minimal cloud image.
    public static let minimumDiskSize: UInt64 = 4 << 30

    /// Reads a `config.json`, refusing versions newer than this OSMates writes.
    public static func decode(_ data: Data) throws -> MachineConfiguration {
        struct Header: Decodable { var version: Int }
        let version: Int
        do {
            version = try JSONDecoder().decode(Header.self, from: data).version
        } catch {
            throw MachineConfigurationError.unreadable(String(describing: error))
        }
        guard version <= currentVersion else { throw MachineConfigurationError.newerVersion(version) }
        guard version >= 1 else { throw MachineConfigurationError.unreadable("version \(version)") }
        // Migrations from older versions run here, oldest first.
        do {
            return try decoder.decode(MachineConfiguration.self, from: data)
        } catch {
            throw MachineConfigurationError.unreadable(String(describing: error))
        }
    }

    /// The `config.json` representation: sorted keys and ISO 8601 dates, so that changes diff cleanly.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Where a machine's root disk came from.
public struct ImageSource: Codable, Hashable, Sendable {
    /// The catalog identifier of the image, such as `debian-13`.
    public var image: String
    /// The digest of the downloaded file, such as `sha512:…`.
    public var digest: String

    public init(image: String, digest: String) {
        self.image = image
        self.digest = digest
    }
}

/// The files of a machine bundle in the library (ADR-0014).
public struct MachineBundle: Hashable, Sendable {
    public static let pathExtension = "osmate"

    public let url: URL

    public init(library: URL, id: VirtualMachineID) {
        url = library.appending(path: "\(id).\(Self.pathExtension)", directoryHint: .isDirectory)
    }

    /// The bundle at `url`, for example while it is assembled under another name.
    public init(url: URL) {
        self.url = url
    }

    public var configuration: URL { url.appending(path: "config.json") }
    public var machineIdentifier: URL { url.appending(path: "machine-identifier.bin") }
    public var variableStore: URL { url.appending(path: "nvram.bin") }
    public var rootDisk: URL { url.appending(path: "disk.img") }
    public var seed: URL { url.appending(path: "cidata.iso") }
    public var serialLog: URL { url.appending(path: "serial.log") }
}

/// Machine names double as guest host names, so they follow the rules for a DNS label (RFC 1123).
public enum MachineName {
    public static func validate(_ name: String) throws {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        guard (1...63).contains(name.count), name.allSatisfy(allowed.contains), name.first != "-", name.last != "-"
        else { throw MachineConfigurationError.invalidName(name) }
    }
}

public enum MachineConfigurationError: Error, Equatable, Sendable {
    case invalidName(String)
    case invalidUser(String)
    case invalidDiskSize(UInt64)
    case newerVersion(Int)
    case unreadable(String)
}

extension MachineConfigurationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidName(let name):
            "\"\(name)\" is not a valid machine name: use 1 to 63 lowercase letters, digits and hyphens, "
                + "not starting or ending with a hyphen."
        case .invalidUser(let name):
            "\"\(name)\" is not a valid account name: start with a lowercase letter or underscore, then use up to "
                + "31 lowercase letters, digits, underscores and hyphens."
        case .invalidDiskSize(let size):
            "\(size) bytes is not a valid disk size: use at least \(MachineConfiguration.minimumDiskSize) bytes, "
                + "in whole 512-byte blocks."
        case .newerVersion(let version):
            "The machine was made by a newer OSMates (configuration version \(version)). Update OSMates to use it."
        case .unreadable(let reason):
            "The machine's configuration cannot be read: \(reason)"
        }
    }
}
