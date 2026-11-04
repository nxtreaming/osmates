import CryptoKit
import Foundation

// The UUIDs and serial numbers of a machine and its devices, named after its identifier so that they stay the same
// from boot to boot and move with the bundle (ADR-0039); Virtualization.framework's disc devices take theirs too
// (ADR-0152).
public struct MachineIdentity: Sendable {
    // Changing it, or how a name is spelled, changes every machine's.
    private static let namespace = UUID(
        uuid: (0x0B, 0xCB, 0x16, 0xB9, 0x48, 0x6F, 0x45, 0xF0, 0x86, 0x53, 0xC9, 0x65, 0x23, 0x21, 0xA0, 0xCC))

    public let machine: VirtualMachineID

    public init(machine: VirtualMachineID) {
        self.machine = machine
    }

    // The identifier in capitals, as `vm info` and Windows show it.
    public func uuid(of name: String) -> UUID {
        UUID(name: "\(machine.rawValue.uuidString)/\(name)", namespace: Self.namespace)
    }

    public func serial(of name: String) -> String {
        String(uuid(of: name).uuidString.filter(\.isHexDigit).prefix(12))
    }

    public func namespaceUUID(ofDisk index: Int) -> UUID {
        uuid(of: "disk/\(index)")
    }

    // The disk's NVMe subsystem NQN takes it (ADR-0057).
    public func subsystemUUID(ofDisk index: Int) -> UUID {
        uuid(of: "disk/\(index)/subsystem")
    }
}

extension UUID {
    // A name-based UUID, version 5 (RFC 9562, 5.5).
    public init(name: String, namespace: UUID) {
        var hash = Insecure.SHA1()
        hash.update(data: withUnsafeBytes(of: namespace.uuid, Array.init))
        hash.update(data: Data(name.utf8))
        var bytes = Array(hash.finalize().prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x50
        bytes[8] = bytes[8] & 0x3F | 0x80
        self = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
