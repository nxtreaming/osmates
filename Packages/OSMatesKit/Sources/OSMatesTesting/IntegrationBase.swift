import CryptoKit
import Foundation
import OSMatesDomain

// What the Windows and macOS suites' bases share (ADR-0055, ADR-0112).
public enum IntegrationBase {
    // In the base's bundle, which `vm clone` does not copy and `vm delete` removes. A bundle holds one system.
    public static let fileName = "integration-base.json"

    public struct Kind: Hashable, Sendable {
        public var prefix: String
        public var system: GuestOperatingSystem
        // Every base's account, or nil when it is the Mac user's, as a person's machine's is.
        public var account: String?
        // False when a machine named like a base without a manifest may be a person's.
        public var deletesUnfinished: Bool
        public var title: String

        public init(
            prefix: String, system: GuestOperatingSystem, account: String?, deletesUnfinished: Bool, title: String
        ) {
            self.prefix = prefix
            self.system = system
            self.account = account
            self.deletesUnfinished = deletesUnfinished
            self.title = title
        }

        public var target: String { "make \(title.lowercased())-base" }
    }

    public static func isBaseName(_ name: String, kind: Kind) -> Bool {
        let fingerprint = name.dropFirst(kind.prefix.count)
        return name.hasPrefix(kind.prefix) && fingerprint.count == 7
            && fingerprint.allSatisfy { "0123456789abcdef".contains($0) }
    }

    public static func name(_ kind: Kind, for inputs: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(inputs)) ?? Data()
        return kind.prefix + hex(SHA256.hash(data: data)).prefix(7)
    }

    // Whole seconds, as the manifest keeps them.
    public struct FileStamp: Codable, Hashable, Sendable {
        public var size: UInt64
        public var modified: Date

        public init(size: UInt64, modified: Date) {
            self.size = size
            self.modified = Date(timeIntervalSince1970: modified.timeIntervalSince1970.rounded(.down))
        }
    }

    // A template's defaults, or what a machine's config.json has of them.
    public struct Machine: Codable, Hashable, Sendable {
        public var cpuCount: Int
        public var memorySize: UInt64
        public var diskSize: UInt64
        public var display: DisplaySpec?
        // Nil on Virtualization.framework, and in a Windows base from before ADR-0096, which is stale.
        public var processor: ProcessorModel?

        public init(
            cpuCount: Int, memorySize: UInt64, diskSize: UInt64, display: DisplaySpec?, processor: ProcessorModel?
        ) {
            self.cpuCount = cpuCount
            self.memorySize = memorySize
            self.diskSize = diskSize
            self.display = display
            self.processor = processor
        }

        public init(_ configuration: some ConfiguredMachine) {
            self.init(
                cpuCount: configuration.cpuCount, memorySize: configuration.memorySize,
                diskSize: configuration.diskSize, display: configuration.display, processor: configuration.processor)
        }
    }

    public static func differences(_ machine: Machine, _ current: Machine) -> [String] {
        let gibibytes = { (bytes: UInt64) in "\(bytes >> 30) GiB" }
        let display = { (display: DisplaySpec?) in
            display.map { "\($0.width) x \($0.height) at scale \($0.scale)" } ?? "none"
        }
        var reasons: [String] = []
        if machine.cpuCount != current.cpuCount {
            reasons.append("it has \(machine.cpuCount) CPUs, a new machine gets \(current.cpuCount)")
        }
        if machine.memorySize != current.memorySize {
            reasons.append(
                "it has \(gibibytes(machine.memorySize)) of memory, a new machine gets "
                    + gibibytes(current.memorySize))
        }
        if machine.diskSize != current.diskSize {
            reasons.append(
                "its disk is \(gibibytes(machine.diskSize)), a new machine gets \(gibibytes(current.diskSize))")
        }
        if machine.display != current.display {
            reasons.append(
                "its display is \(display(machine.display)), a new machine gets \(display(current.display))")
        }
        if machine.processor != current.processor {
            reasons.append(
                "its processor is \(processor(machine.processor)), a new machine gets \(processor(current.processor))")
        }
        return reasons
    }

    private static func processor(_ processor: ProcessorModel?) -> String {
        processor.map {
            "\($0.name) by \($0.manufacturer), \($0.clockSpeed) MHz, ID \(String(format: "%08X", $0.midr))"
        } ?? "none"
    }

    public struct LibraryMachine: Hashable, Sendable {
        public var id: String
        public var name: String
        public var system: GuestOperatingSystem
        public var user: String
        public var origin: String?
        public var isRunning: Bool
        public var hasManifest: Bool

        public init(
            id: String, name: String, system: GuestOperatingSystem, user: String, origin: String? = nil,
            isRunning: Bool = false, hasManifest: Bool = true
        ) {
            self.id = id
            self.name = name
            self.system = system
            self.user = user
            self.origin = origin
            self.isRunning = isRunning
            self.hasManifest = hasManifest
        }

        public init(_ listed: ListedMachine, hasManifest: Bool) {
            self.init(
                id: listed.id.description, name: listed.status.name,
                system: listed.configuration?.operatingSystem ?? .linux,
                user: listed.configuration?.account.user ?? "",
                origin: listed.configuration?.origin?.machine.description,
                isRunning: !listed.status.state.isFinal, hasManifest: hasManifest)
        }

        // A machine such as windev, or a person's macOS machine, has a name of its own.
        public func isBaseLike(_ kind: Kind) -> Bool {
            IntegrationBase.isBaseName(name, kind: kind) && system == kind.system && origin == nil
                && (kind.account == nil || user == kind.account)
        }

        public func isBase(_ kind: Kind) -> Bool { isBaseLike(kind) && hasManifest }
        public func isUnfinishedBase(_ kind: Kind) -> Bool { isBaseLike(kind) && !hasManifest }
    }

    public struct Candidate<Inputs: Hashable & Sendable>: Hashable, Sendable {
        public var name: String
        // Nil when its manifest is missing or unreadable.
        public var inputs: Inputs?
        public var reasons: [String]
        public var isRunning: Bool
        public var runningClones: [String]

        public init(
            name: String, inputs: Inputs?, reasons: [String], isRunning: Bool = false, runningClones: [String] = []
        ) {
            self.name = name
            self.inputs = inputs
            self.reasons = reasons
            self.isRunning = isRunning
            self.runningClones = runningClones
        }
    }

    public enum Choice: Hashable, Sendable {
        case reuse(String)
        // The base of that name goes first when `replacing`.
        case make(String, replacing: Bool)
        // Deleting a base under a running clone has APFS free its blocks under the clone's writes (ADR-0053).
        case refuse(String, running: String)
    }

    public static func choice<Inputs>(for inputs: Inputs, among candidates: [Candidate<Inputs>], name: String)
        -> Choice
    {
        if let match = candidates.first(where: { $0.inputs == inputs && $0.reasons.isEmpty && !$0.isRunning }) {
            return .reuse(match.name)
        }
        guard let existing = candidates.first(where: { $0.name == name }) else {
            return .make(name, replacing: false)
        }
        if existing.isRunning {
            return .refuse(name, running: name)
        }
        if let clone = existing.runningClones.first {
            return .refuse(name, running: clone)
        }
        return .make(name, replacing: true)
    }

    public struct Retention: Hashable, Sendable {
        public var kept: [String]
        public var deleted: [String]
        // Kept, and printed: named like a base, without a manifest, of a kind that may be a person's.
        public var withoutManifest: [String]
    }

    // A running base or one with a running clone stays: APFS frees a deleted file's blocks slowly (ADR-0053).
    public static func retention(of machines: [LibraryMachine], current: String, kind: Kind) -> Retention {
        let origins = Set(machines.filter(\.isRunning).compactMap(\.origin))
        var retention = Retention(kept: [], deleted: [], withoutManifest: [])
        for machine in machines where machine.isBaseLike(kind) {
            if machine.isUnfinishedBase(kind) && !kind.deletesUnfinished {
                retention.kept.append(machine.name)
                retention.withoutManifest.append(machine.name)
            } else if machine.name == current || machine.isRunning || origins.contains(machine.id) {
                retention.kept.append(machine.name)
            } else {
                retention.deleted.append(machine.name)
            }
        }
        return retention
    }

    public struct Unreadable: Error, CustomStringConvertible {
        public var reason: String

        public var description: String {
            "its \(IntegrationBase.fileName) is unreadable: \(reason)"
        }
    }

    static func encoded(_ manifest: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(manifest)
    }

    static func decode<Manifest: Decodable>(_ type: Manifest.Type, from data: Data) throws -> Manifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw Unreadable(reason: String(describing: error))
        }
    }

    static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func duration(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        switch whole {
        case ..<60: return "\(whole) s"
        case ..<3600: return "\(whole / 60) min \(whole % 60) s"
        default: return "\(whole / 3600) h \(whole % 3600 / 60) min"
        }
    }

    public static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1e9)
    }

    // After a snapshot, `unshared` counts only what the clone wrote since.
    public static func diskUse(allocated: UInt64, unshared: UInt64?) -> String {
        "disk.img holds \(gigabytes(allocated))"
            + (unshared.map { ", \(gigabytes($0)) of it shared with no other file" } ?? "")
    }

    static func day(_ date: Date) -> String {
        formatted(date, "yyyy-MM-dd")
    }

    static func minute(_ date: Date) -> String {
        formatted(date, "yyyy-MM-dd HH:mm 'UTC'")
    }

    private static func formatted(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}

// The manifest a base's bundle holds, which the suite reads, stamps and retains the bases of its kind by.
public protocol IntegrationBaseManifest: Sendable {
    static var kind: IntegrationBase.Kind { get }
    var name: String { get }
    var files: [String: IntegrationBase.FileStamp] { get }
    // What a start writes: a base that keeps their stamps was never started.
    static func stamped(_ bundle: MachineBundle) -> [URL]
    static func decode(_ data: Data) throws -> Self
    func encoded() throws -> Data
}
