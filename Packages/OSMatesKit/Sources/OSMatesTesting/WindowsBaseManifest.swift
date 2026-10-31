import CryptoKit
import Foundation
import OSMatesDomain

extension IntegrationBase.Kind {
    public static let windows = Self(
        prefix: "winbase-", system: .windows, account: WindowsBaseManifest.account, deletesUnfinished: true,
        title: "Windows")
}

extension IntegrationBase.Machine {
    public static let windows = Self(
        cpuCount: MachineTemplate.windows.defaults.cpuCount, memorySize: MachineTemplate.windows.defaults.memorySize,
        diskSize: MachineTemplate.windows.defaults.diskSize, display: MachineTemplate.windows.display,
        processor: .standard)
}

// In the base's bundle (ADR-0055).
public struct WindowsBaseManifest: Codable, Hashable, Sendable, IntegrationBaseManifest {
    public typealias Machine = IntegrationBase.Machine
    public typealias FileStamp = IntegrationBase.FileStamp
    public typealias Candidate = IntegrationBase.Candidate<Inputs>
    public typealias Choice = IntegrationBase.Choice
    public typealias Unreadable = IntegrationBase.Unreadable

    public static let kind = IntegrationBase.Kind.windows
    public static let account = "osmates"
    // The account's password expires after 42 days by default (roadmap FX-15), and Windows catches up on what a
    // machine stopped for long missed.
    public static let maximumAge: TimeInterval = 30 * 86_400

    public struct Media: Codable, Hashable, Sendable {
        public var name: String
        public var sha256: String
        // The pinned setup the ISO gives, which the answer disc holds; nil in a base made before ADR-0115, which is
        // stale for it.
        public var windows: WindowsSetup?

        public init(name: String, sha256: String, windows: WindowsSetup? = nil) {
            self.name = name
            self.sha256 = sha256
            self.windows = windows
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
    public var hardwareChanged: HardwareChange?

    public init(
        name: String, madeAt: Date, tree: String, inputs: Inputs, files: [String: FileStamp], devices: [String],
        hardwareChanged: HardwareChange? = nil
    ) {
        self.name = name
        self.madeAt = Date(timeIntervalSince1970: madeAt.timeIntervalSince1970.rounded(.down))
        self.tree = tree
        self.inputs = inputs
        self.files = files
        self.devices = devices
        self.hardwareChanged = hardwareChanged
    }

    public static func stamped(_ bundle: MachineBundle) -> [URL] {
        [bundle.rootDisk, bundle.variableStore]
    }

    public func encoded() throws -> Data {
        try IntegrationBase.encoded(self)
    }

    public static func decode(_ data: Data) throws -> WindowsBaseManifest {
        try IntegrationBase.decode(WindowsBaseManifest.self, from: data)
    }

    // "winbase-" and 7 hex digits of the inputs' fingerprint: 15 characters, Windows' most for a computer name.
    public static func name(for inputs: Inputs) -> String {
        IntegrationBase.name(kind, for: inputs)
    }

    public static func isBaseName(_ name: String) -> Bool {
        IntegrationBase.isBaseName(name, kind: kind)
    }

    // The variable store a creation writes, with a fixed date for the Secure Boot variables' timestamps.
    public static func variableStoreDigest(template: Data) throws -> String {
        var store = try FirmwareVariableStore(image: template)
        store.enrollSecureBoot(at: Date(timeIntervalSince1970: 0))
        store.bootNext(WindowsInstallation.setup, number: WindowsInstallation.setupOption)
        return IntegrationBase.hex(SHA256.hash(data: try store.image()))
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

        // The computer name is the machine's, so a placeholder stands for every base's. The setup is the pinned one
        // the ISO gives, the same on any Mac (ADR-0115).
        public init(password: String, scale: Int, windows: WindowsSetup) {
            answerFile = WindowsAnswerFile(
                computerName: "WINBASE", user: WindowsBaseManifest.account, password: password, scale: scale,
                setup: windows)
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
                "setup option \(String(format: "%04X", setupOption)): \(IntegrationBase.hex(setup.loadOption))")
            return lines.joined(separator: "\n")
        }

        public var digest: String {
            IntegrationBase.hex(SHA256.hash(data: Data(text.utf8)))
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
        reasons += IntegrationBase.differences(observed.machine, current.machine)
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
            reasons.append("it was made \(days) days ago, on \(IntegrationBase.day(madeAt)), and lasts 30")
        }
        if let change = hardwareChanged {
            reasons.append(
                "a run at \(change.tree) on \(IntegrationBase.day(change.seenAt)) saw other devices: "
                    + change.lines.joined(separator: ", "))
        }
        return reasons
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

    public static func choice(for inputs: Inputs, among candidates: [Candidate]) -> Choice {
        IntegrationBase.choice(for: inputs, among: candidates, name: name(for: inputs))
    }
}
