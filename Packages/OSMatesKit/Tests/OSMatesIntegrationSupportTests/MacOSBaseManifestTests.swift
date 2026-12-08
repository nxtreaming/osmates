import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesTesting
import Testing

struct MacOSBaseManifestTests {
    typealias Manifest = MacOSBaseManifest

    static let installCode = Dictionary(
        uniqueKeysWithValues: Manifest.installCodePaths.enumerated().map {
            ($1, String(format: "%02x", $0) + String(repeating: "0", count: 62))
        })

    static let setUp = Manifest.SetUp(user: "me", password: "osmates-test").digest

    static let run = Manifest.Run(
        image: .known(build: "26B123", version: "27.2.0", source: "latest"), setUp: setUp, installCode: installCode,
        host: "26A434")

    static let inputs = Manifest.Inputs(
        build: "26B123", setUp: setUp, installCode: installCode, host: "26A434", machine: .macOS)

    static let madeAt = Date(timeIntervalSince1970: 1_793_265_120)

    static let files = [
        "disk.img": Manifest.FileStamp(size: 64 << 30, modified: madeAt),
        "auxiliary-storage.bin": Manifest.FileStamp(size: 32 << 20, modified: madeAt),
    ]

    static func manifest(
        inputs: Manifest.Inputs = inputs, madeFrom: Manifest.MadeFrom = .init(version: "27.2.0", source: "latest"),
        madeAt: Date = madeAt
    ) -> Manifest {
        Manifest(
            name: Manifest.name(for: inputs), madeAt: madeAt, tree: "bb48e2e", inputs: inputs, madeFrom: madeFrom,
            files: files)
    }

    // What the host sees of a base nobody touched since it was made.
    static func observed(_ manifest: Manifest) -> Manifest.Observed {
        Manifest.Observed(isListed: true, machine: manifest.inputs.machine, files: manifest.files, snapshots: [])
    }

    static func candidate(_ base: Manifest, for run: Manifest.Run) -> Manifest.Candidate {
        Manifest.Candidate(
            name: base.name, inputs: base.inputs,
            reasons: base.staleness(against: run.inputs(against: base.inputs), observed: observed(base)))
    }

    @Test func namesABaseAfterItsInputs() throws {
        let name = Manifest.name(for: Self.inputs)
        #expect(name.count == 15 && name.hasPrefix("macbase-") && Manifest.isBaseName(name))
        #expect(Manifest.name(for: Self.inputs) == name)
        #expect(Self.run.inputs == Self.inputs)
        let changes: [(inout Manifest.Inputs) -> Void] = [
            { $0.build = "26A434" }, { $0.setUp = String(repeating: "f", count: 64) },
            { $0.installCode["osmates-agent/src/setup.rs"] = String(repeating: "e", count: 64) },
            { $0.installCode["osmates-agent/src/new.rs"] = String(repeating: "d", count: 64) },
            { $0.host = "26B5" }, { $0.machine.cpuCount = 6 }, { $0.machine.memorySize = 16 << 30 },
            { $0.machine.diskSize = 128 << 30 }, { $0.machine.display = nil },
        ]
        for change in changes {
            var other = Self.inputs
            change(&other)
            #expect(Manifest.name(for: other) != name, "\(other)")
        }
        let fromAFile = Self.manifest(madeFrom: .init(version: "27.2", source: "UniversalMac_27.2_26B123_Restore.ipsw"))
        #expect(fromAFile.name == Self.manifest().name)
        #expect(!Manifest.isBaseName("macbase-office") && !Manifest.isBaseName("macbase-3F2A9C1"))
        #expect(!Manifest.isBaseName("winbase-3f2a9c1") && !Manifest.isBaseName("macbase-3f2a9c12"))

        let manifest = Self.manifest()
        #expect(try Manifest.decode(manifest.encoded()) == manifest)
    }

    @Test func fingerprintsTheSetUp() {
        let setUp = Manifest.SetUp(user: "me", password: "osmates-test")
        #expect(setUp.digest == Self.setUp && setUp.digest.count == 64)
        #expect(!setUp.enablesRemoteLogin && setUp.command == MacGuestTools.setUpCommand)
        #expect(setUp.installArguments == MacGuestTools.installArguments && setUp.package == MacGuestTools.package)
        let changes: [(inout Manifest.SetUp) -> Void] = [
            { $0.user = "ana" }, { $0.password = "another" }, { $0.enablesRemoteLogin = true },
            { $0.command = "'/Volumes/My Shared Files/osmates-agent' setup\n" },
            { $0.installArguments = Array($0.installArguments.dropFirst(5)) }, { $0.package = "/tmp/Agent.pkg" },
        ]
        for change in changes {
            var other = setUp
            change(&other)
            #expect(other.digest != setUp.digest, "\(other)")
        }
    }

    // The base pins each value other than the Mac's that runs the suite; a change of one makes the base stale
    // (ADR-0125).
    @Test func fingerprintsTheLocale() {
        let setUp = Manifest.SetUp(user: "me", password: "osmates-test")
        #expect(
            setUp.locale
                == LocaleChoices(
                    languages: ["en-US", "en-GB"], region: "GB", keyboards: ["com.apple.keylayout.Dvorak"],
                    timeZone: "Europe/London"))
        let mac = FakeHostLocale.vietnam
        #expect(setUp.locale.languages != mac.preferredLanguages && setUp.locale.region != mac.region)
        #expect(setUp.locale.timeZone != mac.timeZone && setUp.locale.keyboards != mac.keyboards.map(\.id))
        var other = setUp
        other.locale.keyboards = ["com.apple.keylayout.French"]
        #expect(other.digest != setUp.digest)
        #expect(Manifest.installCodePaths.contains("osmates-agent/src/locale.rs"))
        #expect(Manifest.installCodePaths.contains("osmates-agent/src/locale/macos.rs"))
        #expect(Manifest.installCodePaths.contains("Packages/OSMatesCore/Sources/OSMatesDomain/MacOSLocale.swift"))
    }

    @Test func readsTheRestorePlist() throws {
        let file = "UniversalMac_27.2_26B123_Restore.ipsw"
        let restore: [String: Any] = [
            "ProductBuildVersion": "26B123", "ProductVersion": "27.2",
            "SupportedProductTypes": ["Mac16,11", "VirtualMac2,1"],
        ]
        for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
            let plist = try PropertyListSerialization.data(fromPropertyList: restore, format: format, options: 0)
            #expect(
                try Manifest.restoreImage(fromRestorePlist: plist, file: file)
                    == .known(build: "26B123", version: "27.2", source: file))
        }

        let notOne = "not-an-ipsw.ipsw"
        let withoutKeys = try PropertyListSerialization.data(
            fromPropertyList: ["ProductName": "macOS"], format: .xml, options: 0)
        let emptyBuild = try PropertyListSerialization.data(
            fromPropertyList: ["ProductBuildVersion": "", "ProductVersion": "27.2"], format: .xml, options: 0)
        for data in [withoutKeys, emptyBuild, Data(), Data("End-of-central-directory signature not found".utf8)] {
            #expect(throws: Manifest.NotARestoreImage(file: notOne)) {
                try Manifest.restoreImage(fromRestorePlist: data, file: notOne)
            }
        }
        #expect(
            Manifest.NotARestoreImage(file: notOne).description
                == "not-an-ipsw.ipsw has no Restore.plist with a build: not a restore image")
    }

    @Test func matchesAcrossSources() throws {
        let file = Manifest.Run(
            image: .known(build: "26B123", version: "27.2", source: "UniversalMac_27.2_26B123_Restore.ipsw"),
            setUp: Self.setUp, installCode: Self.installCode, host: "26A434")
        let fromLatest = Self.manifest()
        let fromFile = Self.manifest(
            inputs: try #require(file.inputs),
            madeFrom: .init(version: "27.2", source: "UniversalMac_27.2_26B123_Restore.ipsw"))
        #expect(fromFile.name == fromLatest.name)
        #expect(
            Manifest.choice(for: Self.run, among: [Self.candidate(fromFile, for: Self.run)])
                == .success(.reuse(fromFile.name)))
        #expect(
            Manifest.choice(for: file, among: [Self.candidate(fromLatest, for: file)])
                == .success(.reuse(fromLatest.name)))

        var older = Self.run
        older.image = .known(build: "26A434", version: "27.0.1", source: "latest")
        let olderName = Manifest.name(for: try #require(older.inputs))
        #expect(olderName != fromLatest.name)
        let stale = Self.candidate(fromLatest, for: older)
        #expect(stale.reasons == ["it was made from macOS build 26B123, this run's restore image is build 26A434"])
        #expect(Manifest.choice(for: older, among: [stale]) == .success(.make(olderName, replacing: false)))
        #expect(
            Manifest.staleLine(fromLatest.name, stale.reasons)
                == "\(fromLatest.name) is stale for this tree and this Mac: it was made from macOS build 26B123, "
                + "this run's restore image is build 26A434. Run make macos-base.")
    }

    @Test func namesWhatMakesABaseStale() throws {
        let base = Self.manifest()
        #expect(base.staleness(against: Self.inputs, observed: Self.observed(base)).isEmpty)

        func reasons(_ change: (inout Manifest.Inputs) -> Void) -> [String] {
            var inputs = Self.inputs
            change(&inputs)
            return base.staleness(against: inputs, observed: Self.observed(base))
        }
        #expect(
            reasons { $0.build = "26C55" } == [
                "it was made from macOS build 26B123, this run's restore image is build 26C55"
            ])
        #expect(
            reasons { $0.setUp = "abcdef12" + $0.setUp.dropFirst(8) } == [
                "the set-up differs (sha256 \(Self.setUp.prefix(8)), this tree's sha256 abcdef12)"
            ])
        #expect(
            reasons { $0.installCode["osmates-agent/src/setup.rs"] = String(repeating: "e", count: 64) } == [
                "install code changed since it was made: osmates-agent/src/setup.rs"
            ])
        #expect(
            reasons {
                $0.installCode["osmates-agent/src/new.rs"] = String(repeating: "d", count: 64)
                $0.installCode["scripts/build/package-mac-agent.sh"] = nil
            } == [
                "install code changed since it was made: osmates-agent/src/new.rs, scripts/build/package-mac-agent.sh"
            ])
        #expect(reasons { $0.host = "26B5" } == ["it was made on macOS build 26A434, this Mac runs build 26B5"])
        #expect(reasons { $0.machine.cpuCount = 6 } == ["it has 4 CPUs, a new machine gets 6"])
        #expect(reasons { $0.machine.memorySize = 16 << 30 } == ["it has 8 GiB of memory, a new machine gets 16 GiB"])
        #expect(reasons { $0.machine.diskSize = 128 << 30 } == ["its disk is 64 GiB, a new machine gets 128 GiB"])
        #expect(
            reasons { $0.machine.display = DisplaySpec(width: 2560, height: 1600, scale: 2) } == [
                "its display is 2880 x 1800 at scale 2, a new machine gets 2560 x 1600 at scale 2"
            ])

        var edited = Self.observed(base)
        edited.machine.cpuCount = 6
        #expect(
            base.staleness(against: Self.inputs, observed: edited) == [
                "it has 6 CPUs, a new machine gets 4", "its config.json changed since it was made",
            ])
        var unlisted = Self.observed(base)
        unlisted.isListed = false
        #expect(
            base.staleness(against: Self.inputs, observed: unlisted) == [
                "the tree cannot read \(base.name)'s bundle: a format changed"
            ])
        for file in ["disk.img", "auxiliary-storage.bin"] {
            var started = Self.observed(base)
            started.files[file]?.modified = Self.madeAt.addingTimeInterval(60)
            #expect(
                base.staleness(against: Self.inputs, observed: started) == [
                    "its \(file) changed since it was made: a start, a write, a grow or a compaction"
                ])
        }
        var snapshotted = Self.observed(base)
        snapshotted.snapshots = ["Before OSMates 0.2.0"]
        #expect(
            base.staleness(against: Self.inputs, observed: snapshotted) == ["it has snapshots: Before OSMates 0.2.0"])

        let old = Self.manifest(madeAt: Self.madeAt.addingTimeInterval(-90 * 86_400))
        #expect(old.staleness(against: Self.inputs, observed: Self.observed(old)).isEmpty)

        let unreadable = #expect(throws: IntegrationBase.Unreadable.self) { try Manifest.decode(Data("{".utf8)) }
        #expect(unreadable?.description.contains("is unreadable") == true)
        let windows = WindowsBaseManifest(
            name: "winbase-3f2a9c1", madeAt: Self.madeAt, tree: "bb48e2e",
            inputs: WindowsBaseManifest.Inputs(
                iso: .init(name: "Win11_26300_Arm64.iso", sha256: String(repeating: "1", count: 64)),
                firmware: .init(version: "2025.02-8", sha256: String(repeating: "2", count: 64)),
                variableStore: String(repeating: "3", count: 64), answerDisc: String(repeating: "4", count: 64),
                machine: .windows),
            files: [:], devices: [])
        #expect(throws: IntegrationBase.Unreadable.self) { try Manifest.decode(windows.encoded()) }
    }

    @Test func choosesWithoutTheLookup() {
        let base = Self.manifest()
        let reason = "The lookup ended with status 1."
        var unknown = Self.run
        unknown.image = .unknown(reason)
        #expect(unknown.inputs == nil)
        let candidate = Self.candidate(base, for: unknown)
        #expect(candidate.reasons.isEmpty)
        #expect(Manifest.choice(for: unknown, among: [candidate]) == .success(.reuse(base.name)))
        var olderInputs = Self.inputs
        // Builds compare by their numbers: 26B5 comes before 26B123.
        olderInputs.build = "26B5"
        let older = Self.candidate(
            Self.manifest(inputs: olderInputs, madeFrom: .init(version: "27.1", source: "latest")), for: unknown)
        #expect(older.reasons.isEmpty && older.name != base.name)
        #expect(Manifest.choice(for: unknown, among: [older, candidate]) == .success(.reuse(base.name)))
        #expect(Manifest.choice(for: unknown, among: [candidate, older]) == .success(.reuse(base.name)))
        #expect(
            base.lookupLine(reason)
                == "the newest restore image could not be looked up: The lookup ended with status 1.; "
                + "\(base.name) has macOS 27.2.0 (26B123)")

        var otherHost = unknown
        otherHost.host = "26B5"
        let stale = Self.candidate(base, for: otherHost)
        #expect(stale.reasons == ["it was made on macOS build 26A434, this Mac runs build 26B5"])
        #expect(Manifest.choice(for: otherHost, among: [stale]) == .failure(Manifest.LookupFailed(reason: reason)))
        #expect(Manifest.choice(for: unknown, among: []) == .failure(Manifest.LookupFailed(reason: reason)))
        var running = candidate
        running.isRunning = true
        #expect(Manifest.choice(for: unknown, among: [running]) == .failure(Manifest.LookupFailed(reason: reason)))
    }

    @Test func listsInstallCodeThatExists() {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        #expect(Set(Manifest.installCodePaths).count == Manifest.installCodePaths.count)
        for path in Manifest.installCodePaths {
            var isDirectory: ObjCBool = false
            #expect(
                FileManager.default.fileExists(atPath: repository.appending(path: path).path, isDirectory: &isDirectory)
                    && !isDirectory.boolValue, "\(path) is not a file of \(repository.path)")
        }
    }
}
