import CryptoKit
import Foundation
import OSMatesDomain

// In the base's bundle, which `vm clone` does not copy and `vm delete` removes (ADR-0055).
public struct WindowsBaseManifest: Codable, Hashable, Sendable {
    public static let fileName = "integration-base.json"
    public static let account = "osmates"
    // The account's password expires after 42 days by default (roadmap FX-15), and Windows catches up on what a
    // machine stopped for long missed.
    public static let maximumAge: TimeInterval = 30 * 86_400

    public struct Media: Codable, Hashable, Sendable {
        public var name: String
        public var sha256: String

        public init(name: String, sha256: String) {
            self.name = name
            self.sha256 = sha256
        }
    }

    public struct Firmware: Codable, Hashable, Sendable {
        public var version: String
        public var sha256: String

        public init(version: String, sha256: String) {
            self.version = version
            self.sha256 = sha256
        }
    }

    public struct Machine: Codable, Hashable, Sendable {
        public var cpuCount: Int
        public var memorySize: UInt64
        public var diskSize: UInt64
        public var display: DisplaySpec?
        // A base from before ADR-0096 has none, and is stale.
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

        public init(_ configuration: MachineConfiguration) {
            self.init(
                cpuCount: configuration.cpuCount, memorySize: configuration.memorySize,
                diskSize: configuration.diskSize, display: configuration.display, processor: configuration.processor)
        }

        public static let windows = Machine(
            cpuCount: MachineTemplate.windows.defaults.cpuCount,
            memorySize: MachineTemplate.windows.defaults.memorySize,
            diskSize: MachineTemplate.windows.defaults.diskSize, display: MachineTemplate.windows.display,
            processor: .standard)
    }

    public struct Inputs: Codable, Hashable, Sendable {
        public var iso: Media
        public var firmware: Firmware
        // The variable store a creation writes before Setup's first boot.
        public var variableStore: String
        public var answerDisc: String
        public var machine: Machine

        public init(iso: Media, firmware: Firmware, variableStore: String, answerDisc: String, machine: Machine) {
            self.iso = iso
            self.firmware = firmware
            self.variableStore = variableStore
            self.answerDisc = answerDisc
            self.machine = machine
        }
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

    public struct HardwareChange: Codable, Hashable, Sendable {
        public var seenAt: Date
        public var tree: String
        public var lines: [String]

        public init(seenAt: Date, tree: String, lines: [String]) {
            self.seenAt = Date(timeIntervalSince1970: seenAt.timeIntervalSince1970.rounded(.down))
            self.tree = tree
            self.lines = lines
        }
    }

    public var name: String
    public var madeAt: Date
    // `git rev-parse --short HEAD`, with "+" when the tree had changes.
    public var tree: String
    public var inputs: Inputs
    public var files: [String: FileStamp]
    public var devices: [String]
    public var usedAt: Date?
    public var hardwareChanged: HardwareChange?

    public init(
        name: String, madeAt: Date, tree: String, inputs: Inputs, files: [String: FileStamp], devices: [String],
        usedAt: Date? = nil, hardwareChanged: HardwareChange? = nil
    ) {
        self.name = name
        self.madeAt = Date(timeIntervalSince1970: madeAt.timeIntervalSince1970.rounded(.down))
        self.tree = tree
        self.inputs = inputs
        self.files = files
        self.devices = devices
        self.usedAt = usedAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
        self.hardwareChanged = hardwareChanged
    }

    public struct Unreadable: Error, CustomStringConvertible {
        public var reason: String

        public var description: String {
            "its \(WindowsBaseManifest.fileName) is unreadable: \(reason)"
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> WindowsBaseManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(WindowsBaseManifest.self, from: data)
        } catch {
            throw Unreadable(reason: String(describing: error))
        }
    }

    // "winbase-" and 7 hex digits of the inputs' fingerprint: 15 characters, Windows' most for a computer name.
    public static func name(for inputs: Inputs) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(inputs)) ?? Data()
        return "winbase-" + hex(SHA256.hash(data: data)).prefix(7)
    }

    public static func isBaseName(_ name: String) -> Bool {
        name.wholeMatch(of: /winbase-[0-9a-f]{7}/) != nil
    }

    // The variable store a creation writes, with a fixed date for the Secure Boot variables' timestamps.
    public static func variableStoreDigest(template: Data) throws -> String {
        var store = try FirmwareVariableStore(image: template)
        store.enrollSecureBoot(at: Date(timeIntervalSince1970: 0))
        store.bootNext(WindowsInstallation.setup, number: WindowsInstallation.setupOption)
        return hex(SHA256.hash(data: try store.image()))
    }

    // What the answer disc holds besides the media's files and the agent, which updates itself (ADR-0040).
    public struct AnswerDisc: Hashable, Sendable {
        public var answerFile: WindowsAnswerFile
        public var drivers: [WindowsDriver]
        public var installers: [WindowsInstaller]
        public var setupFiles: [String]
        public var setupBootImage: String
        public var setup: UEFIBootOption
        public var setupOption: UInt16

        // The computer name is the machine's, so a placeholder stands for every base's.
        public init(password: String, scale: Int) {
            answerFile = WindowsAnswerFile(
                computerName: "WINBASE", user: WindowsBaseManifest.account, password: password, scale: scale)
            drivers = WindowsDriver.all
            installers = [WindowsInstaller.winFsp]
            setupFiles = WindowsInstallation.setupFiles
            setupBootImage = WindowsInstallation.setupBootImage
            setup = WindowsInstallation.setup
            setupOption = WindowsInstallation.setupOption
        }

        public var text: String {
            let files = { (files: [String: String]) in
                files.sorted { $0.key < $1.key }.map { "  \($0.key) \($0.value)" }
            }
            var lines = ["answer file:", answerFile.text]
            for driver in drivers {
                lines.append("driver \(driver.folder) \(driver.setupFile)")
                lines += files(driver.files)
            }
            for installer in installers {
                lines.append("installer \(installer.folder) \(installer.installer)")
                lines += files(installer.files)
            }
            lines.append("setup files: \(setupFiles.joined(separator: ", "))")
            lines.append("setup boot image: \(setupBootImage)")
            lines.append(
                "setup option \(String(format: "%04X", setupOption)): \(WindowsBaseManifest.hex(setup.loadOption))")
            return lines.joined(separator: "\n")
        }

        public var digest: String {
            WindowsBaseManifest.hex(SHA256.hash(data: Data(text.utf8)))
        }
    }

    public struct Observed: Hashable, Sendable {
        public var isListed: Bool
        // The SHA-256 of its firmware.fd.
        public var firmwareCode: String
        public var machine: Machine
        public var files: [String: FileStamp]
        public var snapshots: [String]

        public init(
            isListed: Bool, firmwareCode: String, machine: Machine, files: [String: FileStamp], snapshots: [String]
        ) {
            self.isListed = isListed
            self.firmwareCode = firmwareCode
            self.machine = machine
            self.files = files
            self.snapshots = snapshots
        }
    }

    public func staleness(against current: Inputs, observed: Observed, now: Date) -> [String] {
        let short = { (digest: String) in "sha256 \(digest.prefix(8))" }
        var reasons: [String] = []
        if inputs.iso != current.iso {
            reasons.append(
                "it was installed from \(inputs.iso.name) (\(short(inputs.iso.sha256))), this run's ISO is "
                    + "\(current.iso.name) (\(short(current.iso.sha256)))")
        }
        if inputs.firmware != current.firmware {
            reasons.append(
                "the firmware is \(inputs.firmware.version) (\(short(inputs.firmware.sha256))), a new machine gets "
                    + "\(current.firmware.version) (\(short(current.firmware.sha256)))")
        }
        if observed.firmwareCode != inputs.firmware.sha256 {
            reasons.append("its firmware.fd (\(short(observed.firmwareCode))) changed since it was made")
        }
        if inputs.variableStore != current.variableStore {
            reasons.append(
                "the initial variable store differs (\(short(inputs.variableStore)), this tree's "
                    + "\(short(current.variableStore)))")
        }
        if inputs.answerDisc != current.answerDisc {
            reasons.append(
                "the answer disc differs (\(short(inputs.answerDisc)), this tree's \(short(current.answerDisc)))")
        }
        reasons += Self.differences(observed.machine, current.machine)
        if observed.machine != inputs.machine {
            reasons.append("its config.json changed since it was made")
        }
        if !observed.isListed {
            reasons.append("the tree cannot read \(name)'s bundle: a format changed")
        }
        if observed.files != files {
            reasons.append("\(name) was started, written or compacted since it was made")
        }
        if !observed.snapshots.isEmpty {
            reasons.append("it has snapshots: \(observed.snapshots.joined(separator: ", "))")
        }
        if now.timeIntervalSince(madeAt) > Self.maximumAge {
            let days = Int(now.timeIntervalSince(madeAt) / 86_400)
            reasons.append("it was made \(days) days ago, on \(WindowsSuitePlan.day(madeAt)), and lasts 30")
        }
        if let change = hardwareChanged {
            reasons.append(
                "a run at \(change.tree) on \(WindowsSuitePlan.day(change.seenAt)) saw other devices: "
                    + change.lines.joined(separator: ", "))
        }
        return reasons
    }

    static func differences(_ machine: Machine, _ current: Machine) -> [String] {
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

    public static func staleLine(_ name: String, _ reasons: [String]) -> String {
        "\(name) is stale for this tree: \(reasons.joined(separator: "; ")). Run make windows-base."
    }

    // What Windows lists that differs: "+" for a line only `seen` has, "-" for one only `base` has, as often as it
    // is missing.
    public static func deviceDifference(_ base: [String], _ seen: [String]) -> [String] {
        var counts: [String: Int] = [:]
        for line in base {
            counts[line, default: 0] -= 1
        }
        for line in seen {
            counts[line, default: 0] += 1
        }
        return counts.sorted { $0.key < $1.key }.flatMap { line, count in
            Array(repeating: (count > 0 ? "+" : "-") + line, count: abs(count))
        }
    }

    public struct LibraryMachine: Hashable, Sendable {
        public var id: String
        public var name: String
        public var system: GuestOperatingSystem
        public var user: String
        // The identifier of the machine it was cloned from.
        public var origin: String?
        public var isRunning: Bool
        public var hasManifest: Bool

        public init(
            id: String, name: String, system: GuestOperatingSystem = .windows,
            user: String = WindowsBaseManifest.account,
            origin: String? = nil, isRunning: Bool = false, hasManifest: Bool = true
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

        // A machine such as windev has none of these.
        var isBaseLike: Bool {
            WindowsBaseManifest.isBaseName(name) && system == .windows && origin == nil && user == account
        }

        public var isBase: Bool { isBaseLike && hasManifest }
        public var isUnfinishedBase: Bool { isBaseLike && !hasManifest }
    }

    public struct Candidate: Hashable, Sendable {
        public var name: String
        // Nil when its manifest is unreadable.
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
        // `running` is the base or a clone of it: the suite never stops either, and deleting the base would have APFS
        // free its blocks under a running clone's writes (ADR-0053).
        case refuse(String, running: String)
    }

    public static func choice(for inputs: Inputs, among candidates: [Candidate]) -> Choice {
        if let match = candidates.first(where: { $0.inputs == inputs && $0.reasons.isEmpty && !$0.isRunning }) {
            return .reuse(match.name)
        }
        let name = name(for: inputs)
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
    }

    // One base stays, the current one. A base that runs, or whose clone runs, stays too: APFS frees a deleted file's
    // blocks for tens of seconds, which slows a running machine's syncs (ADR-0053). Unfinished bases go.
    public static func retention(of machines: [LibraryMachine], current: String) -> Retention {
        let origins = Set(machines.filter(\.isRunning).compactMap(\.origin))
        var retention = Retention(kept: [], deleted: [])
        for machine in machines where machine.isBase || machine.isUnfinishedBase {
            if machine.name == current || machine.isRunning || origins.contains(machine.id) {
                retention.kept.append(machine.name)
            } else {
                retention.deleted.append(machine.name)
            }
        }
        return retention
    }

    static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
