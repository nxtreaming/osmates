import Foundation

/// Everything a worker needs to build and start one virtual machine.
public struct VirtualMachineSpec: Codable, Hashable, Sendable, Identifiable {
    public var id: VirtualMachineID
    public var name: String
    public var cpuCount: Int
    /// Guest memory in bytes.
    public var memorySize: UInt64
    public var boot: BootMethod
    /// The file that keeps the machine's platform identity. The engine creates it the first time and reuses it,
    /// so that the guest sees the same machine on every start (ADR-0014). Without one, the identity is new each time.
    public var machineIdentifierFile: URL?
    /// Disk images, attached in this order: the first is `/dev/vda` in a Linux guest.
    public var disks: [DiskSpec]
    public var network: NetworkAttachment?
    /// The display, with a keyboard and a pointing device. Without one, the machine is reached only through its
    /// network and serial console.
    public var display: DisplaySpec?
    /// File that receives the guest's serial console output.
    public var serialConsoleLog: URL?
    /// Memory saved by a snapshot. When it is set, the machine resumes from it instead of booting (ADR-0013).
    public var savedState: URL?

    public init(
        id: VirtualMachineID = VirtualMachineID(),
        name: String,
        cpuCount: Int,
        memorySize: UInt64,
        boot: BootMethod,
        machineIdentifierFile: URL? = nil,
        disks: [DiskSpec] = [],
        network: NetworkAttachment? = nil,
        display: DisplaySpec? = nil,
        serialConsoleLog: URL? = nil,
        savedState: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.boot = boot
        self.machineIdentifierFile = machineIdentifierFile
        self.disks = disks
        self.network = network
        self.display = display
        self.serialConsoleLog = serialConsoleLog
        self.savedState = savedState
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, cpuCount, memorySize, boot, machineIdentifierFile, disks, network, display, serialConsoleLog
        case savedState
    }

    /// Decodes a spec; `disks` and `machineIdentifierFile` may be absent, as in specs written before they existed.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(VirtualMachineID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        cpuCount = try container.decode(Int.self, forKey: .cpuCount)
        memorySize = try container.decode(UInt64.self, forKey: .memorySize)
        boot = try container.decode(BootMethod.self, forKey: .boot)
        machineIdentifierFile = try container.decodeIfPresent(URL.self, forKey: .machineIdentifierFile)
        disks = try container.decodeIfPresent([DiskSpec].self, forKey: .disks) ?? []
        network = try container.decodeIfPresent(NetworkAttachment.self, forKey: .network)
        display = try container.decodeIfPresent(DisplaySpec.self, forKey: .display)
        serialConsoleLog = try container.decodeIfPresent(URL.self, forKey: .serialConsoleLog)
        savedState = try container.decodeIfPresent(URL.self, forKey: .savedState)
    }

    /// Checks what can be checked without the virtualization framework. The framework validates the
    /// resulting configuration again against the host's limits.
    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw VirtualMachineSpecError.emptyName }
        guard cpuCount >= 1 else { throw VirtualMachineSpecError.invalidCPUCount(cpuCount) }
        guard memorySize >= Self.minimumMemorySize else {
            throw VirtualMachineSpecError.insufficientMemory(memorySize)
        }
        if case .uefi = boot, disks.isEmpty {
            throw VirtualMachineSpecError.noBootDisk
        }
        if case .vmnet(let network, _, _) = network {
            do {
                try network.validate()
            } catch let error as NetworkSpecError {
                throw VirtualMachineSpecError.invalidNetwork(error)
            }
        }
        do {
            try display?.validate()
        } catch let error as DisplayError {
            throw VirtualMachineSpecError.invalidDisplay(error)
        }
    }

    public static let minimumMemorySize: UInt64 = 128 * 1024 * 1024
}

public enum BootMethod: Hashable, Sendable {
    /// Boots a Linux kernel image directly, without firmware.
    case linuxKernel(LinuxKernelBoot)
    /// Boots UEFI firmware, which starts the operating system on the machine's disks.
    case uefi(UEFIBoot)
}

/// Encoded as an object with exactly one key naming the method, such as `{"linuxKernel": {...}}`. An unknown
/// method is an error rather than being ignored.
extension BootMethod: Codable {
    private struct MethodKey: CodingKey {
        static let linuxKernel = MethodKey(stringValue: "linuxKernel")
        static let uefi = MethodKey(stringValue: "uefi")

        var stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: MethodKey.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: container.codingPath, debugDescription: "Expected one boot method.")
            )
        }
        switch key.stringValue {
        case MethodKey.linuxKernel.stringValue:
            self = .linuxKernel(try container.decode(LinuxKernelBoot.self, forKey: key))
        case MethodKey.uefi.stringValue:
            self = .uefi(try container.decode(UEFIBoot.self, forKey: key))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: container,
                debugDescription: "\"\(key.stringValue)\" is not a supported boot method."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: MethodKey.self)
        switch self {
        case .linuxKernel(let boot):
            try container.encode(boot, forKey: .linuxKernel)
        case .uefi(let boot):
            try container.encode(boot, forKey: .uefi)
        }
    }
}

public struct LinuxKernelBoot: Codable, Hashable, Sendable {
    /// An uncompressed ARM64 Linux kernel image.
    public var kernel: URL
    public var initialRamdisk: URL?
    public var commandLine: String

    public init(kernel: URL, initialRamdisk: URL? = nil, commandLine: String) {
        self.kernel = kernel
        self.initialRamdisk = initialRamdisk
        self.commandLine = commandLine
    }
}

public struct UEFIBoot: Codable, Hashable, Sendable {
    /// The firmware's variable store, which keeps its boot entries. The engine creates it the first time.
    public var variableStore: URL

    public init(variableStore: URL) {
        self.variableStore = variableStore
    }
}

/// A disk image attached as a virtio block device.
public struct DiskSpec: Codable, Hashable, Sendable {
    /// A RAW or ASIF disk image.
    public var image: URL
    public var readOnly: Bool

    public init(image: URL, readOnly: Bool = false) {
        self.image = image
        self.readOnly = readOnly
    }
}

public enum NetworkAttachment: Codable, Hashable, Sendable {
    /// The framework's built-in NAT; the VM cannot be reached from the host by a stable address.
    case nat(macAddress: MACAddress)
    /// A vmnet network described by `network`, owned by the process `ownership` names.
    case vmnet(network: NetworkSpec, ownership: NetworkOwnership, macAddress: MACAddress)

    public var macAddress: MACAddress {
        switch self {
        case .nat(let macAddress), .vmnet(_, _, let macAddress):
            macAddress
        }
    }
}

/// Which process creates and keeps a vmnet network alive.
public enum NetworkOwnership: String, Codable, Sendable {
    /// `osmatesd` owns the network, so several VMs share it and it outlives any one of them.
    case daemon
    /// The VM's own worker owns the network; it ends with the VM.
    case worker
}

public enum VirtualMachineSpecError: Error, Equatable, Sendable {
    case emptyName
    case invalidCPUCount(Int)
    case insufficientMemory(UInt64)
    case invalidNetwork(NetworkSpecError)
    case invalidDisplay(DisplayError)
    case noBootDisk
}

extension VirtualMachineSpecError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .emptyName:
            "The virtual machine needs a name."
        case .invalidCPUCount(let count):
            "\(count) is not a valid number of CPUs."
        case .insufficientMemory(let size):
            "\(size) bytes of memory is less than the minimum of \(VirtualMachineSpec.minimumMemorySize)."
        case .invalidNetwork(let error):
            error.description
        case .invalidDisplay(let error):
            error.description
        case .noBootDisk:
            "A machine that boots with UEFI needs a disk to boot from."
        }
    }
}
