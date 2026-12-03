import CryptoKit
import Foundation
import OSMatesDomain

extension IntegrationBase.Kind {
    // A macOS machine's account is the Mac user's, so one named like a base without a manifest may be a person's.
    public static let macOS = Self(
        prefix: "macbase-", system: .macOS, account: nil, deletesUnfinished: false, title: "macOS")
}

extension IntegrationBase.Machine {
    public static let macOS = Self(
        cpuCount: MachineTemplate.macOS.defaults.cpuCount, memorySize: MachineTemplate.macOS.defaults.memorySize,
        diskSize: MachineTemplate.macOS.defaults.diskSize, display: MachineTemplate.macOS.display,
        processor: ProcessorModel.standard(for: MachineTemplate.macOS.engine))
}

// In the base's bundle, as the Windows base's (ADR-0112).
public struct MacOSBaseManifest: Codable, Hashable, Sendable, IntegrationBaseManifest {
    public typealias Machine = IntegrationBase.Machine
    public typealias FileStamp = IntegrationBase.FileStamp
    public typealias Candidate = IntegrationBase.Candidate<Inputs>

    public static let kind = IntegrationBase.Kind.macOS

    // The code that decides what the set-up leaves on the disk: a change to one makes the base stale.
    public static let installCodePaths = [
        "Packages/OSMatesCore/Sources/OSMatesApplication/UseCases/MacOSSetUp.swift",
        "Packages/OSMatesCore/Sources/OSMatesApplication/UseCases/RunnerMacOSSetUp.swift",
        "Packages/OSMatesCore/Sources/OSMatesDomain/MacGuestTools.swift",
        "Packages/OSMatesCore/Sources/OSMatesDomain/MacScreenText.swift",
        "Packages/OSMatesCore/Sources/OSMatesDomain/MacOSLocale.swift",
        "osmates-agent/src/setup.rs",
        "osmates-agent/src/install.rs",
        "osmates-agent/src/locale.rs",
        "osmates-agent/src/locale/macos.rs",
        "osmates-agent/src/helper/macos.rs",
        "osmates-agent/macos/postinstall",
        "osmates-agent/macos/com.osmates.agent.plist",
        "osmates-agent/macos/com.osmates.agent.session.plist",
        "osmates-agent/macos/component.plist",
        "osmates-agent/macos/Info.plist",
        "scripts/build/package-mac-agent.sh",
    ]

    // The account the creation makes, what its set-up runs, and the locale it sets.
    public struct SetUp: Hashable, Sendable {
        public var user: String
        public var password: String
        public var enablesRemoteLogin: Bool
        public var command: String
        public var installArguments: [String]
        public var package: String
        public var locale: LocaleChoices

        // Each value other than the Mac's that runs the suite, en-VN and vi-VN, VN, Asia/Ho_Chi_Minh and ABC, so a
        // clone's checks prove the set-up set them; two languages tell the write from provisioning's one, and Dvorak
        // moves every letter, so the suite's typing and shortcuts go through its map (ADR-0125).
        public static let pinnedLocale = LocaleChoices(
            languages: ["en-US", "en-GB"], region: "GB", keyboards: ["com.apple.keylayout.Dvorak"],
            timeZone: "Europe/London")

        public init(user: String, password: String) {
            self.user = user
            self.password = password
            enablesRemoteLogin = false
            command = MacGuestTools.setUpCommand
            installArguments = MacGuestTools.installArguments
            package = MacGuestTools.package
            locale = Self.pinnedLocale
        }

        private struct Fingerprinted: Encodable {
            var user: String
            var passwordSHA256: String
            var enablesRemoteLogin: Bool
            var command: String
            var installArguments: [String]
            var package: String
            var locale: LocaleChoices
        }

        // The password counts by its SHA-256.
        public var digest: String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let fingerprinted = Fingerprinted(
                user: user, passwordSHA256: IntegrationBase.hex(SHA256.hash(data: Data(password.utf8))),
                enablesRemoteLogin: enablesRemoteLogin, command: command, installArguments: installArguments,
                package: package, locale: locale)
            return IntegrationBase.hex(SHA256.hash(data: (try? encoder.encode(fingerprinted)) ?? Data()))
        }
    }

    public struct Inputs: Codable, Hashable, Sendable {
        public var build: String
        public var setUp: String
        // Each install code file's SHA-256, by its path in the repository.
        public var installCode: [String: String]
        // The Mac's macOS build, whose Virtualization installs and provisions the guest.
        public var host: String
        public var machine: Machine

        public init(build: String, setUp: String, installCode: [String: String], host: String, machine: Machine) {
            self.build = build
            self.setUp = setUp
            self.installCode = installCode
            self.host = host
            self.machine = machine
        }
    }

    // Recorded, never compared: an IPSW file and `latest` of one build make the same base.
    public struct MadeFrom: Codable, Hashable, Sendable {
        public var version: String
        public var source: String

        public init(version: String, source: String) {
            self.version = version
            self.source = source
        }
    }

    public enum RunImage: Hashable, Sendable {
        case known(build: String, version: String, source: String)
        // Why `latest` could not be looked up.
        case unknown(String)
    }

    // Without the restore image's build, the base's own stands in and every other input is still compared.
    public struct Run: Hashable, Sendable {
        public var image: RunImage
        public var setUp: String
        public var installCode: [String: String]
        public var host: String
        public var machine: Machine

        public init(
            image: RunImage, setUp: String, installCode: [String: String], host: String, machine: Machine = .macOS
        ) {
            self.image = image
            self.setUp = setUp
            self.installCode = installCode
            self.host = host
            self.machine = machine
        }

        public func inputs(build: String) -> Inputs {
            Inputs(build: build, setUp: setUp, installCode: installCode, host: host, machine: machine)
        }

        public var inputs: Inputs? {
            guard case .known(let build, _, _) = image else { return nil }
            return inputs(build: build)
        }

        public func inputs(against base: Inputs) -> Inputs {
            inputs ?? inputs(build: base.build)
        }

        public var madeFrom: MadeFrom? {
            guard case .known(_, let version, let source) = image else { return nil }
            return MadeFrom(version: version, source: source)
        }
    }

    public var name: String
    public var madeAt: Date
    // `git rev-parse --short HEAD`, with "+" when the tree had changes.
    public var tree: String
    public var inputs: Inputs
    public var madeFrom: MadeFrom
    public var files: [String: FileStamp]

    public init(
        name: String, madeAt: Date, tree: String, inputs: Inputs, madeFrom: MadeFrom, files: [String: FileStamp]
    ) {
        self.name = name
        self.madeAt = Date(timeIntervalSince1970: madeAt.timeIntervalSince1970.rounded(.down))
        self.tree = tree
        self.inputs = inputs
        self.madeFrom = madeFrom
        self.files = files
    }

    public static func stamped(_ bundle: MachineBundle) -> [URL] {
        [bundle.rootDisk, bundle.auxiliaryStorage]
    }

    public func encoded() throws -> Data {
        try IntegrationBase.encoded(self)
    }

    public static func decode(_ data: Data) throws -> MacOSBaseManifest {
        try IntegrationBase.decode(MacOSBaseManifest.self, from: data)
    }

    public static func name(for inputs: Inputs) -> String {
        IntegrationBase.name(kind, for: inputs)
    }

    public static func isBaseName(_ name: String) -> Bool {
        IntegrationBase.isBaseName(name, kind: kind)
    }

    public struct NotARestoreImage: Error, Hashable, CustomStringConvertible {
        public var file: String

        public init(file: String) {
            self.file = file
        }

        public var description: String {
            "\(file) has no Restore.plist with a build: not a restore image"
        }
    }

    private struct RestorePlist: Decodable {
        var build: String
        var version: String

        enum CodingKeys: String, CodingKey {
            case build = "ProductBuildVersion"
            case version = "ProductVersion"
        }
    }

    // What `unzip -p <file> Restore.plist` printed of an IPSW file, which is a ZIP archive.
    public static func restoreImage(fromRestorePlist data: Data, file: String) throws -> RunImage {
        guard let plist = try? PropertyListDecoder().decode(RestorePlist.self, from: data), !plist.build.isEmpty
        else { throw NotARestoreImage(file: file) }
        return .known(build: plist.build, version: plist.version, source: file)
    }

    public struct Observed: Hashable, Sendable {
        public var isListed: Bool
        public var machine: Machine
        public var files: [String: FileStamp]
        public var snapshots: [String]

        public init(isListed: Bool, machine: Machine, files: [String: FileStamp], snapshots: [String]) {
            self.isListed = isListed
            self.machine = machine
            self.files = files
            self.snapshots = snapshots
        }
    }

    // No age limit: a macOS account's password does not expire by default, and a new image already replaces the base.
    public func staleness(against current: Inputs, observed: Observed) -> [String] {
        let short = { (digest: String) in "sha256 \(digest.prefix(8))" }
        var reasons: [String] = []
        if inputs.build != current.build {
            reasons.append(
                "it was made from macOS build \(inputs.build), this run's restore image is build \(current.build)")
        }
        if inputs.setUp != current.setUp {
            reasons.append("the set-up differs (\(short(inputs.setUp)), this tree's \(short(current.setUp)))")
        }
        let paths = Set(inputs.installCode.keys).union(current.installCode.keys).sorted()
        let changed = paths.filter { inputs.installCode[$0] != current.installCode[$0] }
        if !changed.isEmpty {
            reasons.append("install code changed since it was made: \(changed.joined(separator: ", "))")
        }
        if inputs.host != current.host {
            reasons.append("it was made on macOS build \(inputs.host), this Mac runs build \(current.host)")
        }
        reasons += IntegrationBase.differences(observed.machine, current.machine)
        if observed.machine != inputs.machine {
            reasons.append("its config.json changed since it was made")
        }
        if !observed.isListed {
            reasons.append("the tree cannot read \(name)'s bundle: a format changed")
        }
        for file in Set(files.keys).union(observed.files.keys).sorted() where files[file] != observed.files[file] {
            reasons.append("its \(file) changed since it was made: a start, a write, a grow or a compaction")
        }
        if !observed.snapshots.isEmpty {
            reasons.append("it has snapshots: \(observed.snapshots.joined(separator: ", "))")
        }
        return reasons
    }

    public static func staleLine(_ name: String, _ reasons: [String]) -> String {
        "\(name) is stale for this tree and this Mac: \(reasons.joined(separator: "; ")). Run make macos-base."
    }

    public func lookupLine(_ reason: String) -> String {
        "the newest restore image could not be looked up: \(reason); \(name) has macOS \(madeFrom.version) "
            + "(\(inputs.build))"
    }

    public func header(clone: String) -> String {
        "base mode on \(clone), a clone of \(name) (macOS \(madeFrom.version) (\(inputs.build)), made "
            + "\(IntegrationBase.day(madeAt)) at \(tree)); the creation's checks ran when the base was made"
    }

    public struct LookupFailed: Error, Hashable, CustomStringConvertible {
        public var reason: String

        public init(reason: String) {
            self.reason = reason
        }

        public var description: String {
            "the newest restore image could not be looked up, and no base matches every other input: \(reason)"
        }
    }

    // Without the build, the newest build's base that matches every other input stays in use, and none is made.
    public static func choice(for run: Run, among candidates: [Candidate])
        -> Result<IntegrationBase.Choice, LookupFailed>
    {
        switch run.image {
        case .known(let build, _, _):
            let inputs = run.inputs(build: build)
            return .success(IntegrationBase.choice(for: inputs, among: candidates, name: name(for: inputs)))
        case .unknown(let reason):
            let matches = candidates.compactMap { candidate -> (name: String, build: String)? in
                guard let inputs = candidate.inputs, inputs == run.inputs(build: inputs.build),
                    candidate.reasons.isEmpty, !candidate.isRunning
                else { return nil }
                return (candidate.name, inputs.build)
            }
            let newest = matches.max { $0.build.compare($1.build, options: .numeric) == .orderedAscending }
            return newest.map { .success(.reuse($0.name)) } ?? .failure(LookupFailed(reason: reason))
        }
    }
}
