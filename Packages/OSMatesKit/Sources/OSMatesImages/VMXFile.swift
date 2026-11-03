import Foundation
import OSMatesDomain

// A VMX file's `key = "value"` lines, read for the identity, the resources, the disks and which state is current
// (ADR-0117), and the first network card's MAC address (ADR-0147 point 2). Keys compare without case and values decode
// their |XX escapes. A partly encrypted file gives only its plaintext keys: `encryption.data` has no public format and
// is never decrypted.
struct VMXFile: Equatable {
    struct Disk: Equatable {
        var controller: ImportController
        var bus: Int
        var unit: Int
        var file: String
    }

    static let largestFile = 1 << 20
    static let mostLines = 20_000

    var displayName: String?
    var systemUUID: UUID?
    var cpuCount: Int?
    // Bytes, from memsize's MiB.
    var memorySize: UInt64?
    // Disks in bus and unit order.
    var disks: [Disk]
    var checkpointState: String?
    var hasTPM: Bool
    var isEncrypted: Bool
    // Whether any device key was read, which a fully encrypted device list lacks.
    var namesDevices: Bool
    // ethernet0.address, a static one, else ethernet0.generatedAddress; a multicast address is none.
    var macAddress: MACAddress?

    init(_ data: Data) throws(ImportProblem) {
        guard data.count <= Self.largestFile else { throw .malformed(.vmxFile) }
        var values: [String: String] = [:]
        var lines = 0
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            lines += 1
            guard lines <= Self.mostLines else { throw .malformed(.vmxFile) }
            let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.hasPrefix("#"), !text.hasPrefix(".") else { continue }
            guard let equals = text.firstIndex(of: "=") else { continue }
            let key = text[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let raw = text[text.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            values[key] = Self.decoded(raw)
        }
        displayName = values["displayname"].flatMap { $0.isEmpty ? nil : $0 }
        if let uuid = values["uuid.bios"] {
            guard let bytes = Self.uuidBytes(uuid) else { throw .malformed(.vmxFile) }
            systemUUID = UUID(mixedEndianBytes: bytes).flatMap { $0.isUsableSystemUUID ? $0 : nil }
        }
        cpuCount = values["numvcpus"].flatMap { $0.isASCIIDigits() ? Int($0) : nil }
            .flatMap { (1...1024).contains($0) ? $0 : nil }
        memorySize = values["memsize"].flatMap { $0.isASCIIDigits() ? UInt64($0) : nil }.flatMap {
            (1...(64 << 20)).contains($0) ? $0 << 20 : nil
        }
        checkpointState = values["checkpoint.vmstate"].flatMap { $0.isEmpty ? nil : $0 }
        hasTPM = values["vtpm.present"]?.lowercased() == "true"
        macAddress = [values["ethernet0.address"], values["ethernet0.generatedaddress"]].lazy
            .compactMap { $0.flatMap(MACAddress.init) }.first { !$0.isMulticast }
        isEncrypted = values["encryption.keysafe"] != nil || values["encryption.data"] != nil
        var disks: [Disk] = []
        var namesDevices = false
        for (key, file) in values where key.hasSuffix(".filename") {
            let device = String(key.dropLast(".filename".count))
            guard let (controller, bus, unit) = Self.device(device) else { continue }
            namesDevices = true
            guard values["\(device).present"]?.lowercased() == "true" else { continue }
            let type = values["\(device).devicetype"]?.lowercased() ?? "disk"
            guard !type.contains("cdrom"), !type.contains("floppy"), type.contains("disk") || type == "file" else {
                continue
            }
            guard !file.isEmpty else { continue }
            disks.append(Disk(controller: controller, bus: bus, unit: unit, file: file))
        }
        let order: [ImportController] = [.nvme, .sata, .scsi, .ide]
        disks.sort {
            let left = (order.firstIndex(of: $0.controller) ?? 9, $0.bus, $0.unit)
            let right = (order.firstIndex(of: $1.controller) ?? 9, $1.bus, $1.unit)
            return left < right
        }
        self.disks = disks
        self.namesDevices = namesDevices
    }

    // `nvme0:0`, `sata0:1`, `scsi1:2`, `ide0:0`.
    private static func device(_ name: String) -> (ImportController, Int, Int)? {
        let prefixes: [(String, ImportController)] = [("nvme", .nvme), ("sata", .sata), ("scsi", .scsi), ("ide", .ide)]
        for (prefix, controller) in prefixes where name.hasPrefix(prefix) {
            let rest = name.dropFirst(prefix.count).split(separator: ":")
            guard rest.count == 2, rest.allSatisfy({ $0.isASCIIDigits() }), let bus = Int(rest[0]),
                let unit = Int(rest[1]), (0...99).contains(bus), (0...999).contains(unit)
            else { return nil }
            return (controller, bus, unit)
        }
        return nil
    }

    // "42 38 d4 b6 00 90 3e 75-94 06 b3 10 ea fa 2b 1e": 16 hex pairs, spaces between, one hyphen after the eighth.
    static func uuidBytes(_ text: String) -> [UInt8]? {
        let halves = text.split(separator: "-", omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        var bytes: [UInt8] = []
        for half in halves {
            let pairs = half.split(separator: " ", omittingEmptySubsequences: true)
            guard pairs.count == 8 else { return nil }
            for pair in pairs {
                guard pair.isASCIIHex(count: 2, allowingUppercase: true), let byte = UInt8(pair, radix: 16) else {
                    return nil
                }
                bytes.append(byte)
            }
        }
        return bytes
    }

    // A quoted value with |XX escapes, as the file writes a quote or a bar.
    static func decoded(_ raw: String) -> String {
        var value = Substring(raw)
        if value.count >= 2, value.first == "\"", value.last == "\"" {
            value = value.dropFirst().dropLast()
        }
        var result = ""
        var index = value.startIndex
        while index < value.endIndex {
            let character = value[index]
            if character == "|", let first = value.index(index, offsetBy: 1, limitedBy: value.endIndex),
                let after = value.index(index, offsetBy: 3, limitedBy: value.endIndex), first < value.endIndex,
                value[first..<after].isASCIIHex(count: 2, allowingUppercase: true),
                let byte = UInt8(value[first..<after], radix: 16)
            {
                result.unicodeScalars.append(Unicode.Scalar(byte))
                index = after
                continue
            }
            result.append(character)
            index = value.index(after: index)
        }
        return result
    }
}
